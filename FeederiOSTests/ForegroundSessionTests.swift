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
    // A call during a routine joins that routine, so this waits until the
    // first routine ends.
    try #require(try await BoundedTask { await session.refreshReadState() }.value("the first routine ends") != nil)
    #expect(await client.unreadIDsCallCount == 1)
    session.sceneChanged(to: .inactive)
    session.sceneChanged(to: .active)

    try await waitUntil("the second routine pulls the unread IDs") { await client.unreadIDsCallCount == 2 }
    #expect(periodicSync.startCount == 1)
    #expect(await client.fetchSubscriptionsCallCount == 0)
    session.sceneChanged(to: .background)
  }

  @Test("Pull to refresh applies the unread state of Feedbin")
  func pullToRefreshAppliesTheUnreadState() async throws {
    let client = FakeFeedbinClient()
    let (engine, writer) = try await makeEngine(client: client)
    try await seedUnreadEntries([1, 2], in: writer)
    await client.setUnreadIDsResponse([2])
    let session = makeSession(engine, periodicSync: RecordingPeriodicSync().control)

    try #require(try await BoundedTask { await session.refreshReadState() }.value("the routine ends") != nil)

    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 1)?.isRead == true)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 2)?.isRead == false)
  }

  /// Without the stop, the held sync completes after the gate opens and
  /// records its sync date.
  @Test("A sync that Try Again starts stops when the app goes to the background")
  func userSyncStopsInTheBackground() async throws {
    let client = FakeFeedbinClient()
    let gate = AsyncGate()
    await client.setEntryPagesResponse([FeedbinFixtures.entriesPage([])])
    await client.holdEntryPages(until: gate)
    let (engine, _) = try await makeEngine(client: client)
    let session = makeSession(engine, periodicSync: RecordingPeriodicSync().control)

    session.requestSync()
    try await waitUntil("the sync waits for its first page") { await client.fetchEntryPagesCallCount == 1 }
    session.sceneChanged(to: .background)
    gate.open()
    try await waitUntil("the sync ends") { await MainActor.run { !engine.isSyncing } }

    #expect(engine.lastSyncDate == nil)
    #expect(engine.lastError == nil)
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
    await session.refreshReadState()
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
    await session.refreshReadState()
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
}
