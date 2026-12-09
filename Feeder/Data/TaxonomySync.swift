import Foundation
import OSLog
import Observation

// MARK: - Gate

/// Decides whether a launch uses the real iCloud key-value store.
nonisolated enum TaxonomySyncGate {
  /// True only in the owner builds that sign the iCloud key-value store
  /// entitlement (`STACK.md § 16 → Taxonomy sync`).
  static var isOptedIn: Bool {
    #if FEEDER_ICLOUD_SYNC
      return true
    #else
      return false
    #endif
  }

  /// A unit-test host, a preview, and the headless host never use the real
  /// store, also in an opted-in build.
  static func allowsLiveStore(in environment: [String: String]) -> Bool {
    HeadlessMode.usesFeedbinAccount(in: environment) && environment["XCTestBundlePath"] == nil
  }
}

// MARK: - Ledger

/// The sync bookkeeping, outside the SwiftData store. `DataWriter` counts each
/// committed user edit of the taxonomy, and `TaxonomySync` records the newest
/// count that it wrote to iCloud. A larger edit count is an edit that iCloud
/// has not received.
nonisolated protocol TaxonomySyncLedger: Sendable {
  var editGeneration: Int { get }
  var publishedGeneration: Int { get }
  /// Only `DataWriter` calls it, right after the commit of a user edit.
  func recordEdit()
  /// Never moves the published count down.
  func markPublished(through generation: Int)
  /// iCloud refused the last write: the newest edit counts as unwritten again.
  func markWriteRefused()
}

nonisolated extension TaxonomySyncLedger {
  var hasUnpublishedEdit: Bool { editGeneration > publishedGeneration }
}

nonisolated let taxonomyEditGenerationUserDefaultsKey = "taxonomySync.editGeneration"
nonisolated let taxonomyPublishedGenerationUserDefaultsKey = "taxonomySync.publishedGeneration"

/// Production ledger over `AppDefaults.current`. Each call resolves the suite
/// again, as `AppDefaultsFlagStore` does, so the wrapper stays `Sendable`.
nonisolated struct AppDefaultsTaxonomySyncLedger: TaxonomySyncLedger {
  var editGeneration: Int { AppDefaults.current.integer(forKey: taxonomyEditGenerationUserDefaultsKey) }
  var publishedGeneration: Int { AppDefaults.current.integer(forKey: taxonomyPublishedGenerationUserDefaultsKey) }

  func recordEdit() {
    AppDefaults.current.set(editGeneration + 1, forKey: taxonomyEditGenerationUserDefaultsKey)
  }

  func markPublished(through generation: Int) {
    guard generation > publishedGeneration else { return }
    AppDefaults.current.set(generation, forKey: taxonomyPublishedGenerationUserDefaultsKey)
  }

  func markWriteRefused() {
    guard editGeneration > 0, publishedGeneration >= editGeneration else { return }
    AppDefaults.current.set(editGeneration - 1, forKey: taxonomyPublishedGenerationUserDefaultsKey)
  }
}

/// What `DataWriter` gets from the sync: the ledger, and the main-actor call
/// that wakes the running sync after a committed user edit.
nonisolated struct TaxonomyEditLink: Sendable {
  let ledger: any TaxonomySyncLedger
  let editCommitted: @MainActor @Sendable () -> Void
}

// MARK: - Sync

/// Syncs the folder and category definitions through iCloud key-value storage
/// (`STACK.md § 5 → Taxonomy sync`). The whole taxonomy is one value, and the
/// last writer wins. Only a committed user edit writes the value. A device
/// with no unwritten edit takes the value of iCloud.
///
/// This object is the task owner of every read and write of the store. Its
/// units of work are one `synchronize()` call, one read of the value with its
/// apply, and one write of the value. A cancelled run starts no new unit.
@MainActor
@Observable
final class TaxonomySync {
  static let valueKey = "taxonomy"

