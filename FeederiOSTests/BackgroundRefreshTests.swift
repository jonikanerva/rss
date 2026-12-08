import BackgroundTasks
import Foundation
import Security
import SwiftData
import SwiftUI
import Testing

@testable import Feeder

/// Counts the submits and cancels of the background refresh request, so no
/// test reaches `BGTaskScheduler`. A count changes in the step that starts the
/// call.
@MainActor
private final class RecordingSchedule {
  private(set) var submitCount = 0
  private(set) var cancelCount = 0
  /// Holds each submit task until the test opens the gate.
  var gate: AsyncGate?

  var schedule: BackgroundRefreshSchedule {
    BackgroundRefreshSchedule(
      submit: {
        self.submitCount += 1
        let gate = self.gate
        return Task { await gate?.wait() }
      },
      cancel: {
        self.cancelCount += 1
        return Task {}
      })
  }
}

/// Records the thread of each call that the live schedule makes.
private actor ScheduleCalls {
  private(set) var submitsOnMainThread: [Bool] = []
  private(set) var cancelsOnMainThread: [Bool] = []

  func recordSubmit(onMainThread: Bool) { submitsOnMainThread.append(onMainThread) }
  func recordCancel(onMainThread: Bool) { cancelsOnMainThread.append(onMainThread) }
}

