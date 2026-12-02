import Foundation
import Security
import SwiftData
import SwiftUI
import Testing

@testable import Feeder

/// Counts the background refresh requests, so no test reaches `BGTaskScheduler`.
@MainActor
private final class RecordingSchedule {
  private(set) var submitCount = 0

  var schedule: BackgroundRefreshSchedule {
    BackgroundRefreshSchedule { self.submitCount += 1 }
  }
}

/// Stands in for the protected-data state of the device.
@MainActor
private final class DeviceLock {
  var isProtectedDataAvailable: Bool

  init(isProtectedDataAvailable: Bool) {
    self.isProtectedDataAvailable = isProtectedDataAvailable
  }

  var probe: ProtectedDataProbe {
    ProtectedDataProbe { self.isProtectedDataAvailable }
  }
}

/// Records the periodic-sync starts of a session, so no test starts the real
/// periodic sync.
@MainActor
private final class PeriodicSyncStarts {
  private(set) var isActive = false
  private(set) var startCount = 0

  var control: PeriodicSyncControl {
    PeriodicSyncControl(
      isActive: { self.isActive },
      start: {
        self.isActive = true
        self.startCount += 1
      },
      stop: { self.isActive = false })
  }
}

/// Pins the launch path of the iPhone app before the store opens
/// (`STACK.md § 9`).
@MainActor
@Suite("Store launch", .serialized, .timeLimit(.minutes(1)))
struct StoreLaunchTests {
  @MainActor
  private final class Counts {
    var opens = 0
    var bootstraps = 0
  }

  private func makeLaunch(
    lock: DeviceLock, counts: Counts, writer: DataWriter, openPhase: StorePhase? = nil
  ) -> StoreLaunch {
    StoreLaunch(
      configuration: AppLaunch.makeStoreConfiguration(isStoredInMemoryOnly: true),
      protectedData: lock.probe,
      openStore: { _ in
        counts.opens += 1
        return openPhase ?? .ready(writer.modelContainer)
      },
      startOverStore: { _ in .ready(writer.modelContainer) },
      runBootstrap: { container in
        counts.bootstraps += 1
        let reader = await DataReader.makeDetached(modelContainer: container)
        return .ready(StoreActors(writer: writer, reader: reader))
      })
  }

  @Test("Without protected data the launch opens no store and runs no bootstrap")
  func closedProtectedDataOpensNothing() async throws {
    let lock = DeviceLock(isProtectedDataAvailable: false)
    let counts = Counts()
    let launch = makeLaunch(lock: lock, counts: counts, writer: try await DataWriterTestSupport.makeWriter())

    #expect(!launch.openStoreIfAvailable())
    #expect(await launch.bootstrap() == nil)
    #expect(launch.storePhase == nil)
    #expect(counts.opens == 0)
    #expect(counts.bootstraps == 0)

    lock.isProtectedDataAvailable = true
    #expect(launch.openStoreIfAvailable())
    #expect(launch.openStoreIfAvailable())
    #expect(counts.opens == 1)
  }

  @Test("Two callers share one bootstrap of the open store")
  func bootstrapRunsOncePerOpen() async throws {
    let counts = Counts()
    let launch = makeLaunch(
      lock: DeviceLock(isProtectedDataAvailable: true), counts: counts,
      writer: try await DataWriterTestSupport.makeWriter())
    launch.openStoreIfAvailable()

    let first = BoundedTask { await launch.bootstrap() }
    let second = BoundedTask { await launch.bootstrap() }

    let firstStore = try #require(try await first.value("the first bootstrap ends") ?? nil)
    let secondStore = try #require(try await second.value("the second bootstrap ends") ?? nil)
    #expect(firstStore.writer === secondStore.writer)
    #expect(counts.bootstraps == 1)
    guard case .ready = launch.bootstrapPhase else {
      Issue.record("Expected a ready bootstrap phase")
      return
    }
  }

  @Test("A store that does not open runs no bootstrap")
  func failedOpenRunsNoBootstrap() async throws {
    let counts = Counts()
    let launch = makeLaunch(
      lock: DeviceLock(isProtectedDataAvailable: true), counts: counts,
      writer: try await DataWriterTestSupport.makeWriter(), openPhase: .failed(.openFailed(detail: "test")))

    #expect(launch.openStoreIfAvailable())
    #expect(await launch.bootstrap() == nil)
    #expect(counts.bootstraps == 0)
  }

