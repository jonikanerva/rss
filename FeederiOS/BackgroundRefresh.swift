import BackgroundTasks
import Foundation
import OSLog

private let logger = Logger(subsystem: "com.feeder.app", category: "BackgroundRefresh")

/// Submits the request for the next background refresh. A test and a headless
/// launch pass `.none`, so they never reach `BGTaskScheduler`.
struct BackgroundRefreshSchedule {
  let submit: @MainActor () async -> Void

  static let none = BackgroundRefreshSchedule {}

  /// A new request replaces the pending one. iOS decides when the task runs;
  /// the request only sets the earliest start. A failed submit is logged.
  static func live(now: @escaping @MainActor () -> Date = { Date() }) -> BackgroundRefreshSchedule {
    BackgroundRefreshSchedule {
      let request = BGAppRefreshTaskRequest(identifier: BackgroundRefresh.taskIdentifier)
      request.earliestBeginDate = now().addingTimeInterval(BackgroundRefresh.earliestStartDelay)
      do {
        try await BGTaskScheduler.shared.submitTaskRequest(request)
      } catch {
        logger.error("Background refresh: submit failed: \(String(describing: error), privacy: .public)")
      }
    }
  }
}

/// How one background refresh ended.
enum BackgroundRefreshOutcome: Equatable {
  /// The device has not been unlocked since the restart.
  case protectedDataUnavailable
  /// The store did not open, or its bootstrap failed.
  case storeUnavailable
  /// No account, or a failed Keychain read.
  case notSignedIn
  /// The engine started no routine, for example while a sync or an account
  /// save runs.
  case notStarted
  /// The routine ran to its end. A failed request inside it is logged by the
  /// engine and keeps its intents queued.
  case routineEnded
  /// The task expired before the routine ended.
  case expired
}

/// The app refresh task of the iPhone (`STACK.md § 9`): the read-state routine
/// only. SwiftUI registers the task, completes it when `run()` returns, and
/// cancels `run()` when the time expires.
@MainActor
final class BackgroundRefresh {
  /// Must match `BGTaskSchedulerPermittedIdentifiers` in `FeederiOS/Info.plist`.
  static let taskIdentifier = "donut.Feeder.ios.refresh"
  static let earliestStartDelay: TimeInterval = 15 * 60

  private let launch: StoreLaunch
  private let syncEngine: SyncEngine
  private let session: ForegroundSession

  init(launch: StoreLaunch, syncEngine: SyncEngine, session: ForegroundSession) {
    self.launch = launch
    self.syncEngine = syncEngine
    self.session = session
  }

  /// Every path submits the next request first. No step after the protected
  /// data check runs while the device has not been unlocked since the restart.
  func run() async -> BackgroundRefreshOutcome {
    await session.scheduleBackgroundRefresh()
    let outcome = await refresh()
    logger.info("Background refresh: \(String(describing: outcome), privacy: .public)")
    return outcome
  }

  private func refresh() async -> BackgroundRefreshOutcome {
    guard launch.openStoreIfAvailable() else { return .protectedDataUnavailable }
    guard await launch.bootstrap() != nil else { return .storeUnavailable }
    await syncEngine.loadAccountAtLaunch()
    guard syncEngine.account.isSignedIn else { return .notSignedIn }
    return await session.runBackgroundReadState()
  }
}