  /// Bumps after each apply of a received value that changed the store. The
  /// views refresh their article lists and selection on it.
  private(set) var appliedVersion = 0

  private enum Phase {
    /// No live store: a build without the entitlement, a test host, a preview.
    case off
    /// Not running. `previousRun` can still end its unit in flight.
    case stopped(previousRun: Task<Void, Never>?)
    case running(Run)
  }

  private struct Run {
    let task: Task<Void, Never>
    let events: AsyncStream<Event>.Continuation
    let writer: DataWriter
  }

  private enum Event {
    case localEdit
    case cloudChange(TaxonomyCloudChange)
    case recheck
  }

  private static let logger = Logger(subsystem: "com.calmdonut.feeder", category: "TaxonomySync")

  @ObservationIgnored
  private var phase: Phase
  @ObservationIgnored
  private let cloud: (any TaxonomyCloudStore)?
  @ObservationIgnored
  private let ledger: any TaxonomySyncLedger
  @ObservationIgnored
  private var writer: DataWriter?
  @ObservationIgnored
  private var restartClassification: @MainActor (DataWriter) -> Void = { _ in }
  @ObservationIgnored
  private var isActive = false

  /// A nil `cloud` makes the sync off for the life of the object.
  init(cloud: (any TaxonomyCloudStore)?, ledger: any TaxonomySyncLedger) {
    self.cloud = cloud
    self.ledger = ledger
    self.phase = cloud == nil ? .off : .stopped(previousRun: nil)
  }

  static func make(
    environment: [String: String],
    isOptedIn: Bool = TaxonomySyncGate.isOptedIn,
    makeLiveStore: @MainActor () -> any TaxonomyCloudStore = { KeyValueTaxonomyCloudStore.live() }
  ) -> TaxonomySync {
    let isLive = isOptedIn && TaxonomySyncGate.allowsLiveStore(in: environment)
    return TaxonomySync(cloud: isLive ? makeLiveStore() : nil, ledger: AppDefaultsTaxonomySyncLedger())
  }

  var isOff: Bool {
    if case .off = phase { return true }
    return false
  }

  var isRunning: Bool {
    if case .running = phase { return true }
    return false
  }

  // MARK: - Lifecycle

  /// `AppLaunch.bootstrap` calls it once for each store open, before the
  /// views can edit the taxonomy. A seeded store holds no user edit, so it
  /// writes nothing to iCloud: a new install and Start Over take the value of
  /// iCloud instead.
  func attach(
    writer: DataWriter, storeWasSeeded: Bool, restartClassification: @escaping @MainActor (DataWriter) -> Void
  ) async {
    guard !isOff else { return }
    if storeWasSeeded { ledger.markPublished(through: ledger.editGeneration) }
    await writer.attachTaxonomyEditLink(
      TaxonomyEditLink(ledger: ledger, editCommitted: { [weak self] in self?.localEditCommitted() }))
    self.restartClassification = restartClassification
    if case .running(let run) = phase, run.writer !== writer { stop() }
    self.writer = writer
    startIfEligible()
  }

  /// The Mac app is active for its whole life. The iPhone scene is active
  /// from `.active` to `.background`: a background run never syncs the taxonomy.
  func setActive(_ active: Bool) {
    isActive = active
    if active { startIfEligible() } else { stop() }
  }

  /// The Mac app became active: read iCloud again.
  func applicationDidBecomeActive() {
    guard case .running(let run) = phase else { return }
    run.events.yield(.recheck)
  }

  private func localEditCommitted() {
    guard case .running(let run) = phase else { return }
    run.events.yield(.localEdit)
  }

  private func startIfEligible() {
    guard isActive, let writer, let cloud, case .stopped(let previousRun) = phase else { return }
    let (events, continuation) = AsyncStream.makeStream(of: Event.self)
    let changes = cloud.externalChanges()
    let task = Task {
      await previousRun?.value
      await run(writer: writer, cloud: cloud, events: events, changes: changes, continuation: continuation)
    }
    phase = .running(Run(task: task, events: continuation, writer: writer))
  }

