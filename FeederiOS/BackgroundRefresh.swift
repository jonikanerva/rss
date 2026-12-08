import BackgroundTasks
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: "com.calmdonut.feeder", category: "BackgroundRefresh")

/// Submits the request for the next background refresh. A test and a headless
/// launch pass `.none`, so they never reach `BGTaskScheduler`.
struct BackgroundRefreshSchedule {
  /// Starts one submit and returns its task at once.
  let submit: @MainActor () -> Task<Void, Never>

  static let none = BackgroundRefreshSchedule { Task {} }

  /// A new request replaces the pending one. iOS decides when the task runs;
  /// the request only sets the earliest start. The SDK forbids the submit on
  /// the main thread, so `submitRequest` must stay `@concurrent`.
  static func live(
    now: @escaping @MainActor () -> Date = { Date() },
    submitRequest: @escaping @concurrent @Sendable (Date) async -> Void = submitToScheduler
  ) -> BackgroundRefreshSchedule {
    BackgroundRefreshSchedule {
      let earliestBeginDate = now().addingTimeInterval(BackgroundRefresh.earliestStartDelay)
      return Task { await submitRequest(earliestBeginDate) }
    }
  }

  /// A failed submit is logged.
  @concurrent
  nonisolated static func submitToScheduler(earliestBeginDate: Date) async {
    let request = BGAppRefreshTaskRequest(identifier: BackgroundRefresh.taskIdentifier)
    request.earliestBeginDate = earliestBeginDate
    do {
      try await BGTaskScheduler.shared.submitTaskRequest(request)
    } catch {
      logger.error("Background refresh: submit failed: \(String(describing: error), privacy: .public)")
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
  nonisolated static let taskIdentifier = "com.calmdonut.feeder.ios.refresh"
  static let earliestStartDelay: TimeInterval = 15 * 60

  private let launch: StoreLaunch
  private let syncEngine: SyncEngine
  private let session: ForegroundSession

  init(launch: StoreLaunch, syncEngine: SyncEngine, session: ForegroundSession) {
    self.launch = launch
    self.syncEngine = syncEngine
    self.session = session
  }

  /// A run submits the next request unless the account read finds no
  /// signed-in account, as the background step of the scene does. No step
  /// after the protected data check runs while the device has not been
  /// unlocked since the restart.
  func run() async -> BackgroundRefreshOutcome {
    let outcome: BackgroundRefreshOutcome
    var submit: Task<Void, Never>?
    if let stop = await stopBeforeRoutine() {
      if stop != .notSignedIn { submit = session.scheduleBackgroundRefresh() }
      outcome = stop
    } else {
      submit = session.scheduleBackgroundRefresh()
      outcome = await session.runBackgroundReadState()
    }
    // iOS can suspend the app when `run()` returns, so wait for the submit.
    _ = await submit?.valueUnlessCancelled()
    logger.info("Background refresh: \(String(describing: outcome), privacy: .public)")
    return outcome
  }

  /// Nil when the store is ready and the account is signed in.
  private func stopBeforeRoutine() async -> BackgroundRefreshOutcome? {
    guard launch.openStoreIfAvailable() else { return .protectedDataUnavailable }
    // The scene shares the bootstrap, so an expiration ends only this wait.
    let bootstrap = Task { await launch.bootstrap() != nil }
    guard let isReady = await bootstrap.valueUnlessCancelled() else { return .expired }
    guard isReady else { return .storeUnavailable }
    // An expiration does not end the Keychain read (`STACK.md § 9`).
    await syncEngine.loadAccountAtLaunch()
    return syncEngine.account.isSignedIn ? nil : .notSignedIn
  }
}

extension Task where Failure == Never {
  /// The value of the task, or nil at once when the calling task is cancelled.
  /// The task keeps running, and the watcher task ends when it ends.
  func valueUnlessCancelled() async -> Success? {
    let (values, continuation) = AsyncStream<Success>.makeStream()
    Task<Void, Never> {
      continuation.yield(await value)
      continuation.finish()
    }
    for await value in values { return value }
    return nil
  }
}
