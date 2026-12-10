import Foundation
import OSLog
import Observation

/// Shares the category of each article between the devices of the user
/// through the private iCloud database. `STACK.md § 5 → Category assignment
/// sync` states the rules, and § 9 → Category assignment sync the task owners.
@MainActor
@Observable
final class CategoryAssignmentSync: CategoryAssignmentCloudEventHandler {
  enum Phase {
    /// No engine: a build without the live engine, a test host, a preview,
    /// or before `attach(writer:)`.
    case off
    case accountUnavailable(any CategoryAssignmentCloudEngine)
    case ready(any CategoryAssignmentCloudEngine)
  }

  /// The longest wait for one fetch or one send. The wait then cancels the
  /// operations of the engine.
  nonisolated static let operationLimit: Duration = .seconds(30)

  /// Bumps after each apply that changed the category of an entry.
  private(set) var appliedVersion = 0

  @ObservationIgnored
  private(set) var phase = Phase.off
  @ObservationIgnored
  private let makeEngine: (@MainActor (Data?, CategoryAssignmentSync) -> any CategoryAssignmentCloudEngine)?
  @ObservationIgnored
  private let sleep: @Sendable (Duration) async throws -> Void
  @ObservationIgnored
  private var writer: DataWriter?
  /// The current generation of the store, after the newest write of this
  /// object.
  @ObservationIgnored
  private var generation = 0
  /// Changes for each attach and each stop. A step that awaited checks it.
  @ObservationIgnored
  private var attachID = UUID()
  @ObservationIgnored
  private var inFlightFetch: (id: UUID, task: Task<Void, Never>)?
  @ObservationIgnored
  private var activationFetch: Task<Void, Never>?
  @ObservationIgnored
  private var followUpFetch: Task<Void, Never>?
  /// True after a failed store write of fetched changes. Until the next
  /// attach, no newer engine state is stored, so the next start fetches the
  /// lost changes again.
  @ObservationIgnored
  private var holdsEngineState = false
  /// True after a failed clear at a sign-out or an account switch. The next
  /// sign-in clears first, so no result of the old account uploads.
  @ObservationIgnored
  private var needsAccountClear = false

  nonisolated private static let logger = Logger(subsystem: "com.calmdonut.feeder", category: "CategoryAssignmentSync")

  /// A nil `makeEngine` keeps the sync off for the life of the object.
  init(
    makeEngine: (@MainActor (Data?, CategoryAssignmentSync) -> any CategoryAssignmentCloudEngine)?,
    sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) {
    self.makeEngine = makeEngine
    self.sleep = sleep
  }

  private var engine: (any CategoryAssignmentCloudEngine)? {
    switch phase {
    case .off: nil
    case .accountUnavailable(let engine), .ready(let engine): engine
    }
  }

  private var readyEngine: (any CategoryAssignmentCloudEngine)? {
    guard case .ready(let engine) = phase else { return nil }
    return engine
  }

  // MARK: - Lifecycle

  /// Builds the engine from the stored engine state and rebuilds its queue
  /// from the store. Call once for each store open.
  func attach(writer: DataWriter) async {
    await stop()
    guard let makeEngine else { return }
    let id = UUID()
    attachID = id
    self.writer = writer
    holdsEngineState = false
    needsAccountClear = false
    let state: CategoryAssignmentQueueState
    do {
      state = try await writer.categoryAssignmentQueueState()
    } catch {
      Self.logger.error("The read of the category assignment state failed")
      return
    }
    guard attachID == id else { return }
    let engine = makeEngine(state.engineState, self)
    generation = state.generation
    phase = .accountUnavailable(engine)
    let status = await engine.accountStatus()
    // A sign-in event during the wait can already have entered `ready`.
    guard attachID == id, case .accountUnavailable = phase else { return }
    if status == .available {
      await enterReady(engine, state: state)
    } else {
      await writer.attachCategoryAssignmentLink(link(recordsResults: false))
    }
  }

  /// Ends every task of this object and cancels the operations of the engine.
  func stop() async {
    attachID = UUID()
    activationFetch?.cancel()
    activationFetch = nil
    followUpFetch?.cancel()
    followUpFetch = nil
    inFlightFetch?.task.cancel()
    inFlightFetch = nil
    let engine = engine
    let writer = writer
    phase = .off
    self.writer = nil
    await writer?.attachCategoryAssignmentLink(nil)
    await engine?.cancelOperations()
  }

