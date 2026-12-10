import Foundation
import SwiftUI
import Testing

@testable import Feeder

/// Records the periodic-sync starts and stops of a session, so no test starts
/// the real periodic sync and its read of the shared URL cache.
@MainActor
private final class RecordingPeriodicSync {
  private(set) var isActive = false
  private(set) var startCount = 0

  var control: PeriodicSyncControl {
    PeriodicSyncControl(
      isActive: { self.isActive },
      start: { _ in
        self.isActive = true
        self.startCount += 1
      },
      stop: { self.isActive = false })
  }
}

/// Pins the Feedbin work and the classification of the iPhone scene
/// (`STACK.md § 9`).
@MainActor
@Suite("Foreground session", .serialized, .timeLimit(.minutes(1)))
struct ForegroundSessionTests {
  nonisolated private static let timeout = VercelClassificationError.network(.timedOut)
  private let isolatedDefaults: IsolatedDefaults
  private let timer = ManualSleep()
  /// Blocks every wait of the classification loop until the test cancels it.
  private let classificationClock = ClassificationSleepRecorder()

  init() throws {
    isolatedDefaults = try IsolatedDefaults("ForegroundSession")
  }

  private func makeEngine(client: FakeFeedbinClient) async throws -> (SyncEngine, DataWriter) {
    let writer = try await DataWriterTestSupport.makeWriter()
    let timer = timer
    let engine = SyncEngine(
      defaults: isolatedDefaults.defaults, credentialStore: MemoryFeedbinCredentialStore(),
      account: .signedIn(username: "reader@example.com"), sleep: { try await timer.sleep($0) })
    engine.attachWriter(writer)
    engine.attachClient(client)
    return (engine, writer)
  }

  /// A classification engine whose provider classifies nothing: the writer of
  /// these tests holds no category.
  private func makeClassification(_ provider: FakeClassificationProvider = FakeClassificationProvider())
    -> ClassificationEngine
  {
    let clock = classificationClock
    return ClassificationEngine(providerFactoryOverride: { provider }, sleep: { try await clock.sleep($0) })
  }

  private func makeSession(
    _ engine: SyncEngine, classification: ClassificationEngine? = nil, periodicSync: PeriodicSyncControl
  ) -> ForegroundSession {
    ForegroundSession(
      syncEngine: engine, classificationEngine: classification ?? makeClassification(), periodicSync: periodicSync)
  }

  private func seedUnreadEntries(_ ids: [Int], in writer: DataWriter) async throws {
    try await writer.syncFeeds([try FeedbinFixtures.subscription(id: 1, feedId: 100)])
    let entries = try ids.map { try FeedbinFixtures.entry(id: $0, feedId: 100) }
    _ = try await writer.persistEntries(entries, unreadIDs: Set(ids))
  }

  @Test("An active scene starts the periodic sync, an inactive scene keeps it, and the background stops it")
  func periodicSyncFollowsTheScene() async throws {
    let (engine, _) = try await makeEngine(client: FakeFeedbinClient())
    let periodicSync = RecordingPeriodicSync()
    let session = makeSession(engine, periodicSync: periodicSync.control)

    session.sceneChanged(to: .active)
    #expect(periodicSync.isActive)
    #expect(session.sessionStartCount == 1)

    session.sceneChanged(to: .inactive)
    #expect(periodicSync.isActive)

    session.sceneChanged(to: .background)
    #expect(!periodicSync.isActive)

    session.sceneChanged(to: .active)
    #expect(periodicSync.isActive)
    #expect(periodicSync.startCount == 2)
    #expect(session.sessionStartCount == 2)
    session.sceneChanged(to: .background)
  }