  private func stop() {
    guard case .running(let run) = phase else { return }
    run.task.cancel()
    run.events.finish()
    phase = .stopped(previousRun: run.task)
  }

  // MARK: - Run

  private func run(
    writer: DataWriter, cloud: any TaxonomyCloudStore, events: AsyncStream<Event>,
    changes: AsyncStream<TaxonomyCloudChange>, continuation: AsyncStream<Event>.Continuation
  ) async {
    await withDiscardingTaskGroup { group in
      group.addTask {
        for await change in changes { continuation.yield(.cloudChange(change)) }
      }
      await synchronize(cloud)
      await reconcile(writer: writer, cloud: cloud)
      for await event in events {
        guard !Task.isCancelled else { break }
        switch event {
        case .localEdit:
          await publish(writer: writer, cloud: cloud)
        case .cloudChange(let change):
          if change.reason == .quotaViolation {
            Self.logger.error("iCloud refused the taxonomy value: the store is over its quota")
            ledger.markWriteRefused()
          }
          if change.mayChange(key: Self.valueKey) { await reconcile(writer: writer, cloud: cloud) }
        case .recheck:
          await synchronize(cloud)
          await reconcile(writer: writer, cloud: cloud)
        }
      }
      group.cancelAll()
    }
  }

  private func synchronize(_ cloud: any TaxonomyCloudStore) async {
    guard !Task.isCancelled else { return }
    if !cloud.synchronize() { Self.logger.notice("iCloud key-value storage is not available") }
  }

  /// An unwritten local edit is newer than the value of iCloud, so it is
  /// written. Otherwise the value of iCloud replaces the local taxonomy. No
  /// value in iCloud changes nothing.
  private func reconcile(writer: DataWriter, cloud: any TaxonomyCloudStore) async {
    guard !Task.isCancelled else { return }
    if ledger.hasUnpublishedEdit {
      await publish(writer: writer, cloud: cloud)
      return
    }
    guard let data = cloud.data(forKey: Self.valueKey) else { return }
    let value: TaxonomyValue
    switch TaxonomyValue.decode(data) {
    case .success(let decoded):
      value = decoded
    case .failure(let failure):
      Self.logger.error("Ignored a taxonomy value from iCloud: \(String(describing: failure), privacy: .public)")
      return
    }
    do {
      switch try await writer.applyTaxonomy(value) {
      case .unchanged:
        break
      case .localEditPending:
        await publish(writer: writer, cloud: cloud)
      case .applied(let categoriesChanged):
        Self.logger.info("Applied the taxonomy value from iCloud")
        appliedVersion &+= 1
        if categoriesChanged { restartClassification(writer) }
      }
    } catch {
      Self.logger.error("The apply of the taxonomy value from iCloud failed")
    }
  }

  /// A value that fails its own check or is too large stays local and its edit
  /// stays unwritten, so no value of iCloud replaces it. The next edit, start,
  /// or recheck writes it again.
  private func publish(writer: DataWriter, cloud: any TaxonomyCloudStore) async {
    guard ledger.hasUnpublishedEdit, !Task.isCancelled else { return }
    let snapshot: TaxonomySnapshot
    do {
      snapshot = try await writer.taxonomySnapshot()
    } catch {
      Self.logger.error("The read of the local taxonomy failed")
      return
    }
    guard !Task.isCancelled else { return }
    if let violation = snapshot.value.violation {
      Self.logger.error("The local taxonomy is not valid: \(violation.rawValue, privacy: .public)")
      return
    }
    guard let data = try? snapshot.value.encoded(), data.count <= TaxonomyValue.maximumEncodedBytes else {
      Self.logger.error("The local taxonomy is too large for iCloud key-value storage")
      return
    }
    cloud.set(data, forKey: Self.valueKey)
    ledger.markPublished(through: snapshot.editGeneration)
  }
}