  /// Fetches the changes of iCloud at each activation of the app.
  func applicationDidBecomeActive() {
    guard readyEngine != nil, activationFetch == nil else { return }
    let id = attachID
    activationFetch = Task {
      await fetchChanges()
      if attachID == id { activationFetch = nil }
    }
  }

  // MARK: - Units of work

  /// The fetch before a classification drain. It joins a fetch in flight. A
  /// cancel of the caller cancels only a fetch that this call started.
  func fetchBeforeDrain() async {
    await fetchChanges()
  }

  /// The send at the end of a background run of the iPhone.
  func sendForBackgroundRun() async {
    guard let engine = readyEngine, !Task.isCancelled else { return }
    await runBounded(engine) { try await engine.sendChanges() }
  }

  private func fetchChanges() async {
    guard let engine = readyEngine, !Task.isCancelled else { return }
    if let running = inFlightFetch {
      _ = await running.task.valueUnlessCancelled()
      return
    }
    let id = UUID()
    let task = Task {
      await runBounded(engine) { try await engine.fetchChanges() }
      if inFlightFetch?.id == id { inFlightFetch = nil }
    }
    inFlightFetch = (id, task)
    await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
  }

  /// Runs `operation` for at most `operationLimit`. A timeout or a cancel
  /// cancels the operations of the engine.
  private func runBounded(
    _ engine: any CategoryAssignmentCloudEngine, _ operation: @escaping @Sendable () async throws -> Void
  ) async {
    let limit = Self.operationLimit
    await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        do {
          try await operation()
        } catch {
          if !(error is CancellationError) { Self.logger.error("A category assignment sync operation failed") }
        }
        return true
      }
      group.addTask { [sleep] in
        try? await sleep(limit)
        return false
      }
      let ended = await group.next() ?? false
      if !ended || Task.isCancelled { await engine.cancelOperations() }
      group.cancelAll()
    }
  }

  // MARK: - Events

  func handle(_ event: CategoryAssignmentCloudEvent) async {
    guard let writer, let engine else { return }
    let id = attachID
    switch event {
    case .stateUpdate(let data):
      guard !holdsEngineState else { return }
      do {
        try await writer.saveCategoryAssignmentEngineState(data)
      } catch {
        Self.logger.error("The write of the category assignment engine state failed")
      }
    case .accountChange(let change):
      await accountChanged(change, engine: engine, writer: writer)
    case .fetchedZones(let modified, let deleted):
      guard readyEngine != nil else { return }
      await applyFetchedZones(modified: modified, deleted: deleted, engine: engine, writer: writer, id: id)
    case .fetchedRecords(let modified, let deleted):
      guard readyEngine != nil else { return }
      await applyFetchedRecords(modified: modified, deleted: deleted, engine: engine, writer: writer, id: id)
    case .sentZones(let saved, let deleted, let failedDeletes):
      guard readyEngine != nil else { return }
      let gone = failedDeletes.filter { $0.failure == .notFound }.compactMap {
        CategoryAssignmentCloudMapping.generation(zoneName: $0.zoneName)
      }
      do {
        try await writer.applySentCategoryAssignmentZones(
          saved: saved.compactMap(CategoryAssignmentCloudMapping.generation(zoneName:)),
          deleted: deleted.compactMap(CategoryAssignmentCloudMapping.generation(zoneName:)) + gone)
      } catch {
        Self.logger.error("The write of sent category assignment zones failed")
        return
      }
      guard attachID == id else { return }
      engine.remove(gone.map { .deleteZone(generation: $0) })
    case .sentRecords(let saved, let failedSaves, let deleted, let failedDeletes):
      guard readyEngine != nil else { return }
      await applySentRecords(
        saved: saved, failedSaves: failedSaves, deleted: deleted, failedDeletes: failedDeletes, engine: engine,
        writer: writer, id: id)
    }
  }

  func records(for saves: [CategoryAssignmentRecordID]) async -> [CategoryAssignmentCloudRecord] {
    guard let writer, let engine = readyEngine else { return [] }
    let values: [CategoryAssignmentRecordID: CategoryAssignmentValue]
    do {
      values = try await writer.categoryAssignmentUploads(saves)
    } catch {
      Self.logger.error("The read of category assignment uploads failed")
      return []
    }
    engine.remove(saves.filter { values[$0] == nil }.map { .saveRecord($0) })
    return saves.compactMap { id in values[id].map { CategoryAssignmentCloudMapping.cloudRecord(id, $0) } }
  }

  /// A sign-out or an account switch stops the record of results before the
  /// clear. After a failed clear, the sync stays unavailable.
  private func accountChanged(
    _ change: CategoryAssignmentAccountChange, engine: any CategoryAssignmentCloudEngine, writer: DataWriter
  ) async {
    let id = attachID
    if change != .signIn || needsAccountClear {
      phase = .accountUnavailable(engine)
      await writer.attachCategoryAssignmentLink(link(recordsResults: false))
      guard attachID == id else { return }
      engine.remove(engine.pendingChanges)
      do {
        try await writer.clearCategoryAssignments()
        needsAccountClear = false
      } catch {
        needsAccountClear = true
        Self.logger.error("The clear of the category assignments after an account change failed")
        return
      }
      guard attachID == id else { return }
    }
    guard change != .signOut else { return }
    guard let state = try? await writer.categoryAssignmentQueueState(), attachID == id else { return }
    await enterReady(engine, state: state)
  }

  private func applyFetchedZones(
    modified: [String], deleted: [CategoryAssignmentZoneDeletion], engine: any CategoryAssignmentCloudEngine,
    writer: DataWriter, id: UUID
  ) async {
    let existing = modified.compactMap(CategoryAssignmentCloudMapping.generation(zoneName:))
    let gone = deleted.compactMap { CategoryAssignmentCloudMapping.generation(zoneName: $0.zoneName) }
    guard !existing.isEmpty || !gone.isEmpty else { return }
    let outcome: CategoryAssignmentZoneOutcome
    do {
      outcome = try await writer.applyFetchedCategoryAssignmentZones(existing: existing, deleted: gone)
    } catch {
      holdsEngineState = true
      Self.logger.error("The write of fetched category assignment zones failed")
      return
    }
    guard attachID == id else { return }
    engine.remove(gone.map { .deleteZone(generation: $0) })
    if outcome.movedFrom != nil {
      await rebuildQueue(engine, writer: writer, id: id)
    } else {
      engine.add(outcome.addedZoneDeletes.map { .deleteZone(generation: $0) })
    }
  }

  private func applyFetchedRecords(
    modified: [CategoryAssignmentCloudRecord], deleted: [CategoryAssignmentCloudRecordName],
    engine: any CategoryAssignmentCloudEngine, writer: DataWriter, id: UUID
  ) async {
    let values = modified.compactMap(CategoryAssignmentCloudMapping.assignment)
    if values.count < modified.count {
      Self.logger.notice("Ignored \(modified.count - values.count, privacy: .public) invalid category assignment records")
    }
    let deletions = deleted.compactMap(CategoryAssignmentCloudMapping.recordID)
    guard !values.isEmpty || !deletions.isEmpty else { return }
    let outcome: CategoryAssignmentApplyOutcome
    do {
      outcome = try await writer.applyFetchedCategoryAssignments(values, deleted: deletions)
    } catch {
      holdsEngineState = true
      Self.logger.error("The write of fetched category assignments failed")
      return
    }
    guard attachID == id else { return }
    if outcome.appliedEntryCount > 0 { appliedVersion &+= 1 }
    if outcome.movedFrom != nil {
      await rebuildQueue(engine, writer: writer, id: id)
    } else {
      engine.remove(outcome.supersededUploads.map { .saveRecord($0) })
    }
  }

  private func applySentRecords(
    saved: [CategoryAssignmentCloudRecordName], failedSaves: [CategoryAssignmentFailedRecordSave],
    deleted: [CategoryAssignmentCloudRecordName], failedDeletes: [CategoryAssignmentFailedRecordDelete],
    engine: any CategoryAssignmentCloudEngine, writer: DataWriter, id: UUID
  ) async {
    var conflicts: [(CategoryAssignmentRecordID, CategoryAssignmentValue?)] = []
    var savedToMissingZone = false
    for failed in failedSaves {
      guard let recordID = CategoryAssignmentCloudMapping.recordID(failed.name) else { continue }
      switch failed.failure {
      case .serverRecordChanged(let server):
        let value = server.flatMap(CategoryAssignmentCloudMapping.assignment).flatMap { $0.0 == recordID ? $0.1 : nil }
        conflicts.append((recordID, value))
      case .zoneNotFound:
        savedToMissingZone = true
      case .other:
        break
      }
    }
    let gone = failedDeletes.filter { $0.failure == .notFound }.compactMap {
      CategoryAssignmentCloudMapping.recordID($0.name)
    }
    let outcome: CategoryAssignmentApplyOutcome
    do {
      outcome = try await writer.applySentCategoryAssignments(
        saved: saved.compactMap(CategoryAssignmentCloudMapping.recordID), conflicts: conflicts,
        deleted: deleted.compactMap(CategoryAssignmentCloudMapping.recordID) + gone)
    } catch {
      Self.logger.error("The write of sent category assignments failed")
      return
    }
    guard attachID == id else { return }
    if outcome.appliedEntryCount > 0 { appliedVersion &+= 1 }
    engine.remove(gone.map { .deleteRecord($0) })
    // The fetch starts after this event ends: no fetch inside an event.
    if savedToMissingZone { startFollowUpFetch() }
  }

  /// A save to a missing zone: a fetch shows whether another device deleted
  /// the zone. When the generation stays, the current zone gets a new save.
  private func startFollowUpFetch() {
    guard followUpFetch == nil, readyEngine != nil, let writer else { return }
    let id = attachID
    let generationBefore = generation
    followUpFetch = Task {
      defer { if attachID == id { followUpFetch = nil } }
      await fetchChanges()
      guard !Task.isCancelled, attachID == id, generation == generationBefore, let engine = readyEngine else { return }
      do {
        guard try await writer.reopenCurrentCategoryAssignmentZone(generation: generationBefore) else { return }
      } catch {
        Self.logger.error("The reopen of the current category assignment zone failed")
        return
      }
      await rebuildQueue(engine, writer: writer, id: id)
    }
  }

  // MARK: - Queue

  private func enterReady(_ engine: any CategoryAssignmentCloudEngine, state: CategoryAssignmentQueueState) async {
    let id = attachID
    phase = .ready(engine)
    apply(state, to: engine)
    await writer?.attachCategoryAssignmentLink(link(recordsResults: true))
    guard attachID == id else { return }
    applicationDidBecomeActive()
  }

  /// The store is the source of truth: the queue drops the changes of other
  /// generations and holds every change that the store needs.
  private func apply(_ state: CategoryAssignmentQueueState, to engine: any CategoryAssignmentCloudEngine) {
    generation = state.generation
    let current = state.generation
    let stale = engine.pendingChanges.filter { change in
      switch change {
      case .saveRecord(let id), .deleteRecord(let id): id.generation != current
      case .saveZone(let zone): zone != current
      case .deleteZone(let zone): zone >= current
      }
    }
    engine.remove(stale)
    engine.add(state.changes)
  }

  private func rebuildQueue(_ engine: any CategoryAssignmentCloudEngine, writer: DataWriter, id: UUID) async {
    let state: CategoryAssignmentQueueState
    do {
      state = try await writer.categoryAssignmentQueueState()
    } catch {
      Self.logger.error("The read of the category assignment state failed")
      return
    }
    guard attachID == id else { return }
    apply(state, to: engine)
  }

  private func link(recordsResults: Bool) -> CategoryAssignmentLink {
    CategoryAssignmentLink(recordsResults: recordsResults) { [weak self] change in
      await self?.queueChanged(change)
    }
  }

  /// Follows a change of the store that a classification, Reclassify All, or
  /// the purge made. Only the `ready` phase changes the queue.
  private func queueChanged(_ change: CategoryAssignmentQueueChange) async {
    switch change {
    case .recorded(let id):
      guard let engine = readyEngine, id.generation == generation else { return }
      engine.add([.saveRecord(id)])
    case .wiped(_, let to):
      generation = to
      guard let engine = readyEngine, let writer else { return }
      await rebuildQueue(engine, writer: writer, id: attachID)
    case .expired(let ids):
      guard let engine = readyEngine else { return }
      engine.add(ids.filter { $0.generation == generation }.map { .deleteRecord($0) })
    }
  }

  #if DEBUG
    /// Returns when the fetch at activation and the fetch after a missing
    /// zone have ended. For tests only.
    func waitForOwnedFetches() async {
      await activationFetch?.value
      await followUpFetch?.value
    }
  #endif
}
