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
/// read-state routine, and the classification drain. All of it stops when the
/// app goes to the background. An inactive scene keeps it. In the background,
/// only the read-state routine of a background refresh runs.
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
  /// The request submit of the newest background step.
  @ObservationIgnored
  private var backgroundRefreshSubmit: Task<Void, Never>?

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
  /// them.
  private func enterBackground() {
    userSync?.cancel()
    userSync = nil
    userSyncID = nil
    readStateRoutine?.cancel()
    readStateRoutine = nil
    classificationEngine.suspendInBackground()
    applyForegroundSync()
    if syncEngine.account.isSignedIn {
      backgroundRefreshSubmit = Task { await scheduleBackgroundRefresh() }
    }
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

  /// Replaces the pending background refresh request.
  func scheduleBackgroundRefresh() async {
    await backgroundRefreshSchedule.submit()
  }

  /// The read-state routine of a background refresh. It starts no sync and no
  /// classification. An active scene owns the routine: the refresh joins it
  /// and never cancels it. Otherwise the expiration cancels the routine and
  /// returns at once; a push that started still ends in its own task.
  func runBackgroundReadState() async -> BackgroundRefreshOutcome {
    // A launch in the background can have no scene phase, so nothing set the
    // hold that keeps classification stopped.
    if scenePhase == nil { classificationEngine.suspendInBackground() }
    guard !Task.isCancelled else { return .expired }
    guard var routine = syncEngine.refreshReadState() else { return .notStarted }
    if routine.isCancelled {
      // The background step cancelled this routine, so it pulls nothing. Wait
      // for the end of its push, then start a new routine.
      guard await waitUnlessCancelled(for: routine) else { return .expired }
      guard let next = syncEngine.refreshReadState() else { return .notStarted }
      routine = next
    }
    if await waitUnlessCancelled(for: routine) { return .routineEnded }
    if scenePhase != .active { routine.cancel() }
    return .expired
  }

  /// True when `task` ends. False, at once, when the calling task is cancelled:
  /// the stream iteration ends on cancellation, and `task` keeps running. The
  /// watcher task ends when `task` ends.
  private func waitUnlessCancelled(for task: Task<Void, Never>) async -> Bool {
    let (ended, continuation) = AsyncStream<Never>.makeStream()
    Task {
      await task.value
      continuation.finish()
    }
    for await _ in ended {}
    return !Task.isCancelled
  }
}