  /// A locked device past its first unlock reads the store file, and a file
  /// that does not exist or holds no byte reads as unavailable.
  @Test
  func storeFileProbeNeedsOneReadableByte() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "StoreLaunchTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let missing = folder.appending(path: "missing.store")
    let empty = folder.appending(path: "empty.store")
    let store = folder.appending(path: "Feeder.store")
    try Data().write(to: empty)
    try Data([0x53]).write(to: store)

    #expect(!ProtectedDataProbe.canReadFirstByte(of: missing))
    #expect(!ProtectedDataProbe.canReadFirstByte(of: empty))
    #expect(ProtectedDataProbe.canReadFirstByte(of: store))
  }
}

/// Pins the app refresh task of the iPhone: the read-state routine only, one
/// new request on every path, and the order with the scene (`STACK.md § 9`).
@MainActor
@Suite("Background refresh", .serialized, .timeLimit(.minutes(1)))
struct BackgroundRefreshTests {
  private static let credentials = FeedbinCredentials(username: "reader@example.com", password: "secret")

  /// One app: the engines, the session, and the launch over one in-memory
  /// writer. The engine starts in `.checking`, as at a launch.
  @MainActor
  private struct Harness {
    let client = FakeFeedbinClient()
    let credentialStore: RecordingFeedbinCredentialStore
    let lock: DeviceLock
    let schedule = RecordingSchedule()
    let periodicSync = PeriodicSyncStarts()
    let provider = FakeClassificationProvider()
    let writer: DataWriter
    let engine: SyncEngine
    let classification: ClassificationEngine
    let session: ForegroundSession
    let launch: StoreLaunch
    let refresh: BackgroundRefresh

    init(
      defaults: UserDefaults, credentials: Result<FeedbinCredentials?, KeychainError>,
      isProtectedDataAvailable: Bool, openPhase: StorePhase?, loadGate: AsyncGate?
    ) async throws {
      credentialStore = RecordingFeedbinCredentialStore(loadResult: credentials, loadGate: loadGate)
      lock = DeviceLock(isProtectedDataAvailable: isProtectedDataAvailable)
      let writer = try await DataWriterTestSupport.makeWriter()
      self.writer = writer
      let client = client
      let timer = ManualSleep()
      let engine = SyncEngine(
        defaults: defaults, credentialStore: credentialStore, makeClient: { _ in client },
        sleep: { try await timer.sleep($0) })
      self.engine = engine
      let clock = ClassificationSleepRecorder()
      let provider = provider
      classification = ClassificationEngine(providerFactoryOverride: { provider }, sleep: { try await clock.sleep($0) })
      session = ForegroundSession(
        syncEngine: engine, classificationEngine: classification, periodicSync: periodicSync.control,
        backgroundRefreshSchedule: schedule.schedule)
      launch = StoreLaunch(
        configuration: AppLaunch.makeStoreConfiguration(isStoredInMemoryOnly: true),
        protectedData: lock.probe,
        openStore: { _ in openPhase ?? .ready(writer.modelContainer) },
        runBootstrap: { container in
          engine.attachWriter(writer)
          let reader = await DataReader.makeDetached(modelContainer: container)
          return .ready(StoreActors(writer: writer, reader: reader))
        })
      refresh = BackgroundRefresh(launch: launch, syncEngine: engine, session: session)
    }

    /// Entries 1 and 2 unread, in a feed, with one category, so a drain that
    /// starts sends them to the provider.
    func seedUnreadEntries() async throws {
      try await writer.addCategory(label: "tech", displayName: "Tech", description: "Technology", sortOrder: 0)
      try await writer.addCategory(
        label: uncategorizedLabel, displayName: "Uncategorized", description: "Fallback", sortOrder: 1)
      try await writer.syncFeeds([try FeedbinFixtures.subscription(id: 1, feedId: 100)])
      let entries = try [1, 2].map { try FeedbinFixtures.entry(id: $0, feedId: 100) }
      _ = try await writer.persistEntries(entries, unreadIDs: [1, 2])
    }

    func isRead(_ id: Int) async throws -> Bool? {
      try await writer.fetchEntrySnapshot(feedbinEntryID: id)?.isRead
    }

