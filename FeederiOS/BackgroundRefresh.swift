import BackgroundTasks
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: "com.calmdonut.feeder", category: "BackgroundRefresh")

/// Submits and cancels the request for the next background refresh. A test
/// and a headless launch pass `.none`, so they never reach `BGTaskScheduler`.
struct BackgroundRefreshSchedule {
  /// Starts one submit and returns its task at once.
  let submit: @MainActor () -> Task<Void, Never>
  /// Starts one cancel of the pending request and returns its task at once.
  let cancel: @MainActor () -> Task<Void, Never>

  static let none = BackgroundRefreshSchedule(submit: { Task {} }, cancel: { Task {} })

  /// A new request replaces the pending one. The SDK forbids the submit on
  /// the main thread, so `submitRequest` must stay `@concurrent`.
  static func live(
    submitRequest: @escaping @concurrent @Sendable () async -> Void = submitToScheduler,
    cancelRequest: @escaping @concurrent @Sendable () async -> Void = cancelInScheduler
  ) -> BackgroundRefreshSchedule {
    BackgroundRefreshSchedule(submit: { Task { await submitRequest() } }, cancel: { Task { await cancelRequest() } })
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
  /// The sync and the drain ran to their end. A failure inside them is
  /// logged, and a pending article stays pending.
  case workEnded
  /// The task expired before the work ended.
  case expired
}

/// The app refresh task of the iPhone (`STACK.md § 9`): one sync, and then
/// one classification drain. SwiftUI registers the task, completes it when
/// `run()` returns, and cancels `run()` when the time expires.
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

  /// The submit of the next request starts first, so a long step or an
  /// expiration does not lose it. A run that finds no signed-in account then
  /// cancels the request, as the background step of the scene submits none.
  /// While the device has not been unlocked since the restart, the submit is
  /// the only step.
  func run() async -> BackgroundRefreshOutcome {
    let submit = session.scheduleBackgroundRefresh()
    let outcome: BackgroundRefreshOutcome
    if let stop = await stopBeforeWork() {
      outcome = stop
    } else {
      outcome = await session.runBackgroundWork()
    }
    // iOS can suspend the app when `run()` returns, so wait for the submit.
    let isSubmitted = await submit.valueUnlessCancelled() != nil
    if outcome == .notSignedIn, isSubmitted {
      _ = await session.cancelBackgroundRefresh().valueUnlessCancelled()
    }
    logger.notice("Background refresh: \(String(describing: outcome), privacy: .public)")
    return outcome
  }

  /// Nil when the store is ready and the account is signed in.
  private func stopBeforeWork() async -> BackgroundRefreshOutcome? {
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
