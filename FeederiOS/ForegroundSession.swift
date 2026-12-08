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

/// The periodic sync of `SyncEngine` behind a seam. Each start clears
/// credential residue from the shared URL cache, so a test passes its own
/// control and never reaches that cache.
struct PeriodicSyncControl {
  let isActive: @MainActor () -> Bool
  let start: @MainActor () -> Void
  let stop: @MainActor () -> Void

  /// Each start reads the interval of the Sync Schedule setting, so a new
  /// interval applies from the next start.
  static func live(_ syncEngine: SyncEngine) -> PeriodicSyncControl {
    PeriodicSyncControl(
      isActive: { syncEngine.isPeriodicSyncActive },
      start: { syncEngine.startPeriodicSync(interval: SyncSchedule.interval()) },
      stop: { syncEngine.stopPeriodicSync() })
  }
}

/// Owns the Feedbin work and the classification of the iPhone scene
/// (`STACK.md § 9`): the periodic sync, a sync that the user starts, the
/// read-state routine, the classification loop, and the sync and drain of a
/// background run. The scene work stops when the app goes to the background.
/// An inactive scene keeps it.
@MainActor
@Observable
final class ForegroundSession {
  /// Bumps at each start of the periodic sync. The view runs the session
  /// start work, the retention purge, once for each bump.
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
  private var scenePhase: ScenePhase?
  /// The sync of Try Again or of a new sign-in.
  @ObservationIgnored
  private var userSync: Task<Void, Never>?
  @ObservationIgnored
  private var userSyncID: UUID?
  /// The newest read-state routine that this session started.
  @ObservationIgnored
  private var readStateRoutine: Task<Void, Never>?
  @ObservationIgnored
  private var backgroundWork = BackgroundWork.idle

  init(
    syncEngine: SyncEngine, classificationEngine: ClassificationEngine, periodicSync: PeriodicSyncControl? = nil,
    backgroundRefreshSchedule: BackgroundRefreshSchedule = .none
  ) {
    self.syncEngine = syncEngine
    self.classificationEngine = classificationEngine
    self.periodicSync = periodicSync ?? .live(syncEngine)
    self.backgroundRefreshSchedule = backgroundRefreshSchedule
  }

  // MARK: - Scene and sign-in

  /// Each activation runs the read-state routine first. A periodic sync that
  /// starts in the same step waits for the routine before its first sync.
  func sceneChanged(to phase: ScenePhase) {
    let previous = scenePhase
    scenePhase = phase
    switch phase {
    case .active where previous != .active:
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
      periodicSync.start()
      sessionStartCount += 1
    case .stop:
      periodicSync.stop()
    case .keep:
      break
    }
  }

  /// iOS suspends the app soon after this step. The read and unread intents
  /// are already queued, so the next activation or background refresh pushes
  /// them. The work of a background run continues while that run waits for
  /// it.
  private func enterBackground() {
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

  /// Try Again and a new sign-in start one sync. A second request while that
  /// sync runs does nothing.
  func requestSync() {
    guard userSync == nil else { return }
    let id = UUID()
    userSyncID = id
    userSync = Task {
      await syncEngine.sync()
      if userSyncID == id {
        userSync = nil
        userSyncID = nil
      }
    }
  }

  /// Pull to refresh runs the read-state routine and returns when it ends. It
  /// returns at once when the engine runs no routine, for example during a
  /// sync, which pushes and pulls the read state itself.
  func refreshReadState() async {
    await startReadStateRoutine()?.value
  }

  @discardableResult
  private func startReadStateRoutine() -> Task<Void, Never>? {
    let routine = syncEngine.refreshReadState()
    if let routine { readStateRoutine = routine }
    return routine
  }

  // MARK: - Background refresh

  /// Replaces the pending background refresh request. The submit runs in the
  /// returned task, so the caller decides whether to wait for it.
  @discardableResult
  func scheduleBackgroundRefresh() -> Task<Void, Never> {
    backgroundRefreshSchedule.submit()
  }

  /// Removes the pending background refresh request.
  func cancelBackgroundRefresh() -> Task<Void, Never> {
    backgroundRefreshSchedule.cancel()
  }

  /// The sync, and then the classification drain, of a background run. A
  /// second run joins the work that runs. An activation keeps the work, so it
  /// starts no second sync or drain. An expiration cancels the work only when
  /// no other run waits and the scene is in the background or has no phase,
  /// and returns at once.
  func runBackgroundWork() async -> BackgroundRefreshOutcome {
    // A launch in the background can have no scene phase, so nothing set the
    // hold that keeps the classification loop stopped.
    if scenePhase == nil { classificationEngine.suspendInBackground(keepingBackgroundDrain: true) }
    guard !Task.isCancelled else { return .expired }
    if case .idle = backgroundWork { startBackgroundWork() }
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
      if backgroundWork.id == id { backgroundWork = .idle }
    }
    backgroundWork = .running(id: id, work: work, waitingRuns: 0)
  }

  private func cancelBackgroundWork() {
    backgroundWork.task?.cancel()
    backgroundWork = .idle
  }

  #if DEBUG
    /// The background runs that wait for the work. For tests only.
    var waitingBackgroundRuns: Int { backgroundWork.waitingRuns }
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
