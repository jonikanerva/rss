import Foundation
import OSLog
import Observation
import os

/// The result of one unit of work of the category assignment sync.
nonisolated enum CategoryAssignmentUnitResult: Sendable, Equatable {
  /// The operation ended without an error, and every store write of its
  /// events committed.
  case committed
  case failed
  case timedOut
  case cancelled
  /// The sync has no ready engine, or the engine was replaced.
  case unavailable
}

/// Shares the category of each article between the devices of the user
/// through the private iCloud database. `STACK.md § 5 → Category assignment
/// sync` states the rules, and § 9 → Category assignment sync the task owners.
@MainActor
@Observable
final class CategoryAssignmentSync {
  enum Phase {
    /// No engine: a build without the live engine, a test host, a preview,
    /// before `attach(writer:)`, or after a retire.
    case off
    case accountUnavailable(any CategoryAssignmentCloudEngine)
    case ready(any CategoryAssignmentCloudEngine)
  }

  typealias EngineFactory = @MainActor (Data?, any CategoryAssignmentCloudEventHandler) -> any CategoryAssignmentCloudEngine

  /// The longest wait for one fetch or one send.
  nonisolated static let operationLimit: Duration = .seconds(30)

  /// Bumps after each apply that changed the category of an entry.
  private(set) var appliedVersion = 0

  @ObservationIgnored
  private(set) var phase = Phase.off
  @ObservationIgnored
  private let makeEngine: EngineFactory?
  @ObservationIgnored
  private let sleep: @Sendable (Duration) async throws -> Void
  @ObservationIgnored
  private var writer: DataWriter?
  /// Changes at each attach, stop, retire, and new engine. A callback or a
  /// step after an await acts only while its token is current.
  @ObservationIgnored
  private var token = UUID()
  /// The engine holds its handler weakly, so the sync keeps it.
  @ObservationIgnored
  private var engineHandler: EngineHandler?
  /// True after a committed fetch of the current engine, until a save meets a
  /// missing zone. Saves wait for it.
  @ObservationIgnored
  private var hasCommittedFetch = false
  /// True after a retire, until the next owned trigger builds a new engine.
  @ObservationIgnored
  private var needsRestart = false
  /// Operations of any engine that have not ended. A new engine starts only
  /// when it is zero.
  @ObservationIgnored
  private var runningOperations = 0
  @ObservationIgnored
  private var inFlightFetch: (id: UUID, task: Task<CategoryAssignmentUnitResult, Never>)?
  @ObservationIgnored
  private var ownedFetch: (id: UUID, task: Task<Void, Never>)?
  @ObservationIgnored
  private var retireCancel: Task<Void, Never>?

  nonisolated private static let logger = Logger(subsystem: "com.calmdonut.feeder", category: "CategoryAssignmentSync")