    /// No full sync, no periodic sync, no backfill, no extracted-content
    /// fetch, and no classification.
    func expectReadStateWorkOnly() async {
      #expect(await client.fetchSubscriptionsCallCount == 0)
      #expect(await client.fetchEntryPagesCallCount == 0)
      #expect(await client.extractedContentCallLog.isEmpty)
      #expect(periodicSync.startCount == 0)
      #expect(!engine.hasScheduledSyncWork)
      #expect(!engine.isSyncing)
      #expect(classification.currentClassificationTaskID == nil)
      #expect(await provider.callCount == 0)
    }
  }

  private let isolatedDefaults: IsolatedDefaults

  init() throws {
    isolatedDefaults = try IsolatedDefaults("BackgroundRefresh")
  }

  private func makeApp(
    credentials: Result<FeedbinCredentials?, KeychainError> = .success(Self.credentials),
    isProtectedDataAvailable: Bool = true, openPhase: StorePhase? = nil, loadGate: AsyncGate? = nil
  ) async throws -> Harness {
    try await Harness(
      defaults: isolatedDefaults.defaults, credentials: credentials,
      isProtectedDataAvailable: isProtectedDataAvailable, openPhase: openPhase, loadGate: loadGate)
  }

  private func queuedReadIDs() -> Set<Int> {
    storedIDs(pendingReadIDsUserDefaultsKey, in: isolatedDefaults.defaults)
  }

  /// Gives the tasks that the test started some main-actor turns. The steps of
  /// a refresh before the routine wait for no request, so these turns let the
  /// refresh reach the routine while a gate still holds that routine.
  private func yieldToStartedTasks() async {
    for _ in 0..<100 { await Task.yield() }
  }

  // MARK: - Launch paths

  @Test("Before the first unlock the refresh only submits the next request")
  func lockedDeviceTouchesNothing() async throws {
    let app = try await makeApp(isProtectedDataAvailable: false)

    let outcome = try await BoundedTask { await app.refresh.run() }.value("the refresh ends")

    #expect(outcome == .protectedDataUnavailable)
    #expect(app.schedule.submitCount == 1)
    #expect(app.launch.storePhase == nil)
    #expect(await app.credentialStore.calls.isEmpty)
    #expect(app.engine.account == .checking)
    #expect(await app.client.unreadIDsCallCount == 0)
    #expect(app.engine.writer == nil)
  }

  @Test("A store that does not open ends the refresh before the Keychain read")
  func failedStoreEndsTheRefresh() async throws {
    let app = try await makeApp(openPhase: .failed(.openFailed(detail: "test")))

    let outcome = try await BoundedTask { await app.refresh.run() }.value("the refresh ends")

    #expect(outcome == .storeUnavailable)
    #expect(app.schedule.submitCount == 1)
    #expect(await app.credentialStore.calls.isEmpty)
  }

  @Test("Without an account the refresh contacts no service")
  func noAccountEndsTheRefresh() async throws {
    let app = try await makeApp(credentials: .success(nil))

    let outcome = try await BoundedTask { await app.refresh.run() }.value("the refresh ends")

    #expect(outcome == .notSignedIn)
    #expect(app.schedule.submitCount == 1)
    #expect(await app.client.unreadIDsCallCount == 0)
    #expect(app.engine.writer != nil)
  }

  @Test("A failed Keychain read ends the refresh before any Feedbin request")
  func failedKeychainReadEndsTheRefresh() async throws {
    let app = try await makeApp(credentials: .failure(.osStatus(errSecInteractionNotAllowed)))

    let outcome = try await BoundedTask { await app.refresh.run() }.value("the refresh ends")

    #expect(outcome == .notSignedIn)
    #expect(app.engine.account == .unreadable)
    #expect(app.schedule.submitCount == 1)
    #expect(await app.client.unreadIDsCallCount == 0)
    #expect(await app.client.deleteUnreadEntriesCallLog.isEmpty)
  }