/// Keep this function synchronous and nonisolated: `Thread.isMainThread` is
/// unavailable in an async function, and an isolated function runs on main.
nonisolated private func isOnMainThread() -> Bool {
  Thread.isMainThread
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

/// Pins the app refresh task of the iPhone: one sync and then one drain, the
/// request for the next run, the expiration, and the order with the scene
/// (`STACK.md § 9`).
@MainActor
@Suite("Background refresh", .serialized, .timeLimit(.minutes(1)))
struct BackgroundRefreshTests {
  private static let credentials = FeedbinCredentials(username: "reader@example.com", password: "secret")
  nonisolated private static let timeout = VercelClassificationError.network(.timedOut)

  /// One app: the engines, the session, and the launch over one in-memory
  /// writer. The engine starts in `.checking`, as at a launch. Every wait of
  /// the classification loop blocks until the test ends.
  @MainActor
  private struct Harness {
    let client = FakeFeedbinClient()
    let credentialStore: RecordingFeedbinCredentialStore
    let lock: DeviceLock
    let schedule = RecordingSchedule()
    let periodicSync = PeriodicSyncStarts()
    let provider = FakeClassificationProvider()
    let classificationClock = ClassificationSleepRecorder()
    let writer: DataWriter
    let engine: SyncEngine
    let classification: ClassificationEngine
    let session: ForegroundSession
    let launch: StoreLaunch
    let refresh: BackgroundRefresh

    init(
      defaults: UserDefaults, credentials: Result<FeedbinCredentials?, KeychainError>,
      isProtectedDataAvailable: Bool, openPhase: StorePhase?, loadGate: AsyncGate?, bootstrapGate: AsyncGate?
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
      let clock = classificationClock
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
          await bootstrapGate?.wait()
          engine.attachWriter(writer)
          let reader = await DataReader.makeDetached(modelContainer: container)
          return .ready(StoreActors(writer: writer, reader: reader))
        })
      refresh = BackgroundRefresh(launch: launch, syncEngine: engine, session: session)
    }

    /// A recent article of feed 100, so the drain sends it.
    static func entry(id: Int, title: String, extractedContentURL: String? = nil) throws -> FeedbinEntry {
      let published = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-60 * Double(id)))
      return try FeedbinFixtures.entry(
        id: id, feedId: 100, title: title, content: "<p>Some article text</p>", published: published,
        extractedContentURL: extractedContentURL)
    }

    /// Unread articles 1, 2, … with these titles, newest first, pending in one
    /// category. Feedbin lists the same feed and unread IDs, so a sync keeps
    /// them.
    func seedPendingEntries(titles: [String] = ["First", "Second"]) async throws {
      try await writer.addCategory(label: "tech", displayName: "Tech", description: "Technology", sortOrder: 0)
      try await writer.addCategory(
        label: uncategorizedLabel, displayName: "Uncategorized", description: "Fallback", sortOrder: 1)
      let subscription = try FeedbinFixtures.subscription(id: 1, feedId: 100)
      try await writer.syncFeeds([subscription])
      let entries = try titles.enumerated().map { try Self.entry(id: $0 + 1, title: $1) }
      _ = try await writer.persistEntries(entries, unreadIDs: Set(entries.map(\.id)))
      await client.setSubscriptionsResponse([subscription])
      await client.setUnreadIDsResponse(entries.map(\.id))
    }

    func category(of id: Int) async throws -> String? {
      guard let entry = try await writer.fetchEntrySnapshot(feedbinEntryID: id), entry.isClassified else { return nil }
      return entry.primaryCategory
    }

    func expectPending(_ ids: ClosedRange<Int>) async throws {
      for id in ids { #expect(try await category(of: id) == nil) }
    }

    /// No Feedbin request and no classification.
    func expectNoWork() async {
      #expect(await client.fetchSubscriptionsCallCount == 0)
      #expect(await client.unreadIDsCallCount == 0)
      #expect(await client.deleteUnreadEntriesCallLog.isEmpty)
      #expect(periodicSync.startCount == 0)
      #expect(classification.currentClassificationTaskID == nil)
      #expect(await provider.callCount == 0)
    }
  }

  private let isolatedDefaults: IsolatedDefaults

  init() throws {
    isolatedDefaults = try IsolatedDefaults("BackgroundRefresh")
  }

  /// The default install has a complete setup.
  private func makeApp(
    credentials: Result<FeedbinCredentials?, KeychainError> = .success(Self.credentials),
    isProtectedDataAvailable: Bool = true, openPhase: StorePhase? = nil, loadGate: AsyncGate? = nil,
    bootstrapGate: AsyncGate? = nil, setupMarker: SetupMarker? = .complete
  ) async throws -> Harness {
    isolatedDefaults.defaults.set(setupMarker?.rawValue, forKey: setupMarkerUserDefaultsKey)
    return try await Harness(
      defaults: isolatedDefaults.defaults, credentials: credentials,
      isProtectedDataAvailable: isProtectedDataAvailable, openPhase: openPhase, loadGate: loadGate,
      bootstrapGate: bootstrapGate)
  }

  private func queuedReadIDs() -> Set<Int> {
    storedIDs(pendingReadIDsUserDefaultsKey, in: isolatedDefaults.defaults)
  }

  // MARK: - Launch paths

  @Test("Before the first unlock the refresh only submits the next request")
  func lockedDeviceTouchesNothing() async throws {
    let app = try await makeApp(isProtectedDataAvailable: false)

    let outcome = try await BoundedTask { await app.refresh.run() }.value("the refresh ends")

    #expect(outcome == .protectedDataUnavailable)
    #expect(app.schedule.submitCount == 1)
    #expect(app.schedule.cancelCount == 0)
    #expect(app.launch.storePhase == nil)
    #expect(await app.credentialStore.calls.isEmpty)
    #expect(app.engine.account == .checking)
    #expect(app.engine.writer == nil)
    await app.expectNoWork()
  }

  @Test("A store that does not open ends the refresh before the Keychain read")
  func failedStoreEndsTheRefresh() async throws {
    let app = try await makeApp(openPhase: .failed(.openFailed(detail: "test")))

    let outcome = try await BoundedTask { await app.refresh.run() }.value("the refresh ends")

    #expect(outcome == .storeUnavailable)
    #expect(app.schedule.submitCount == 1)
    #expect(await app.credentialStore.calls.isEmpty)
  }

  /// The run submits first and then cancels the request, so no request stays
  /// pending, as after the background step of a scene with no account.
  @Test(
    "A run with no signed-in account contacts no service and leaves no pending request",
    arguments: [
      (Result<FeedbinCredentials?, KeychainError>.success(nil), SetupMarker?.some(.complete)),
      (.failure(.osStatus(errSecInteractionNotAllowed)), .complete),
      (.success(FeedbinCredentials(username: "reader@example.com", password: "secret")), nil),
    ])
  func notSignedInLeavesNoRequest(
    credentials: Result<FeedbinCredentials?, KeychainError>, setupMarker: SetupMarker?
  ) async throws {
    let app = try await makeApp(credentials: credentials, setupMarker: setupMarker)
    try await app.seedPendingEntries()

    let outcome = try await BoundedTask { await app.refresh.run() }.value("the refresh ends")

    #expect(outcome == .notSignedIn)
    #expect(!app.engine.account.isSignedIn)
    #expect(app.schedule.submitCount == 1)
    #expect(app.schedule.cancelCount == 1)
    await app.expectNoWork()
    try await app.expectPending(1...2)
  }

  /// The submit starts before the Keychain read, so an expiration during the
  /// read does not lose the next request.
  @Test("An expiration during the Keychain read keeps the request and sends no Feedbin request")
  func expirationDuringTheKeychainReadKeepsTheRequest() async throws {
    let loadGate = AsyncGate()
    let app = try await makeApp(loadGate: loadGate)
    app.engine.queueReadIDs([1])

    let run = BoundedTask { await app.refresh.run() }
    try await waitUntil("the account read starts") { await app.credentialStore.calls == [.load] }
    #expect(app.schedule.submitCount == 1)
    run.cancel()
    loadGate.open()

    #expect(try await run.value("the refresh ends") == .expired)
    #expect(app.schedule.cancelCount == 0)
    #expect(queuedReadIDs() == [1])
    await app.expectNoWork()
  }

  /// The bootstrap stays held while the refresh returns, so the refresh does
  /// not wait for it.
  @Test("An expiration during the bootstrap ends the refresh at once")
  func expirationDuringTheBootstrapEndsTheRefresh() async throws {
    let bootstrapGate = AsyncGate()
    defer { bootstrapGate.open() }
    let app = try await makeApp(bootstrapGate: bootstrapGate)

    let run = BoundedTask { await app.refresh.run() }
    try await waitUntil("the store opens") { await app.launch.storePhase != nil }
    #expect(app.schedule.submitCount == 1)
    run.cancel()

    #expect(try await run.value("the refresh ends while the bootstrap waits") == .expired)
    #expect(await app.credentialStore.calls.isEmpty)
  }

  /// The refresh waits for the held submit until the expiration, and then
  /// returns while the submit is still held.
  @Test("An expiration during the submit ends the refresh at once")
  func expirationDuringTheSubmitEndsTheRefresh() async throws {
    let submitGate = AsyncGate()
    defer { submitGate.open() }
    let app = try await makeApp(isProtectedDataAvailable: false)
    app.schedule.gate = submitGate

    let run = BoundedTask { await app.refresh.run() }
    try await waitUntil("the submit starts") { await app.schedule.submitCount == 1 }
    #expect(!run.isFinished)
    run.cancel()

    #expect(try await run.value("the refresh ends while the submit waits") == .protectedDataUnavailable)
  }

  /// Feeder sets no cadence of its own: the request has no earliest start.
  @Test("The live schedule submits and cancels off the main thread, with no earliest start")
  func liveScheduleRunsOffTheMainThread() async throws {
    let calls = ScheduleCalls()
    let schedule = BackgroundRefreshSchedule.live(
      submitRequest: { await calls.recordSubmit(onMainThread: isOnMainThread()) },
      cancelRequest: { await calls.recordCancel(onMainThread: isOnMainThread()) })

    let submit = schedule.submit()
    _ = try await BoundedTask { await submit.value }.value("the submit ends")
    let cancel = schedule.cancel()
    _ = try await BoundedTask { await cancel.value }.value("the cancel ends")

    #expect(await calls.submitsOnMainThread == [false])
    #expect(await calls.cancelsOnMainThread == [false])
    let request = BackgroundRefreshSchedule.makeRequest()
    #expect(request.identifier == BackgroundRefresh.taskIdentifier)
    #expect(request.earliestBeginDate == nil)
  }

  // MARK: - Sync and drain

  /// The held extract keeps a started extracted-content fetch alive, so a run
  /// that started one fails the check of the scheduled sync work.
  @Test("A run syncs, then classifies the pending articles, and starts no pass and no loop")
  func runSyncsAndClassifies() async throws {
    let app = try await makeApp()
    try await app.seedPendingEntries()
    let extract = "https://example.com/extract/3"
    let extractGate = AsyncGate()
    defer { extractGate.open() }
    await app.client.holdExtractedContent(for: extract, until: extractGate)
    let newEntry = try Harness.entry(id: 3, title: "Third", extractedContentURL: extract)
    await app.client.setEntryPagesResponse([FeedbinFixtures.entriesPage([newEntry])])
    await app.client.setUnreadIDsResponse([2, 3])
    app.engine.queueReadIDs([1])

    let outcome = try await BoundedTask { await app.refresh.run() }.value("the refresh ends")

    #expect(outcome == .workEnded)
    #expect(app.schedule.submitCount == 1)
    #expect(app.schedule.cancelCount == 0)
    #expect(await app.client.deleteUnreadEntriesCallLog == [[1]])
    #expect(app.engine.entryCoverageCursor != nil)
    for id in 1...3 { #expect(try await app.category(of: id) == "tech") }
    #expect(await app.client.extractedContentCallLog.isEmpty)
    #expect(!app.engine.hasScheduledSyncWork)
    #expect(app.periodicSync.startCount == 0)
    #expect(app.classification.currentClassificationTaskID == nil)
    // The hold of a launch without a scene phase stays.
    app.classification.startContinuousClassification(writer: app.writer)
    #expect(!app.classification.isContinuousLoopActive)
  }

  @Test("An unavailable provider leaves the articles pending with no banner and no strike")
  func unavailableProviderLeavesArticlesPending() async throws {
    let app = try await makeApp()
    try await app.seedPendingEntries()
    await app.provider.configureAvailability(false)

    let outcome = try await BoundedTask { await app.refresh.run() }.value("the refresh ends")

    #expect(outcome == .workEnded)
    #expect(app.engine.lastSyncDate != nil)
    #expect(app.classification.lastAbort == nil)
    #expect(app.classification.currentEntryFailures == TransientEntryFailures())
    try await app.expectPending(1...2)
  }

  /// The drain classifies the stored articles after the failed sync.
  @Test("A failed sync keeps the read queue, the cursor, and the error state, and the drain still runs")
  func failedSyncKeepsTheQueue() async throws {
    let app = try await makeApp()
    try await app.seedPendingEntries()
    app.engine.queueReadIDs([1])
    await app.client.setSubscriptionsError(URLError(.notConnectedToInternet))

    let outcome = try await BoundedTask { await app.refresh.run() }.value("the refresh ends")

    #expect(outcome == .workEnded)
    #expect(app.engine.lastError == nil)
    #expect(app.engine.lastSyncDate == nil)
    #expect(app.engine.entryCoverageCursor == nil)
    #expect(queuedReadIDs() == [1])
    for id in 1...2 { #expect(try await app.category(of: id) == "tech") }
  }

  // MARK: - Expiration

  /// The second run joins the work of the first run, so the expiration of the
  /// first run keeps the work.
  @Test("An expiration while another run waits keeps the work")
  func expirationKeepsTheWorkOfAnotherRun() async throws {
    let app = try await makeApp()
    try await app.seedPendingEntries()
    await app.client.setEntryPagesResponse([FeedbinFixtures.entriesPage([try Harness.entry(id: 3, title: "Third")])])
    let pagesGate = AsyncGate()
    defer { pagesGate.open() }
    await app.client.holdEntryPages(until: pagesGate)
    app.session.sceneChanged(to: .background)

    let first = BoundedTask { await app.refresh.run() }
    try await waitUntil("the page fetch starts") { await app.client.fetchEntryPagesCallCount == 1 }
    let second = BoundedTask { await app.refresh.run() }
    try await waitUntil("the second run waits for the work") { await app.session.waitingBackgroundRuns == 2 }
    first.cancel()
    #expect(try await first.value("the first run ends") == .expired)
    pagesGate.open()

    #expect(try await second.value("the second run ends") == .workEnded)
    #expect(app.engine.entryCoverageCursor != nil)
    #expect(await app.client.fetchSubscriptionsCallCount == 1)
    for id in 1...3 { #expect(try await app.category(of: id) == "tech") }
  }

  /// A nil phase is a launch in the background before its first scene phase.
  nonisolated private static let backgroundPhases: [ScenePhase?] = [nil, .background]

  @Test(
    "An expiration in the background or with no scene phase cancels the sync, and the coverage cursor stays",
    arguments: backgroundPhases)
  func expirationCancelsTheSync(phase: ScenePhase?) async throws {
    let app = try await makeApp()
    try await app.seedPendingEntries()
    await app.client.setEntryPagesResponse([FeedbinFixtures.entriesPage([try Harness.entry(id: 3, title: "Third")])])
    let pagesGate = AsyncGate()
    defer { pagesGate.open() }
    await app.client.holdEntryPages(until: pagesGate)
    if let phase { app.session.sceneChanged(to: phase) }

    let run = BoundedTask { await app.refresh.run() }
    try await waitUntil("the page fetch starts") { await app.client.fetchEntryPagesCallCount == 1 }
    run.cancel()

    #expect(try await run.value("the refresh ends") == .expired)
    try await waitUntil("the sync stops") { await !app.engine.isSyncing }
    #expect(app.engine.entryCoverageCursor == nil)
    #expect(app.engine.lastSyncDate == nil)
    #expect(await app.provider.callCount == 0)
    try await app.expectPending(1...2)
  }

  /// "Slow" fails with a skippable failure, and "Held" waits in the provider.
  @Test(
    "An expiration in the background or with no scene phase cancels the drain, and the articles stay pending with no strike",
    arguments: backgroundPhases)
  func expirationCancelsTheDrain(phase: ScenePhase?) async throws {
    let app = try await makeApp()
    try await app.seedPendingEntries(titles: ["Slow", "Held"])
    await app.provider.configureFailure(Self.timeout, forTitle: "Slow")
    await app.provider.configureHold(true)
    if let phase { app.session.sceneChanged(to: phase) }

    let run = BoundedTask { await app.refresh.run() }
    try await waitUntil("the drain sends both articles") { await app.provider.callCount == 2 }
    run.cancel()

    #expect(try await run.value("the refresh ends") == .expired)
    _ = try await BoundedTask { await app.classification.waitForClassificationTask() }.value("the drain ends")
    await app.provider.configureHold(false)
    #expect(app.classification.currentClassificationTaskID == nil)
    #expect(app.classification.currentEntryFailures == TransientEntryFailures())
    try await app.expectPending(1...2)
  }

  /// An inactive scene, for example during an incoming call, keeps its work.
  @Test("An expiration in an inactive scene keeps the work")
  func inactiveSceneKeepsTheWork() async throws {
    let app = try await makeApp()
    try await app.seedPendingEntries()
    await app.provider.configureHold(true)
    app.session.sceneChanged(to: .inactive)

    let run = BoundedTask { await app.refresh.run() }
    try await waitUntil("the drain starts") { await app.provider.callCount == 1 }
    run.cancel()
    #expect(try await run.value("the refresh ends") == .expired)
    await app.provider.configureHold(false)

    _ = try await BoundedTask { await app.classification.waitForClassificationTask() }.value("the drain ends")
    for id in 1...2 { #expect(try await app.category(of: id) == "tech") }
    #expect(await app.provider.callCount == 2)
  }

  // MARK: - Order with the scene

  /// A launch in the background gets its first scene phase while the run
  /// works.
  @Test("The background step during a run keeps the work of the run")
  func backgroundStepKeepsTheWork() async throws {
    let app = try await makeApp()
    try await app.seedPendingEntries()
    await app.provider.configureHold(true)

    let run = BoundedTask { await app.refresh.run() }
    try await waitUntil("the drain starts") { await app.provider.callCount == 1 }
    let drainID = app.classification.currentClassificationTaskID
    app.session.sceneChanged(to: .background)
    #expect(app.classification.currentClassificationTaskID == drainID)
    await app.provider.configureHold(false)

    #expect(try await run.value("the refresh ends") == .workEnded)
    for id in 1...2 { #expect(try await app.category(of: id) == "tech") }
    #expect(app.schedule.submitCount == 2)
  }

  /// The active scene adopts the drain, and the loop starts when the drain
  /// ends. An expiration in the active scene keeps the work.
  @Test("A scene that becomes active during the drain starts no second drain")
  func activeSceneAdoptsTheDrain() async throws {
    let app = try await makeApp()
    try await app.seedPendingEntries()
    await app.provider.configureHold(true)

    let run = BoundedTask { await app.refresh.run() }
    try await waitUntil("the drain starts") { await app.provider.callCount == 1 }
    let drainID = app.classification.currentClassificationTaskID
    app.session.sceneChanged(to: .active)
    #expect(app.classification.currentClassificationTaskID == drainID)
    run.cancel()
    #expect(try await run.value("the refresh ends") == .expired)
    await app.provider.configureHold(false)

    try await waitUntil("the loop waits after the drain") { await app.classificationClock.delays.count == 1 }
    #expect(app.classification.isContinuousLoopActive)
    #expect(await app.provider.callCount == 2)
    for id in 1...2 { #expect(try await app.category(of: id) == "tech") }
    #expect(await app.client.fetchSubscriptionsCallCount == 1)
    app.session.sceneChanged(to: .background)
  }

  /// The loop of the active scene sends an article while the sync of the run
  /// waits. The sync then ends while the loop batch runs, and the run starts
  /// no drain, so the loop task stays.
  @Test("A scene that becomes active during the sync starts the loop, and the run starts no drain")
  func activeSceneDuringTheSyncOwnsTheDrain() async throws {
    let app = try await makeApp()
    try await app.seedPendingEntries()
    await app.provider.configureHold(true)
    let pagesGate = AsyncGate()
    defer { pagesGate.open() }
    await app.client.holdEntryPages(until: pagesGate)

    let run = BoundedTask { await app.refresh.run() }
    try await waitUntil("the page fetch starts") { await app.client.fetchEntryPagesCallCount == 1 }
    app.session.sceneChanged(to: .active)
    // The single-flight of `SyncEngine.sync()` ends a second sync at once.
    await app.engine.sync()
    try await waitUntil("the loop sends an article") { await app.provider.callCount == 1 }
    let loopID = app.classification.currentClassificationTaskID
    pagesGate.open()

    #expect(try await run.value("the refresh ends") == .workEnded)
    #expect(app.classification.currentClassificationTaskID == loopID)
    await app.provider.configureHold(false)
    try await waitUntil("the loop waits after its batch") { await app.classificationClock.delays.count == 1 }
    #expect(await app.provider.callCount == 2)
    #expect(await app.client.fetchSubscriptionsCallCount == 1)
    for id in 1...2 { #expect(try await app.category(of: id) == "tech") }
    app.session.sceneChanged(to: .background)
  }

  /// The schedule counts a submit in the step that starts it, so each count
  /// is final when the background step returns.
  @Test("The background step submits a request only for a signed-in account")
  func backgroundStepSchedulesForASignedInAccount() async throws {
    let signedOut = try await makeApp(credentials: .success(nil))
    await signedOut.engine.loadAccountAtLaunch()
    signedOut.session.sceneChanged(to: .background)
    #expect(signedOut.schedule.submitCount == 0)

    let signedIn = try await makeApp()
    await signedIn.engine.loadAccountAtLaunch()
    signedIn.session.sceneChanged(to: .background)
    #expect(signedIn.schedule.submitCount == 1)
  }
}