  /// A nil `makeEngine` keeps the sync off for the life of the object.
  init(
    makeEngine: EngineFactory?,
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

  /// Attaches the writer link, then builds the engine from the stored engine
  /// state. Call once for each store open.
  func attach(writer: DataWriter) async {
    await stop()
    guard makeEngine != nil else { return }
    let id = UUID()
    token = id
    self.writer = writer
    await writer.attachCategoryAssignmentLink(link(recordsResults: false))
    guard token == id else { return }
    await start(writer: writer, id: id)
  }

  /// Ends every task of this object and cancels the operations of the engine.
  func stop() async {
    token = UUID()
    ownedFetch?.task.cancel()
    ownedFetch = nil
    inFlightFetch?.task.cancel()
    inFlightFetch = nil
    let engine = engine
    let writer = writer
    phase = .off
    engineHandler = nil
    hasCommittedFetch = false
    needsRestart = false
    self.writer = nil
    await writer?.attachCategoryAssignmentLink(nil)
    await engine?.cancelOperations()
  }

  /// Fetches the changes of iCloud at each activation of the app.
  func applicationDidBecomeActive() {
    guard writer != nil, readyEngine != nil || needsRestart, ownedFetch == nil else { return }
    let id = UUID()
    ownedFetch = (
      id,
      Task {
        await restartIfNeeded()
        _ = await fetchChanges()
        if ownedFetch?.id == id { ownedFetch = nil }
      }
    )
  }

  /// Builds an engine for `id` and enters `ready` when the account is
  /// available. The store reads run after each await.
  private func start(writer: DataWriter, id: UUID) async {
    guard let makeEngine else { return }
    let state: Data?
    do {
      state = try await writer.categoryAssignmentEngineState()
    } catch {
      Self.logger.error("The read of the category assignment engine state failed")
      return
    }
    guard token == id else { return }
    let handler = EngineHandler(token: id, sync: self)
    let engine = makeEngine(state, handler)
    engineHandler = handler
    hasCommittedFetch = false
    phase = .accountUnavailable(engine)
    let status = await engine.accountStatus()
    guard token == id, case .accountUnavailable = phase, status == .available else { return }
    await enterReady(engine, id: id)
  }

  private func enterReady(_ engine: any CategoryAssignmentCloudEngine, id: UUID) async {
    phase = .ready(engine)
    await writer?.attachCategoryAssignmentLink(link(recordsResults: true))
    guard token == id else { return }
    await reconcile(id)
    guard token == id else { return }
    applicationDidBecomeActive()
  }

  /// Drops the current engine: its later events change nothing. The writer
  /// link stays, so stored rows still apply to new entries.
  private func retire(_ id: UUID) async {
    guard token == id, let writer else { return }
    token = UUID()
    phase = .off
    engineHandler = nil
    hasCommittedFetch = false
    needsRestart = true
    await writer.attachCategoryAssignmentLink(link(recordsResults: false))
  }

  /// After a retire, builds a new engine from the stored engine state, but
  /// only when no operation of an earlier engine still runs.
  private func restartIfNeeded() async {
    guard needsRestart, runningOperations == 0, let writer else { return }
    needsRestart = false
    let id = UUID()
    token = id
    await start(writer: writer, id: id)
  }

  // MARK: - Units of work

  /// The fetch before a classification drain. It joins a fetch in flight. A
  /// cancel of the caller cancels only a fetch that this call started.
  @discardableResult
  func fetchBeforeDrain() async -> CategoryAssignmentUnitResult {
    await restartIfNeeded()
    return await fetchChanges()
  }

  /// The send at the end of a background run of the iPhone.
  @discardableResult
  func sendForBackgroundRun() async -> CategoryAssignmentUnitResult {
    guard let engine = readyEngine else { return .unavailable }
    guard !Task.isCancelled else { return .cancelled }
    let id = token
    await reconcile(id)
    return await runUnit(engine, id: id) { try await engine.sendChanges() }
  }

  private func fetchChanges() async -> CategoryAssignmentUnitResult {
    guard let engine = readyEngine else { return .unavailable }
    guard !Task.isCancelled else { return .cancelled }
    if let running = inFlightFetch { return await running.task.valueUnlessCancelled() ?? .cancelled }
    let id = token
    let fetchID = UUID()
    let task = Task { () -> CategoryAssignmentUnitResult in
      let result = await runUnit(engine, id: id) { try await engine.fetchChanges() }
      if inFlightFetch?.id == fetchID { inFlightFetch = nil }
      guard result == .committed else { return result }
      hasCommittedFetch = true
      await reconcile(id)
      return token == id ? .committed : .failed
    }
    inFlightFetch = (fetchID, task)
    return await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
  }

  /// Runs one engine operation for at most `operationLimit`. The operation
  /// starts only while the caller is not cancelled and `id` is current. A
  /// cancel of the caller cancels the operation and waits for its end within
  /// the limit. A timeout retires the engine and returns at once.
  private func runUnit(
    _ engine: any CategoryAssignmentCloudEngine, id: UUID,
    _ operation: @escaping @MainActor () async throws -> Void
  ) async -> CategoryAssignmentUnitResult {
    guard !Task.isCancelled else { return .cancelled }
    guard token == id else { return .unavailable }
    let race = UnitRace()
    let limit = Self.operationLimit
    let operationTask = Task {
      guard !Task.isCancelled, token == id else {
        race.post(.notAdmitted)
        return
      }
      runningOperations += 1
      race.markAdmitted()
      var succeeded = true
      do {
        try await operation()
      } catch {
        succeeded = false
        if !(error is CancellationError) { Self.logger.error("A category assignment sync operation failed") }
      }
      runningOperations -= 1
      race.post(.ended(succeeded: succeeded))
    }
    let timer = Task { [sleep] in
      try? await sleep(limit)
      race.post(.timedOut)
    }
    defer { timer.cancel() }
    var callerCancelled = false
    while true {
      let event: UnitRace.Event
      if callerCancelled {
        event = await race.next()
      } else {
        event = await withTaskCancellationHandler {
          await race.next()
        } onCancel: {
          race.post(.callerCancelled)
        }
      }
      switch event {
      case .notAdmitted:
        return callerCancelled ? .cancelled : .unavailable
      case .ended(let succeeded):
        if callerCancelled { return .cancelled }
        return succeeded && token == id ? .committed : .failed
      case .callerCancelled:
        callerCancelled = true
        operationTask.cancel()
        if race.isAdmitted { await engine.cancelOperations() }
      case .timedOut:
        await retire(id)
        retireCancel = Task { await engine.cancelOperations() }
        return callerCancelled ? .cancelled : .timedOut
      }
    }
  }

  // MARK: - Events

  fileprivate func handle(_ event: CategoryAssignmentCloudEvent, token eventToken: UUID) async {
    guard eventToken == token, let writer, let engine else { return }
    switch event {
    case .stateUpdate(let data):
      do {
        try await writer.saveCategoryAssignmentEngineState(data)
      } catch {
        Self.logger.error("The write of the category assignment engine state failed")
      }
    case .accountChange(let change):
      await accountChanged(change, engine: engine, writer: writer, id: eventToken)
    case .fetchedZoneDeletions(let deletions):
      guard readyEngine != nil, deletions.contains(where: { $0.zoneName == CategoryAssignmentCloudMapping.zoneName })
      else { return }
      do {
        try await writer.deleteCategoryAssignmentRows()
      } catch {
        Self.logger.error("The delete of the category assignments after a zone delete failed")
        await retire(eventToken)
      }
    case .fetchedRecords(let modified, let deleted):
      guard readyEngine != nil else { return }
      await applyFetchedRecords(modified: modified, deleted: deleted, writer: writer, id: eventToken)
    case .sentRecords(let saved, let failedSaves, let deleted, let failedDeletes):
      guard readyEngine != nil else { return }
      await applySentRecords(
        saved: saved, failedSaves: failedSaves, deleted: deleted, failedDeletes: failedDeletes, engine: engine,
        writer: writer, id: eventToken)
    }
  }

  fileprivate func records(for saves: [Int], token eventToken: UUID) async -> [CategoryAssignmentCloudRecord] {
    guard eventToken == token, hasCommittedFetch, let writer, let engine = readyEngine else { return [] }
    let values: [Int: CategoryAssignmentValue]
    do {
      values = try await writer.categoryAssignmentUploads(saves)
    } catch {
      Self.logger.error("The read of category assignment uploads failed")
      return []
    }
    guard eventToken == token, hasCommittedFetch else { return [] }
    engine.remove(saves.filter { values[$0] == nil }.map { .saveRecord($0) })
    return saves.compactMap { values[$0].map(CategoryAssignmentCloudMapping.cloudRecord) }
  }

  /// A sign-out or an account switch drops the engine, deletes the copy rows
  /// and the engine state, and builds a new engine. After a failed delete,
  /// the sync stays off until the next attach.
  private func accountChanged(
    _ change: CategoryAssignmentAccountChange, engine: any CategoryAssignmentCloudEngine, writer: DataWriter, id: UUID
  ) async {
    if change == .signIn {
      guard case .accountUnavailable = phase else { return }
      await enterReady(engine, id: id)
      return
    }
    let newID = UUID()
    token = newID
    phase = .off
    engineHandler = nil
    hasCommittedFetch = false
    needsRestart = false
    await writer.attachCategoryAssignmentLink(link(recordsResults: false))
    guard token == newID else { return }
    do {
      try await writer.clearCategoryAssignments()
    } catch {
      Self.logger.error("The clear of the category assignments after an account change failed")
      return
    }
    guard token == newID else { return }
    await start(writer: writer, id: newID)
  }

  private func applyFetchedRecords(
    modified: [CategoryAssignmentCloudRecord], deleted: [CategoryAssignmentCloudRecordName], writer: DataWriter,
    id: UUID
  ) async {
    let values = modified.compactMap(CategoryAssignmentCloudMapping.assignment)
    if values.count < modified.count {
      Self.logger.notice("Ignored \(modified.count - values.count, privacy: .public) invalid category assignment records")
    }
    let deletions = deleted.compactMap(CategoryAssignmentCloudMapping.entryID)
    guard !values.isEmpty || !deletions.isEmpty else { return }
    let applied: Int
    do {
      applied = try await writer.applyFetchedCategoryAssignments(values, deleted: deletions)
    } catch {
      Self.logger.error("The write of fetched category assignments failed")
      await retire(id)
      return
    }
    if applied > 0 { appliedVersion &+= 1 }
  }

  private func applySentRecords(
    saved: [CategoryAssignmentCloudRecordName], failedSaves: [CategoryAssignmentFailedRecordSave],
    deleted: [CategoryAssignmentCloudRecordName], failedDeletes: [CategoryAssignmentFailedRecordDelete],
    engine: any CategoryAssignmentCloudEngine, writer: DataWriter, id: UUID
  ) async {
    var conflicts: [(entryID: Int, server: CategoryAssignmentValue?)] = []
    var savedToMissingZone = false
    for failed in failedSaves {
      guard let entryID = CategoryAssignmentCloudMapping.entryID(failed.name) else { continue }
      switch failed.failure {
      case .serverRecordChanged(let server):
        let value = server.flatMap(CategoryAssignmentCloudMapping.assignment).flatMap { $0.entryID == entryID ? $0 : nil }
        conflicts.append((entryID, value))
      case .zoneNotFound:
        savedToMissingZone = true
      case .other:
        break
      }
    }
    let gone = failedDeletes.filter { $0.failure == .notFound }.compactMap { CategoryAssignmentCloudMapping.entryID($0.name) }
    if savedToMissingZone {
      // Saves wait for the next committed fetch.
      hasCommittedFetch = false
      engine.remove(engine.pendingChanges.filter { if case .deleteRecord = $0 { false } else { true } })
    }
    let applied: Int
    do {
      applied = try await writer.applySentCategoryAssignments(
        saved: saved.compactMap(CategoryAssignmentCloudMapping.entryID), conflicts: conflicts,
        deleted: deleted.compactMap(CategoryAssignmentCloudMapping.entryID) + gone)
    } catch {
      Self.logger.error("The write of sent category assignments failed")
      return
    }
    guard token == id else { return }
    if applied > 0 { appliedVersion &+= 1 }
  }

  // MARK: - Queue

  /// Sets the queue of the engine to the changes that the store needs. Saves
  /// join only after a committed fetch.
  private func reconcile(_ id: UUID) async {
    guard let writer, readyEngine != nil else { return }
    let state: CategoryAssignmentQueueState
    do {
      state = try await writer.categoryAssignmentQueueState()
    } catch {
      Self.logger.error("The read of the category assignment queue failed")
      return
    }
    guard token == id, let engine = readyEngine else { return }
    let desired = state.changes(includesSaves: hasCommittedFetch)
    let desiredSet = Set(desired)
    engine.remove(engine.pendingChanges.filter { !desiredSet.contains($0) })
    engine.add(desired)
  }

  private func link(recordsResults: Bool) -> CategoryAssignmentLink {
    CategoryAssignmentLink(recordsResults: recordsResults) { [weak self] change in
      self?.queueChanged(change)
    }
  }

  /// Follows a change of the store that a classification or the purge made.
  private func queueChanged(_ change: CategoryAssignmentQueueChange) {
    guard let engine = readyEngine else { return }
    switch change {
    case .recorded(let entryID):
      guard hasCommittedFetch else { return }
      engine.add([.saveZone, .saveRecord(entryID)])
    case .expired(let entryIDs):
      engine.add(entryIDs.map { .deleteRecord($0) })
    }
  }

  #if DEBUG
    /// Returns when the owned fetch has ended. For tests only.
    func waitForOwnedFetches() async {
      await ownedFetch?.task.value
    }

    var isRestartPending: Bool { needsRestart }
    var operationsInFlight: Int { runningOperations }
  #endif
}

// MARK: - Engine handler

/// The handler of one engine. It carries the token of its engine, so a late
/// call of a replaced engine changes nothing.
@MainActor
private final class EngineHandler: CategoryAssignmentCloudEventHandler {
  let token: UUID
  weak var sync: CategoryAssignmentSync?

