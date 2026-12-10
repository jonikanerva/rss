import Observation
import SwiftUI

/// What the iPhone does with the periodic sync after a change of the scene
/// phase or of the sign-in.
enum ForegroundSyncAction: Equatable {
  case start
  case stop
  case keep
}

/// An active scene with a signed-in account starts the periodic sync, and a
/// scene in the background stops it. An inactive scene, for example during an
/// incoming call, keeps the current state.
nonisolated func foregroundSyncAction(
  scenePhase: ScenePhase, isSignedIn: Bool, isPeriodicSyncActive: Bool
) -> ForegroundSyncAction {
  switch scenePhase {
  case .active:
    isSignedIn && !isPeriodicSyncActive ? .start : .keep
  case .background:
    isPeriodicSyncActive ? .stop : .keep
  default:
    .keep
  }
}

/// The periodic sync of `SyncEngine` behind a seam. `start` takes whether
/// the periodic sync adopts the sync of a running background run.
struct PeriodicSyncControl {
  let isActive: @MainActor () -> Bool
  let start: @MainActor (_ adoptingBackgroundSync: Bool) -> Void
  let stop: @MainActor () -> Void

  /// Each start reads the interval of the Sync Schedule setting, so a new
  /// interval applies from the next start.
  static func live(_ syncEngine: SyncEngine) -> PeriodicSyncControl {
    PeriodicSyncControl(
      isActive: { syncEngine.isPeriodicSyncActive },
      start: { syncEngine.startPeriodicSync(interval: SyncSchedule.interval(), adoptingBackgroundSync: $0) },
      stop: { syncEngine.stopPeriodicSync() })
  }
}

/// Owns the Feedbin work and the classification of the iPhone scene and of
/// its background runs (`STACK.md § 9`).
@MainActor
@Observable
final class ForegroundSession {
  /// Bumps at each start of the periodic sync. The view runs the session
  /// start work, the retention purge, once for each bump. A background run
  /// reads it to find a scene sync that started after the run started.
  private(set) var sessionStartCount = 0

  @ObservationIgnored
  private let syncEngine: SyncEngine
  @ObservationIgnored
  private let classificationEngine: ClassificationEngine
  @ObservationIgnored
  private let periodicSync: PeriodicSyncControl
  @ObservationIgnored
  private let backgroundRefreshSchedule: BackgroundRefreshSchedule
  @ObservationIgnored
  private let taxonomySync: TaxonomySync?
  @ObservationIgnored
  private let categoryAssignmentSync: CategoryAssignmentSync?
  @ObservationIgnored
  private var scenePhase: ScenePhase?
  /// The task of pull to refresh, Try Again, or a new sign-in (`requestSync()`).
  @ObservationIgnored
  private var userSync: Task<Void, Never>?
  @ObservationIgnored
  private var userSyncID: UUID?
  /// The newest read-state routine that this session started.
  @ObservationIgnored
  private var readStateRoutine: Task<Void, Never>?
  @ObservationIgnored
  private var backgroundWork = BackgroundWork.idle
  #if DEBUG
    @ObservationIgnored
    private var newestBackgroundWork: Task<Void, Never>?
  #endif
  /// The newest submit or cancel of the background refresh request. Each one
  /// starts after the one before it ends, so the scheduler gets them in order.
  @ObservationIgnored
  private var scheduleChange: Task<Void, Never>?

  init(
    syncEngine: SyncEngine, classificationEngine: ClassificationEngine, periodicSync: PeriodicSyncControl? = nil,
    backgroundRefreshSchedule: BackgroundRefreshSchedule = .none, taxonomySync: TaxonomySync? = nil,
    categoryAssignmentSync: CategoryAssignmentSync? = nil
  ) {
    self.syncEngine = syncEngine
    self.classificationEngine = classificationEngine
    self.periodicSync = periodicSync ?? .live(syncEngine)
    self.backgroundRefreshSchedule = backgroundRefreshSchedule
    self.taxonomySync = taxonomySync
    self.categoryAssignmentSync = categoryAssignmentSync
  }

  // MARK: - Scene and sign-in

  /// Each activation runs the read-state routine first. A periodic sync that
  /// starts in the same step waits for the routine before its first sync. The
  /// taxonomy sync runs from each activation to the background, also with no
  /// signed-in account, so the setup shows the taxonomy of iCloud. Each
  /// activation also fetches the category assignments of iCloud.
  func sceneChanged(to phase: ScenePhase) {
    let previous = scenePhase
    scenePhase = phase
    switch phase {
    case .active where previous != .active:
      taxonomySync?.setActive(true)
      categoryAssignmentSync?.applicationDidBecomeActive()
      startReadStateRoutine()
      applyForegroundSync()
      resumeClassification()
    case .background:
      enterBackground()
    default:
      break
    }
  }

  /// A sign-in that lands while the scene is active starts the periodic sync
  /// and the classification drain.
  func signInChanged() {
    applyForegroundSync()
    if scenePhase == .active { resumeClassification() }
  }

  /// The loop starts only for a signed-in account.
  private func resumeClassification() {
    classificationEngine.resumeInForeground(writer: syncEngine.account.isSignedIn ? syncEngine.writer : nil)
  }

  private func applyForegroundSync() {
    let action = foregroundSyncAction(
      scenePhase: scenePhase ?? .inactive, isSignedIn: syncEngine.account.isSignedIn,
      isPeriodicSyncActive: periodicSync.isActive())
    switch action {
    case .start:
      periodicSync.start(backgroundWork.task != nil)
      sessionStartCount += 1
    case .stop:
      periodicSync.stop()
    case .keep:
      break
    }
  }