  @Test("The taxonomy sync runs from each activation to the background, also with no signed-in account")
  func taxonomySyncFollowsTheScene() async throws {
    let engine = SyncEngine(
      defaults: isolatedDefaults.defaults, credentialStore: MemoryFeedbinCredentialStore(), account: .noAccount)
    let writer = try await DataWriterTestSupport.makeWriter()
    _ = try await writer.bootstrap()
    let taxonomySync = TaxonomySync(cloud: try FakeTaxonomyCloudStore())
    await taxonomySync.attach(writer: writer, restartClassification: { _ in })
    let session = ForegroundSession(
      syncEngine: engine, classificationEngine: makeClassification(),
      periodicSync: RecordingPeriodicSync().control, taxonomySync: taxonomySync)
    #expect(!taxonomySync.isRunning)

    session.sceneChanged(to: .active)
    #expect(taxonomySync.isRunning)

    session.sceneChanged(to: .inactive)
    #expect(taxonomySync.isRunning)

    session.sceneChanged(to: .background)
    #expect(!taxonomySync.isRunning)

    session.sceneChanged(to: .active)
    #expect(taxonomySync.isRunning)
    session.sceneChanged(to: .background)
  }

  @Test("A sign-in starts the periodic sync only in an active scene")
  func signInStartsTheSyncWhileActive() async throws {
    let (engine, _) = try await makeEngine(client: FakeFeedbinClient())
    let periodicSync = RecordingPeriodicSync()
    let session = makeSession(engine, periodicSync: periodicSync.control)

    session.sceneChanged(to: .background)
    session.signInChanged()
    #expect(!periodicSync.isActive)

    session.sceneChanged(to: .active)
    #expect(periodicSync.isActive)
    session.sceneChanged(to: .background)
  }

  @Test("Each activation runs the read-state routine, also while the periodic sync runs")
  func activationRunsTheReadStateRoutine() async throws {
    let client = FakeFeedbinClient()
    let (engine, _) = try await makeEngine(client: client)
    let periodicSync = RecordingPeriodicSync()
    let session = makeSession(engine, periodicSync: periodicSync.control)

    session.sceneChanged(to: .active)
    try #require(try await BoundedTask { await session.waitForReadStateRoutine() }.value("the first routine ends") != nil)
    #expect(await client.unreadIDsCallCount == 1)
    session.sceneChanged(to: .inactive)
    session.sceneChanged(to: .active)

    try await waitUntil("the second routine pulls the unread IDs") { await client.unreadIDsCallCount == 2 }
    #expect(periodicSync.startCount == 1)
    #expect(await client.fetchSubscriptionsCallCount == 0)
    session.sceneChanged(to: .background)
  }

  // MARK: - Pull to refresh

