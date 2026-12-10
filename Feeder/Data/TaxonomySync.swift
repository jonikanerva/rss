import Foundation
import OSLog
import Observation

// MARK: - Gate

/// Decides whether a launch uses the real iCloud stores: the key-value store of
/// the taxonomy and the CloudKit database of the categories.
nonisolated enum TaxonomySyncGate {
  /// True only in the owner builds that sign the iCloud entitlements
  /// (`STACK.md § 16 → Taxonomy sync`).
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

// MARK: - Edit link

/// What `DataWriter` gets from the sync: the main-actor call that writes the
/// taxonomy after a committed user edit. `sequence` grows with each edit of
/// one writer, so a late call with an older value writes nothing.
nonisolated struct TaxonomyEditLink: Sendable {
  let editCommitted: @MainActor @Sendable (_ value: TaxonomyValue, _ sequence: Int) async -> Void
}

// MARK: - Sync

/// Syncs the folder and category definitions through iCloud key-value storage
/// (`STACK.md § 5 → Taxonomy sync`). The whole taxonomy is one value, and the
/// last writer wins. Each committed user edit writes the value at once. A
/// read applies the value of iCloud when it differs from the local taxonomy.
///
/// This object is the task owner of every read of the store. The units of
/// work of a run are one `synchronize()` call and one read of the value with
/// its apply. A cancelled run starts no new unit. The write after an edit is a
/// unit of that edit, not of a run (`write(_:sequence:)`).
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
    case cloudChange(TaxonomyCloudChange)
    case recheck
  }

  private static let logger = Logger(subsystem: "com.calmdonut.feeder", category: "TaxonomySync")

  @ObservationIgnored
  private var phase: Phase
  @ObservationIgnored
  private let cloud: (any TaxonomyCloudStore)?
  @ObservationIgnored
  private var writer: DataWriter?
  @ObservationIgnored
  private var restartClassification: @MainActor (DataWriter) -> Void = { _ in }
  @ObservationIgnored
  private var isActive = false
  @ObservationIgnored
  private var newestWrittenSequence = 0

  /// A nil `cloud` makes the sync off for the life of the object.
  init(cloud: (any TaxonomyCloudStore)?) {
    self.cloud = cloud
    self.phase = cloud == nil ? .off : .stopped(previousRun: nil)
  }

  static func make(
    environment: [String: String],
    isOptedIn: Bool = TaxonomySyncGate.isOptedIn,
    makeLiveStore: @MainActor () -> any TaxonomyCloudStore = { KeyValueTaxonomyCloudStore.live() }
  ) -> TaxonomySync {
    let isLive = isOptedIn && TaxonomySyncGate.allowsLiveStore(in: environment)
    return TaxonomySync(cloud: isLive ? makeLiveStore() : nil)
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
  /// views can edit the taxonomy. The seed of a new store is no user edit, so
  /// it writes nothing.
  func attach(writer: DataWriter, restartClassification: @escaping @MainActor (DataWriter) -> Void) async {
    guard !isOff else { return }
    newestWrittenSequence = 0
    await writer.attachTaxonomyEditLink(
      TaxonomyEditLink(editCommitted: { [weak self] value, sequence in self?.write(value, sequence: sequence) }))
    self.restartClassification = restartClassification
    if case .running(let run) = phase, run.writer !== writer { stop() }
    self.writer = writer
    startIfEligible()
  }

  /// The Mac app is active for its whole life. The iPhone scene is active
  /// from `.active` to `.background`: a background run never reads iCloud.
  /// An activation of a running sync reads iCloud again.
  func setActive(_ active: Bool) {
    isActive = active
    guard active else { return stop() }
    if isRunning { applicationDidBecomeActive() } else { startIfEligible() }
  }

  /// The Mac app became active: read iCloud again.
  func applicationDidBecomeActive() {
    guard case .running(let run) = phase else { return }
    run.events.yield(.recheck)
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
      await read(writer: writer, cloud: cloud)
      for await event in events {
        guard !Task.isCancelled else { break }
        switch event {
        case .cloudChange(let change):
          if change.reason == .quotaViolation {
            Self.logger.error("iCloud refused the taxonomy value: the store is over its quota")
          }
          if change.mayChange(key: Self.valueKey) { await read(writer: writer, cloud: cloud) }
        case .recheck:
          await synchronize(cloud)
          await read(writer: writer, cloud: cloud)
        }
      }
      group.cancelAll()
    }
  }

  private func synchronize(_ cloud: any TaxonomyCloudStore) async {
    guard !Task.isCancelled else { return }
    if !cloud.synchronize() { Self.logger.notice("iCloud key-value storage is not available") }
  }

  /// The value of iCloud replaces the local taxonomy when the two differ. No
  /// value in iCloud changes nothing. The read takes the local taxonomy before
  /// it reads iCloud, and the apply refuses when the local taxonomy differs
  /// from the taxonomy that the read took.
  private func read(writer: DataWriter, cloud: any TaxonomyCloudStore) async {
    guard !Task.isCancelled else { return }
    let baseline: TaxonomySnapshot
    do {
      baseline = try await writer.taxonomySnapshot()
    } catch {
      Self.logger.error("The read of the local taxonomy failed")
      return
    }
    // The write of that edit makes iCloud equal to the local taxonomy.
    guard !baseline.isEditWriteInFlight, !Task.isCancelled else { return }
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
      switch try await writer.applyTaxonomy(value, replacing: baseline.value) {
      case .unchanged, .localChanged:
        break
      case .applied(let categoriesChanged):
        Self.logger.info("Applied the taxonomy value from iCloud")
        appliedVersion &+= 1
        if categoriesChanged { restartClassification(writer) }
      }
    } catch {
      Self.logger.error("The apply of the taxonomy value from iCloud failed")
    }
  }

  /// Writes the taxonomy after a committed user edit, also while the sync is
  /// stopped. Only `DataWriter` calls it, through the edit link. A value that
  /// fails its own check or is too large stays local and is logged; the next
  /// read replaces it with the value of iCloud.
  func write(_ value: TaxonomyValue, sequence: Int) {
    guard sequence > newestWrittenSequence, let cloud else { return }
    newestWrittenSequence = sequence
    if let violation = value.violation {
      Self.logger.error("The local taxonomy is not valid: \(violation.rawValue, privacy: .public)")
      return
    }
    guard let data = try? value.encoded(), data.count <= TaxonomyValue.maximumEncodedBytes else {
      Self.logger.error("The local taxonomy is too large for iCloud key-value storage")
      return
    }
    cloud.set(data, forKey: Self.valueKey)
  }
}