  /// iOS suspends the app soon after this step. The read and unread intents
  /// are already queued, so the next activation or background refresh pushes
  /// them.
  private func enterBackground() {
    taxonomySync?.setActive(false)
    userSync?.cancel()
    userSync = nil
    userSyncID = nil
    readStateRoutine?.cancel()
    readStateRoutine = nil
    let isRunWaiting = backgroundWork.waitingRuns > 0
    if !isRunWaiting { cancelBackgroundWork() }
    classificationEngine.suspendInBackground(keepingBackgroundDrain: isRunWaiting)
    applyForegroundSync()
    if syncEngine.account.isSignedIn { scheduleBackgroundRefresh() }
  }

  // MARK: - User actions

  /// Pull to refresh, Try Again, and a new sign-in ask for one sync, which
  /// also pushes and pulls the read state. A request while a sync runs joins
  /// it: the sync of an earlier request, else the periodic sync or the
  /// adopted sync of a background run. The returned task ends with the sync
  /// that serves the request.
  @discardableResult
  func requestSync() -> Task<Void, Never> {
    if let running = userSync ?? syncEngine.runningSync { return running }
    let id = UUID()
    let sync = Task {
      // Another task owner, such as a periodic tick, can claim the engine
      // before this task starts.
      if let running = syncEngine.runningSync {
        await running.value
      } else {
        await syncEngine.sync()
      }
      if userSyncID == id {
        userSync = nil
        userSyncID = nil
      }
    }
    userSync = sync
    userSyncID = id
    return sync
  }

  private func startReadStateRoutine() {
    if let routine = syncEngine.refreshReadState() { readStateRoutine = routine }
  }

  // MARK: - Background refresh

  /// Replaces the pending background refresh request. The returned task ends
  /// when the submit ends.
  @discardableResult
  func scheduleBackgroundRefresh() -> Task<Void, Never> {
    changeSchedule(backgroundRefreshSchedule.submit)
  }

  /// Removes the pending background refresh request.
  @discardableResult
  func cancelBackgroundRefresh() -> Task<Void, Never> {
    changeSchedule(backgroundRefreshSchedule.cancel)
  }

  private func changeSchedule(_ change: @escaping @MainActor @Sendable () async -> Void) -> Task<Void, Never> {
    let previous = scheduleChange
    let next = Task {
      await previous?.value
      await change()
    }
    scheduleChange = next
    return next
  }

  /// The sync, the classification drain, and then the send of the category
  /// assignments, of a background run. A
  /// second run joins the running work. A run starts no work when a scene is
  /// active, or started its periodic sync after `sessionStartsBeforeRun`. An
  /// expiration cancels the work only when no other run waits and no scene is
  /// active or inactive, and returns at once.
  func runBackgroundWork(sessionStartsBeforeRun: Int) async -> BackgroundRefreshOutcome {
    // A launch in the background can have no scene phase, so nothing set the
    // hold that keeps the classification loop stopped.
    if scenePhase == nil { classificationEngine.suspendInBackground(keepingBackgroundDrain: true) }
    guard !Task.isCancelled else { return .expired }
    if case .idle = backgroundWork {
      guard scenePhase != .active, sessionStartCount == sessionStartsBeforeRun else { return .sceneOwnsWork }
      startBackgroundWork()
    }
    guard let id = backgroundWork.id, let work = backgroundWork.task else { return .workEnded }
    backgroundWork.changeWaitingRuns(by: 1, of: id)
    let ended = await work.valueUnlessCancelled() != nil
    backgroundWork.changeWaitingRuns(by: -1, of: id)
    if ended { return .workEnded }
    if backgroundWork.waitingRuns == 0, scenePhase == nil || scenePhase == .background { cancelBackgroundWork() }
    return .expired
  }

  private func startBackgroundWork() {
    let id = UUID()
    let work = Task {
      await syncEngine.syncInBackgroundRun()
      if !Task.isCancelled, syncEngine.account.isSignedIn, let writer = syncEngine.writer {
        await classificationEngine.runBackgroundDrain(writer: writer)
      }
      if !Task.isCancelled { await categoryAssignmentSync?.sendForBackgroundRun() }
      if backgroundWork.id == id { backgroundWork = .idle }
    }
    backgroundWork = .running(id: id, work: work, waitingRuns: 0)
    #if DEBUG
      newestBackgroundWork = work
    #endif
  }

  private func cancelBackgroundWork() {
    backgroundWork.task?.cancel()
    backgroundWork = .idle
  }

  #if DEBUG
    /// The background runs that wait for the work. For tests only.
    var waitingBackgroundRuns: Int { backgroundWork.waitingRuns }

    /// Returns when the newest submit or cancel has ended. For tests only.
    func waitForScheduleChanges() async { await scheduleChange?.value }

    /// Returns when the newest read-state routine of this session has ended.
    /// For tests only.
    func waitForReadStateRoutine() async { await readStateRoutine?.value }

    /// Returns when the newest background work has ended, also after a cancel.
    /// For tests only.
    func waitForBackgroundWork() async { await newestBackgroundWork?.value }
  #endif
}

/// The work of the background runs, and the count of runs that wait for it.
private enum BackgroundWork {
  case idle
  case running(id: UUID, work: Task<Void, Never>, waitingRuns: Int)

  var id: UUID? {
    guard case .running(let id, _, _) = self else { return nil }
    return id
  }

  var task: Task<Void, Never>? {
    guard case .running(_, let work, _) = self else { return nil }
    return work
  }

  var waitingRuns: Int {
    guard case .running(_, _, let waitingRuns) = self else { return 0 }
    return waitingRuns
  }

  mutating func changeWaitingRuns(by change: Int, of workID: UUID) {
    guard case .running(let id, let work, let waitingRuns) = self, id == workID else { return }
    self = .running(id: id, work: work, waitingRuns: max(0, waitingRuns + change))
  }
}