  /// Entry 3 is read on the iPhone and waits in the read queue. Feedbin
  /// lists entry 2 as its only unread entry.
  @Test("Pull to refresh runs one sync, which pushes the read queue and applies the unread state of Feedbin")
  func pullToRefreshSyncs() async throws {
    let client = FakeFeedbinClient()
    let (engine, writer) = try await makeEngine(client: client)
    try await seedUnreadEntries([1, 2, 3], in: writer)
    await client.setSubscriptionsResponse([try FeedbinFixtures.subscription(id: 1, feedId: 100)])
    await client.setEntryPagesResponse([FeedbinFixtures.entriesPage([])])
    await client.setUnreadIDsResponse([2])
    engine.queueReadIDs([3])
    let session = makeSession(engine, periodicSync: RecordingPeriodicSync().control)

    try #require(try await BoundedTask { await session.requestSync().value }.value("the pull ends") != nil)

    #expect(engine.lastSyncDate != nil)
    #expect(await client.fetchSubscriptionsCallCount == 1)
    #expect(await client.deleteUnreadEntriesCallLog == [[3]])
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 1)?.isRead == true)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 2)?.isRead == false)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 3)?.isRead == true)
  }

  /// The periodic sync runs `SyncEngine.sync()`. The pull gets the task of
  /// that sync in the step of its decision, before the held page returns.
  @Test("Pull to refresh during the periodic sync joins it and starts no second sync")
  func pullJoinsTheRunningSync() async throws {
    let client = FakeFeedbinClient()
    let gate = AsyncGate()
    defer { gate.open() }
    await client.setEntryPagesResponse([FeedbinFixtures.entriesPage([])])
    await client.holdEntryPages(until: gate)
    let (engine, _) = try await makeEngine(client: client)
    let session = makeSession(engine, periodicSync: RecordingPeriodicSync().control)
    let periodic = BoundedTask { await engine.sync() }
    try await waitUntil("the sync waits for its first page") { await client.fetchEntryPagesCallCount == 1 }

    let pulled = session.requestSync()
    #expect(pulled == engine.runningSync)
    gate.open()
    try #require(try await BoundedTask { await pulled.value }.value("the pull ends") != nil)

    #expect(engine.lastSyncDate != nil)
    #expect(await client.fetchSubscriptionsCallCount == 1)
    #expect(try await periodic.value("the periodic sync ends") != nil)
  }

  /// The main actor runs the tick before the task of the pull, so the tick
  /// claims the engine after the decision of the pull.
  @Test("A pull whose task starts after a periodic tick claims the engine waits for the sync of the tick")
  func pullWaitsForASyncThatClaimsTheEngineFirst() async throws {
    let client = FakeFeedbinClient()
    let gate = AsyncGate()
    defer { gate.open() }
    await client.setEntryPagesResponse([FeedbinFixtures.entriesPage([])])
    await client.holdEntryPages(until: gate)
    let (engine, _) = try await makeEngine(client: client)
    let session = makeSession(engine, periodicSync: RecordingPeriodicSync().control)

    let tick = BoundedTask { await engine.sync() }
    let pulled = session.requestSync()
    #expect(engine.runningSync == nil)
    let pull = BoundedTask { await pulled.value }
    try await waitUntil("the sync of the tick waits for its first page") {
      await client.fetchEntryPagesCallCount == 1
    }

    #expect(!pull.isFinished)
    gate.open()
    try #require(try await pull.value("the pull ends") != nil)
    #expect(engine.lastSyncDate != nil)
    #expect(await client.fetchSubscriptionsCallCount == 1)
    #expect(try await tick.value("the tick ends") != nil)
  }

  /// The sync of Try Again has not reached the engine when the pull comes,
  /// so only the session knows that it runs.
  @Test("Pull to refresh right after Try Again joins its sync")
  func pullJoinsTheSyncOfTryAgain() async throws {
    let client = FakeFeedbinClient()
    await client.setEntryPagesResponse([FeedbinFixtures.entriesPage([])])
    let (engine, _) = try await makeEngine(client: client)
    let session = makeSession(engine, periodicSync: RecordingPeriodicSync().control)

    let tryAgain = session.requestSync()
    let pulled = session.requestSync()
    #expect(pulled == tryAgain)
    try #require(try await BoundedTask { await pulled.value }.value("the pull ends") != nil)

    #expect(engine.lastSyncDate != nil)
    #expect(await client.fetchSubscriptionsCallCount == 1)
  }

  /// Without the stop, the held sync completes after the gate opens and
  /// records its sync date.
  @Test("A sync that pull to refresh starts stops when the app goes to the background, and the pull ends")
  func pulledSyncStopsInTheBackground() async throws {
    let client = FakeFeedbinClient()
    let gate = AsyncGate()
    defer { gate.open() }
    await client.setEntryPagesResponse([FeedbinFixtures.entriesPage([])])
    await client.holdEntryPages(until: gate)
    let (engine, _) = try await makeEngine(client: client)
    let session = makeSession(engine, periodicSync: RecordingPeriodicSync().control)

    let pulled = BoundedTask { await session.requestSync().value }
    try await waitUntil("the sync waits for its first page") { await client.fetchEntryPagesCallCount == 1 }
    session.sceneChanged(to: .background)
    gate.open()
    try #require(try await pulled.value("the pull ends") != nil)

    #expect(!engine.isSyncing)
    #expect(engine.lastSyncDate == nil)
    #expect(engine.lastError == nil)
  }

  @Test("A pulled sync that fails offline shows Offline in the status line")
  func failedPulledSyncShowsInTheStatusLine() async throws {
    let client = FakeFeedbinClient()
    await client.setSubscriptionsError(URLError(.notConnectedToInternet))
    let (engine, _) = try await makeEngine(client: client)
    let classification = makeClassification()
    let session = makeSession(engine, classification: classification, periodicSync: RecordingPeriodicSync().control)

    try #require(try await BoundedTask { await session.requestSync().value }.value("the pull ends") != nil)

    let line = StatusLine.of(engine, classification)
    guard case .syncFailed(let error) = line else {
      Issue.record("The status line shows \(line), not the failure")
      return
    }
    #expect(error.isNetworkError)
    #expect(line.text(now: .now, calendar: .current, timeZone: .gmt, locale: Locale(identifier: "en_US")) == "Offline")
  }

  // MARK: - Classification

  /// Two pending articles, newest first: "Stuck" fails at once with a
  /// skippable failure, and "Held" waits in the provider.
  private func seedClassificationFixture(in writer: DataWriter) async throws {
    try await writer.addCategory(label: "tech", displayName: "Tech", description: "Technology", sortOrder: 0)
    try await writer.addCategory(label: uncategorizedLabel, displayName: "Uncategorized", description: "Fallback", sortOrder: 1)
    try await writer.syncFeeds([try FeedbinFixtures.subscription(id: 1, feedId: 100)])
    let formatter = ISO8601DateFormatter()
    let newest = Date()
    let entries = try [(1, "Stuck"), (2, "Held")].map { id, title in
      try FeedbinFixtures.entry(
        id: id, feedId: 100, title: title, content: "<p>Some article text</p>",
        published: formatter.string(from: newest.addingTimeInterval(-60 * Double(id))))
    }
    _ = try await writer.persistEntries(entries, unreadIDs: [1, 2])
  }

  /// Without the background stop, the held drain completes after the hold
  /// ends: "Held" gets its category and the skip of "Stuck" is recorded.
  @Test("The drain runs only while the scene is active, and the background stop records no skip")
  func classificationStopsInTheBackground() async throws {
    let (engine, writer) = try await makeEngine(client: FakeFeedbinClient())
    try await seedClassificationFixture(in: writer)
    let provider = FakeClassificationProvider()
    await provider.configureFailure(Self.timeout, forTitle: "Stuck")
    await provider.configureHold(true)
    let classification = makeClassification(provider)
    let session = makeSession(engine, classification: classification, periodicSync: RecordingPeriodicSync().control)

    session.sceneChanged(to: .active)
    try await waitUntil("the drain sends both articles") { await provider.callCount >= 2 }
    try #require(await provider.callCount >= 2)
    session.sceneChanged(to: .inactive)
    #expect(classification.isContinuousLoopActive)

    session.sceneChanged(to: .background)
    try #require(classification.currentClassificationTaskID == nil)
    try #require(
      try await BoundedTask { await classification.waitForClassificationTask() }.value("the drain ends") != nil)
    await provider.configureHold(false)

    #expect(!classification.isContinuousLoopActive)
    #expect(classification.currentEntryFailures == TransientEntryFailures())
    for id in 1...2 { #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: id)?.isClassified == false) }
    session.signInChanged()
    #expect(classification.currentClassificationTaskID == nil)
    #expect(await provider.callCount == 2)

    session.sceneChanged(to: .active)
    try await waitUntil("the resumed drain classifies the held article") {
      (try? await writer.fetchEntrySnapshot(feedbinEntryID: 2))?.primaryCategory == "tech"
    }
    try await waitUntil("the resumed drain records the skip") {
      await classification.currentEntryFailures.strikes(for: 1) == 1
    }
    session.sceneChanged(to: .background)
  }

  @Test("A scene without a signed-in account starts no drain")
  func classificationNeedsASignedInAccount() async throws {
    let writer = try await DataWriterTestSupport.makeWriter()
    let engine = SyncEngine(
      defaults: isolatedDefaults.defaults, credentialStore: MemoryFeedbinCredentialStore(), account: .unused,
      makeClient: { _ in InertFeedbinClient() })
    engine.attachWriter(writer)
    let classification = makeClassification()
    let session = makeSession(engine, classification: classification, periodicSync: RecordingPeriodicSync().control)

    session.sceneChanged(to: .active)
    session.signInChanged()

    #expect(classification.currentClassificationTaskID == nil)
  }

  // MARK: - Setup gate

  private func makeSetupSession(
    engine: SyncEngine, classification: ClassificationEngine, periodicSync: RecordingPeriodicSync, submits: StartMarker
  ) -> ForegroundSession {
    ForegroundSession(
      syncEngine: engine, classificationEngine: classification, periodicSync: periodicSync.control,
      backgroundRefreshSchedule: BackgroundRefreshSchedule(submit: { submits.mark() }, cancel: {}))
  }

  /// The classification engine starts with the setup hold, as at a production
  /// launch, and the bootstrap wiring releases it.
  private func makeHeldClassification(for engine: SyncEngine) -> ClassificationEngine {
    let clock = classificationClock
    let classification = ClassificationEngine(
      providerFactoryOverride: { FakeClassificationProvider() }, sleep: { try await clock.sleep($0) },
      holds: [.setupIncomplete])
    engine.attachSetupCompletion { classification.setupCompleted() }
    return classification
  }

  /// The engine reaches `.awaitingStart` through the launch read of a stored
  /// account with no setup marker and no sync evidence.
  @Test("A scene in awaitingStart starts nothing, keeps the step in the background, and Start Reading begins the work once")
  func awaitingStartStartsNothingUntilTheSetupCompletes() async throws {
    let client = FakeFeedbinClient()
    let writer = try await DataWriterTestSupport.makeWriter()
    let timer = timer
    let engine = SyncEngine(
      defaults: isolatedDefaults.defaults,
      credentialStore: MemoryFeedbinCredentialStore(
        credentials: FeedbinCredentials(username: "reader@example.com", password: "secret")),
      makeClient: { _ in client }, sleep: { try await timer.sleep($0) })
    engine.attachWriter(writer)
    let classification = makeHeldClassification(for: engine)
    let submits = StartMarker()
    let periodicSync = RecordingPeriodicSync()
    let session = makeSetupSession(
      engine: engine, classification: classification, periodicSync: periodicSync, submits: submits)
    await engine.loadAccountAtLaunch()
    try #require(engine.account == .awaitingStart(username: "reader@example.com"))
    let flow = SetupFlow(syncEngine: engine)
    #expect(flow.step == .classification)

    session.sceneChanged(to: .active)
    session.signInChanged()
    await session.requestSync().value
    flow.continueToNextStep()
    #expect(periodicSync.startCount == 0)
    #expect(session.sessionStartCount == 0)
    #expect(classification.currentClassificationTaskID == nil)
    session.sceneChanged(to: .background)
    await session.waitForScheduleChanges()
    #expect(submits.marks == 0)
    session.sceneChanged(to: .active)
    #expect(flow.step == .categories)
    #expect(engine.account == .awaitingStart(username: "reader@example.com"))
    #expect(periodicSync.startCount == 0)
    #expect(await client.unreadIDsCallCount == 0)
    #expect(await client.fetchSubscriptionsCallCount == 0)

    while flow.step != .ready { flow.continueToNextStep() }
    flow.start()
    session.signInChanged()
    session.signInChanged()

    #expect(engine.account == .signedIn(username: "reader@example.com"))
    #expect(periodicSync.startCount == 1)
    #expect(session.sessionStartCount == 1)
    #expect(classification.currentClassificationTaskID != nil)
    session.sceneChanged(to: .background)
    await session.waitForScheduleChanges()
    #expect(submits.marks == 1)
  }

  @Test("A scene with no account starts nothing and submits no background refresh")
  func noAccountStartsNothing() async throws {
    let client = FakeFeedbinClient()
    let writer = try await DataWriterTestSupport.makeWriter()
    let engine = SyncEngine(
      defaults: isolatedDefaults.defaults, credentialStore: MemoryFeedbinCredentialStore(),
      makeClient: { _ in client })
    engine.attachWriter(writer)
    let classification = makeHeldClassification(for: engine)
    let submits = StartMarker()
    let periodicSync = RecordingPeriodicSync()
    let session = makeSetupSession(
      engine: engine, classification: classification, periodicSync: periodicSync, submits: submits)
    await engine.loadAccountAtLaunch()
    try #require(engine.account == .noAccount)

    session.sceneChanged(to: .active)
    session.signInChanged()
    await session.requestSync().value
    session.sceneChanged(to: .background)
    session.sceneChanged(to: .active)
    session.sceneChanged(to: .background)

    #expect(periodicSync.startCount == 0)
    #expect(session.sessionStartCount == 0)
    #expect(classification.currentClassificationTaskID == nil)
    await session.waitForScheduleChanges()
    #expect(submits.marks == 0)
    #expect(await client.unreadIDsCallCount == 0)
  }

  // MARK: - Category assignment sync

  /// A session whose background run ends with the send of the category
  /// assignments, over one pending article that the drain classifies.
  private func makeAssignmentSession(client: FakeFeedbinClient) async throws -> (
    ForegroundSession, CategoryAssignmentSync, FakeCategoryAssignmentCloudEngine, DataWriter, SyncEngine
  ) {
    let (engine, writer) = try await makeEngine(client: client)
    try await CategoryAssignmentFixtures.seed(writer, entries: [1])
    await client.setSubscriptionsResponse([try FeedbinFixtures.subscription(id: 1, feedId: 100)])
    await client.setUnreadIDsResponse([1])
    let factory = FakeCloudEngineFactory()
    let assignments = factory.makeSync()
    await assignments.attach(writer: writer)
    await assignments.waitForOwnedFetches()
    let session = ForegroundSession(
      syncEngine: engine, classificationEngine: makeClassification(), periodicSync: RecordingPeriodicSync().control,
      categoryAssignmentSync: assignments)
    return (session, assignments, try #require(factory.latest), writer, engine)
  }

  @Test("A background run sends the category assignments after the drain")
  func backgroundRunSendsAfterTheDrain() async throws {
    let (session, assignments, cloud, writer, _) = try await makeAssignmentSession(client: FakeFeedbinClient())

    let outcome = try await BoundedTask { await session.runBackgroundWork(sessionStartsBeforeRun: 0) }
      .value("the background work ends")

    #expect(outcome == .workEnded)
    #expect(try await assignedCategory(1, in: writer) == "tech")
    #expect(cloud.sendCount == 1)
    #expect(cloud.sentRecords.map(\.label) == ["tech"])
    await assignments.stop()
  }

  @Test("An expired background run sends nothing")
  func expiredRunSendsNothing() async throws {
    let client = FakeFeedbinClient()
    let pagesGate = AsyncGate()
    defer { pagesGate.open() }
    await client.holdEntryPages(until: pagesGate)
    let (session, assignments, cloud, _, engine) = try await makeAssignmentSession(client: client)
    session.sceneChanged(to: .background)

    let sendsBefore = cloud.sendCount
    let run = BoundedTask { await session.runBackgroundWork(sessionStartsBeforeRun: session.sessionStartCount) }
    try await waitUntil("the page fetch starts") { await client.fetchEntryPagesCallCount == 1 }
    run.cancel()
    #expect(try await run.value("the run ends") == .expired)
    pagesGate.open()
    try await BoundedTask { await session.waitForBackgroundWork() }.value("the background work ends")

    #expect(!engine.isSyncing)
    #expect(cloud.sendCount == sendsBefore)
    await assignments.stop()
  }
}
