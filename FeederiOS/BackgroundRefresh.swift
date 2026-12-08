import BackgroundTasks
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: "com.calmdonut.feeder", category: "BackgroundRefresh")

/// Submits and cancels the request for the next background refresh. A test
/// and a headless launch pass `.none`, so they never reach `BGTaskScheduler`.
struct BackgroundRefreshSchedule {
  /// Returns when the submit ends. A failed submit is logged, and the run
  /// continues.
  let submit: @MainActor @Sendable () async -> Void
  /// Returns when the scheduler has no pending request.
  let cancel: @MainActor @Sendable () async -> Void

  static let none = BackgroundRefreshSchedule(submit: {}, cancel: {})

  /// A new request replaces the pending one. The SDK forbids the submit on
  /// the main thread, so `submitRequest` must stay `@concurrent`.
  static func live(
    submitRequest: @escaping @concurrent @Sendable () async -> Void = submitToScheduler,
    cancelRequest: @escaping @concurrent @Sendable () async -> Void = cancelInScheduler
  ) -> BackgroundRefreshSchedule {
    BackgroundRefreshSchedule(submit: { await submitRequest() }, cancel: { await cancelRequest() })
  }

  /// No earliest start: iOS alone decides when the task runs.
  nonisolated static func makeRequest() -> BGAppRefreshTaskRequest {
    let request = BGAppRefreshTaskRequest(identifier: BackgroundRefresh.taskIdentifier)
    request.earliestBeginDate = nil
    return request
  }

  /// A failed submit is logged.
  @concurrent
  nonisolated static func submitToScheduler() async {
    do {
      try await BGTaskScheduler.shared.submitTaskRequest(makeRequest())
    } catch {
      logger.error("Background refresh: submit failed: \(String(describing: error), privacy: .private)")
    }
  }

  @concurrent
  nonisolated static func cancelInScheduler() async {
    BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: BackgroundRefresh.taskIdentifier)
  }
}

/// How one background refresh ended.
enum BackgroundRefreshOutcome: Equatable {
  /// The device has not been unlocked since the restart.
  case protectedDataUnavailable
  /// The store did not open, or its bootstrap failed.
  case storeUnavailable
  /// No account, a failed Keychain read, or the `.awaitingStart` phase.
  case notSignedIn
  /// The run waited for the end of its work: the sync, and then the drain
  /// when the classification rules let it start. A failure inside the work
  /// is logged, and a pending article stays pending.
  case workEnded
  /// A scene was active, or started its periodic sync after the run started,
  /// so the scene owns the sync and the drain. The run started no work.
  case sceneOwnsWork
  /// The task expired before the work ended.
  case expired
}

/// The app refresh task of the iPhone (`STACK.md § 9`). SwiftUI completes
/// the task when `run()` returns and cancels `run()` when the time expires.
@MainActor
final class BackgroundRefresh {
  /// Must match `BGTaskSchedulerPermittedIdentifiers` in `FeederiOS/Info.plist`.
  nonisolated static let taskIdentifier = "com.calmdonut.feeder.ios.refresh"

  private let launch: StoreLaunch
  private let syncEngine: SyncEngine
  private let session: ForegroundSession

  init(launch: StoreLaunch, syncEngine: SyncEngine, session: ForegroundSession) {
    self.launch = launch
    self.syncEngine = syncEngine
    self.session = session
  }

  func run() async -> BackgroundRefreshOutcome {
    let outcome = await runSteps()
    logger.notice("Background refresh: \(String(describing: outcome), privacy: .public)")
    return outcome
  }

  /// iOS can suspend the app at any step after an expiration, so the submit
  /// of the next request ends before the first step that can wait long.
  private func runSteps() async -> BackgroundRefreshOutcome {
    let sessionStartsBeforeRun = session.sessionStartCount
    await session.scheduleBackgroundRefresh().value
    guard !Task.isCancelled else { return .expired }
    guard launch.openStoreIfAvailable() else { return .protectedDataUnavailable }
    // The scene shares the bootstrap, so an expiration ends only this wait.
    let bootstrap = Task { await launch.bootstrap() != nil }
    guard let isReady = await bootstrap.valueUnlessCancelled() else { return .expired }
    guard isReady else { return .storeUnavailable }
    guard !Task.isCancelled else { return .expired }
    await syncEngine.loadAccountAtLaunch()
    guard syncEngine.account.isSignedIn else {
      // The background step of the scene submits no request for this account.
      await session.cancelBackgroundRefresh().value
      return .notSignedIn
    }
    return await session.runBackgroundWork(sessionStartsBeforeRun: sessionStartsBeforeRun)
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