  @Test("An expiration before the routine starts sends no Feedbin request")
  func expirationBeforeTheRoutineSendsNothing() async throws {
    let loadGate = AsyncGate()
    let app = try await makeApp(loadGate: loadGate)
    app.engine.queueReadIDs([1])

    let run = BoundedTask { await app.refresh.run() }
    try await waitUntil("the account read starts") { await app.credentialStore.calls == [.load] }
    run.cancel()
    loadGate.open()

    #expect(try await run.value("the refresh ends") == .expired)
    #expect(app.schedule.submitCount == 1)
    #expect(await app.client.deleteUnreadEntriesCallLog.isEmpty)
    #expect(await app.client.unreadIDsCallCount == 0)
    #expect(queuedReadIDs() == [1])
  }

  // MARK: - Read-state routine

  @Test("Failed Feedbin requests end the routine and keep the intents queued")
  func feedbinFailureKeepsTheQueue() async throws {
    let app = try await makeApp()
    try await app.seedUnreadEntries()
    app.engine.queueReadIDs([1])
    await app.client.setDeleteUnreadEntriesError(URLError(.notConnectedToInternet))
    await app.client.setUnreadIDsError(URLError(.notConnectedToInternet))

    let outcome = try await BoundedTask { await app.refresh.run() }.value("the refresh ends")

    #expect(outcome == .routineEnded)
    #expect(app.schedule.submitCount == 1)
    #expect(await app.client.deleteUnreadEntriesCallLog == [[1]])
    #expect(queuedReadIDs() == [1])
    #expect(try await app.isRead(1) == false)
    #expect(try await app.isRead(2) == false)
    await app.expectReadStateWorkOnly()
  }

  @Test("A cold launch pushes the queue, applies the unread IDs, and starts nothing else")
  func refreshRunsTheReadStateRoutineOnly() async throws {
    let app = try await makeApp()
    try await app.seedUnreadEntries()
    app.engine.queueReadIDs([1])
    await app.client.setUnreadIDsResponse([])

    let outcome = try await BoundedTask { await app.refresh.run() }.value("the refresh ends")

    #expect(outcome == .routineEnded)
    #expect(app.schedule.submitCount == 1)
    #expect(await app.client.deleteUnreadEntriesCallLog == [[1]])
    #expect(await app.client.unreadIDsCallCount == 1)
    #expect(try await app.isRead(1) == true)
    #expect(try await app.isRead(2) == true)
    await app.expectReadStateWorkOnly()
    // The hold of a launch without a scene phase stays.
    app.classification.startContinuousClassification(writer: app.writer)
    #expect(app.classification.currentClassificationTaskID == nil)
  }

  @Test("A refresh after the background step keeps the classification hold")
  func refreshKeepsTheBackgroundHold() async throws {
    let app = try await makeApp()
    try await app.seedUnreadEntries()
    #expect(app.launch.openStoreIfAvailable())
    _ = try #require(try await BoundedTask { await app.launch.bootstrap() }.value("the bootstrap ends") ?? nil)
    await app.engine.loadAccountAtLaunch()
    app.session.sceneChanged(to: .background)
    try await waitUntil("the background step submits a request") { await app.schedule.submitCount == 1 }

    let outcome = try await BoundedTask { await app.refresh.run() }.value("the refresh ends")

    #expect(outcome == .routineEnded)
    #expect(app.schedule.submitCount == 2)
    await app.expectReadStateWorkOnly()
    app.classification.startContinuousClassification(writer: app.writer)
    #expect(app.classification.currentClassificationTaskID == nil)
  }

  @Test("The background step submits a request only for a signed-in account")
  func backgroundStepSchedulesForASignedInAccount() async throws {
    let signedOut = try await makeApp(credentials: .success(nil))
    await signedOut.engine.loadAccountAtLaunch()
    signedOut.session.sceneChanged(to: .background)
    await yieldToStartedTasks()
    #expect(signedOut.schedule.submitCount == 0)

    let signedIn = try await makeApp()
    await signedIn.engine.loadAccountAtLaunch()
    signedIn.session.sceneChanged(to: .background)
    try await waitUntil("the background step submits a request") { await signedIn.schedule.submitCount == 1 }
  }

  // MARK: - Expiration