  init(token: UUID, sync: CategoryAssignmentSync) {
    self.token = token
    self.sync = sync
  }

  func handle(_ event: CategoryAssignmentCloudEvent) async {
    await sync?.handle(event, token: token)
  }

  func records(for saves: [Int]) async -> [CategoryAssignmentCloudRecord] {
    await sync?.records(for: saves, token: token) ?? []
  }
}

// MARK: - Unit race

/// The events of one unit in arrival order: the end of the operation, the
/// timer, and a cancel of the caller. A post from any thread wakes the wait.
nonisolated private final class UnitRace: Sendable {
  enum Event: Sendable {
    case notAdmitted
    case ended(succeeded: Bool)
    case timedOut
    case callerCancelled
  }

  private struct State {
    var events: [Event] = []
    var waiter: CheckedContinuation<Event, Never>?
    var isAdmitted = false
  }

  private let state = OSAllocatedUnfairLock(initialState: State())

  var isAdmitted: Bool { state.withLock { $0.isAdmitted } }

  func markAdmitted() {
    state.withLock { $0.isAdmitted = true }
  }

  func post(_ event: Event) {
    let waiter = state.withLock { state -> CheckedContinuation<Event, Never>? in
      guard let waiter = state.waiter else {
        state.events.append(event)
        return nil
      }
      state.waiter = nil
      return waiter
    }
    waiter?.resume(returning: event)
  }

  /// The next event. The wait does not end at a cancel.
  func next() async -> Event {
    await withCheckedContinuation { continuation in
      let event = state.withLock { state -> Event? in
        guard state.events.isEmpty else { return state.events.removeFirst() }
        state.waiter = continuation
        return nil
      }
      if let event { continuation.resume(returning: event) }
    }
  }
}