  /// The push request stays held while the refresh returns, so the refresh
  /// does not wait for the push.
  @Test("The expiration cancels the routine and returns before its push ends")
  func expirationCancelsTheRoutine() async throws {
    let app = try await makeApp()
    try await app.seedUnreadEntries()
    app.engine.queueReadIDs([1])
    await app.client.setUnreadIDsResponse([])
    let pushGate = AsyncGate()
    await app.client.holdDeleteUnreadEntries(until: pushGate)

    let run = BoundedTask { await app.refresh.run() }
    try await waitUntil("the push starts") { await app.client.deleteUnreadEntriesCallLog.count == 1 }
    run.cancel()
    let outcome = try await run.value("the refresh ends while the push waits")

    #expect(outcome == .expired)
    #expect(app.schedule.submitCount == 1)
    let routine = try #require(app.engine.refreshReadState())
    #expect(routine.isCancelled)
    pushGate.open()
    _ = try await BoundedTask { await routine.value }.value("the cancelled routine ends")
    #expect(try await app.isRead(2) == false)
    await app.expectReadStateWorkOnly()
  }

  // MARK: - Order with the scene

  @Test("A scene that becomes active during the refresh keeps the routine at the expiration")
  func activeSceneKeepsTheRoutine() async throws {
    let app = try await makeApp()
    try await app.seedUnreadEntries()
    app.engine.queueReadIDs([1])
    await app.client.setUnreadIDsResponse([])
    let pullGate = AsyncGate()
    await app.client.holdUnreadIDs(until: pullGate)

    let run = BoundedTask { await app.refresh.run() }
    try await waitUntil("the pull starts") { await app.client.unreadIDsCallCount == 1 }
    app.session.sceneChanged(to: .active)
    run.cancel()
    #expect(try await run.value("the refresh ends") == .expired)
    pullGate.open()

    try await waitUntil("the joined routine applies the pull") { (try? await app.isRead(2)) == true }
    #expect(await app.client.deleteUnreadEntriesCallLog == [[1]])
    #expect(await app.client.unreadIDsCallCount == 1)
    app.session.sceneChanged(to: .background)
  }

  @Test("A refresh during the routine of an active scene joins it")
  func refreshJoinsTheForegroundRoutine() async throws {
    let app = try await makeApp()
    try await app.seedUnreadEntries()
    #expect(app.launch.openStoreIfAvailable())
    _ = try #require(try await BoundedTask { await app.launch.bootstrap() }.value("the bootstrap ends") ?? nil)
    await app.engine.loadAccountAtLaunch()
    app.engine.queueReadIDs([1])
    await app.client.setUnreadIDsResponse([])
    let pullGate = AsyncGate()
    await app.client.holdUnreadIDs(until: pullGate)
    app.session.sceneChanged(to: .active)
    try await waitUntil("the pull starts") { await app.client.unreadIDsCallCount == 1 }

    let run = BoundedTask { await app.refresh.run() }
    await yieldToStartedTasks()
    pullGate.open()

    #expect(try await run.value("the refresh ends") == .routineEnded)
    #expect(await app.client.deleteUnreadEntriesCallLog == [[1]])
    #expect(await app.client.unreadIDsCallCount == 1)
    #expect(try await app.isRead(2) == true)
    app.session.sceneChanged(to: .background)
  }

  /// The background step cancels the routine while its push waits. The
  /// refresh then waits for that push and pulls in a new routine, so the
  /// queued read goes out once.
  @Test("A refresh after the background step pulls in a new routine")
  func refreshReplacesACancelledRoutine() async throws {
    let app = try await makeApp()
    try await app.seedUnreadEntries()
    #expect(app.launch.openStoreIfAvailable())
    _ = try #require(try await BoundedTask { await app.launch.bootstrap() }.value("the bootstrap ends") ?? nil)
    await app.engine.loadAccountAtLaunch()
    app.engine.queueReadIDs([1])
    await app.client.setUnreadIDsResponse([])
    let pushGate = AsyncGate()
    await app.client.holdDeleteUnreadEntries(until: pushGate)
    app.session.sceneChanged(to: .active)
    try await waitUntil("the push starts") { await app.client.deleteUnreadEntriesCallLog.count == 1 }
    app.session.sceneChanged(to: .background)

    let run = BoundedTask { await app.refresh.run() }
    await yieldToStartedTasks()
    pushGate.open()

    #expect(try await run.value("the refresh ends") == .routineEnded)
    #expect(await app.client.deleteUnreadEntriesCallLog == [[1]])
    #expect(await app.client.unreadIDsCallCount == 2)
    #expect(try await app.isRead(2) == true)
  }
}
