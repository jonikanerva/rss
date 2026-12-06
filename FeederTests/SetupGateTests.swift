import Foundation
import Security
import SwiftData
import Testing

@testable import Feeder

// MARK: - Setup marker and the awaiting-start phase

@MainActor
private final class PhaseLog {
  var phases: [FeedbinAccountPhase] = []
}

/// Pins the setup gate of `SyncEngine`: the marker, its launch inference, the
/// `.awaitingStart` phase, and `completeSetup()`. No test here may call a
/// `SecItem…` function or read `UserDefaults.standard`.
@MainActor
@Suite("Setup gate", .serialized, .timeLimit(.minutes(1)))
struct SetupGateTests {
  nonisolated private static let stored = FeedbinCredentials(username: "reader@example.com", password: "stored-secret")
  nonisolated private static let next = FeedbinCredentials(username: "next@example.com", password: "next-secret")

  private let isolatedDefaults: IsolatedDefaults
  private var defaults: UserDefaults { isolatedDefaults.defaults }
  private var marker: String? { defaults.string(forKey: setupMarkerUserDefaultsKey) }

  init() throws {
    isolatedDefaults = try IsolatedDefaults("SetupGate")
  }

  private func makeEngine(
    store: any FeedbinCredentialStore, account: FeedbinAccountPhase = .checking,
    setupCompletion: SetupCompletion = .waitsForStart, factory: RecordingClientFactory = RecordingClientFactory()
  ) -> SyncEngine {
    SyncEngine(
      defaults: defaults, credentialStore: store, account: account, setupCompletion: setupCompletion,
      makeClient: factory.make)
  }

  private func save(_ credentials: FeedbinCredentials, with engine: SyncEngine) async throws -> Bool {
    try await engine.saveAccount(username: credentials.username, password: credentials.password)
  }

  /// Only the client that the engine holds in `client` receives the push.
  private func pushReadState(through engine: SyncEngine) async {
    engine.queueReadIDs([42])
    await engine.pushPendingReads()
  }

  /// A stored account with no marker and no sync evidence, read at launch.
  private func makeAwaitingEngine(client: FakeFeedbinClient) async throws -> SyncEngine {
    let engine = makeEngine(
      store: MemoryFeedbinCredentialStore(credentials: Self.stored), factory: RecordingClientFactory { _ in client })
    engine.attachWriter(try await DataWriterTestSupport.makeWriter())
    await engine.loadAccountAtLaunch()
    try #require(engine.account == .awaitingStart(username: Self.stored.username))
    return engine
  }

  private func expectNoFeedbinRequest(_ client: FakeFeedbinClient) async {
    #expect(await client.fetchSubscriptionsCallCount == 0)
    #expect(await client.unreadIDsCallCount == 0)
    #expect(await client.fetchEntryPagesCallCount == 0)
    #expect(await client.deleteUnreadEntriesCallLog.isEmpty)
    #expect(await client.createUnreadEntriesCallLog.isEmpty)
  }

  /// The main actor runs its jobs in order, so the backfill task that the call
  /// started has run to its first suspension after these yields.
  private func letStartedTasksRun() async {
    for _ in 0..<20 { await Task.yield() }
  }

  // MARK: Launch inference

  @Test(arguments: [lastSyncDateUserDefaultsKey, entryCoverageCursorUserDefaultsKey])
  func launchWithSyncEvidenceAndNoMarkerCompletesTheSetup(evidenceKey: String) async {
    defaults.set(Date(timeIntervalSince1970: 1_700_000_000), forKey: evidenceKey)
    let client = FakeFeedbinClient()
    let engine = makeEngine(
      store: MemoryFeedbinCredentialStore(credentials: Self.stored), factory: RecordingClientFactory { _ in client })

    await engine.loadAccountAtLaunch()

    #expect(engine.account == .signedIn(username: Self.stored.username))
    #expect(marker == SetupMarker.complete.rawValue)
    #expect(engine.isSetupComplete)
    await pushReadState(through: engine)
    #expect(await client.deleteUnreadEntriesCallLog == [[42]])
  }

  @Test
  func launchWithoutSyncEvidenceAndNoMarkerAwaitsTheStart() async {
    let client = FakeFeedbinClient()
    let engine = makeEngine(
      store: MemoryFeedbinCredentialStore(credentials: Self.stored), factory: RecordingClientFactory { _ in client })

    await engine.loadAccountAtLaunch()

    #expect(engine.account == .awaitingStart(username: Self.stored.username))
    #expect(!engine.account.isSignedIn)
    #expect(marker == SetupMarker.pending.rawValue)
    #expect(!engine.isSetupComplete)
    await pushReadState(through: engine)
    #expect(await client.deleteUnreadEntriesCallLog.isEmpty)
  }

  @Test(arguments: [SetupMarker.pending, .complete])
  func storedMarkerWinsOverTheSyncEvidence(stored: SetupMarker) async {
    defaults.set(stored.rawValue, forKey: setupMarkerUserDefaultsKey)
    defaults.set(Date(), forKey: lastSyncDateUserDefaultsKey)
    let engine = makeEngine(store: MemoryFeedbinCredentialStore(credentials: Self.stored))

    await engine.loadAccountAtLaunch()

    let expected: FeedbinAccountPhase =
      stored == .complete ? .signedIn(username: Self.stored.username) : .awaitingStart(username: Self.stored.username)
    #expect(engine.account == expected)
    #expect(marker == stored.rawValue)
  }

  @Test
  func launchWithoutAnAccountWritesNoMarker() async {
    defaults.set(Date(), forKey: lastSyncDateUserDefaultsKey)
    let engine = makeEngine(store: MemoryFeedbinCredentialStore())

    await engine.loadAccountAtLaunch()

    #expect(engine.account == .noAccount)
    #expect(marker == nil)
  }

  @Test(arguments: [true, false])
  func failedKeychainReadWritesNoMarker(hasSyncEvidence: Bool) async {
    if hasSyncEvidence { defaults.set(Date(), forKey: lastSyncDateUserDefaultsKey) }
    let store = MemoryFeedbinCredentialStore(credentials: Self.stored)
    await store.configureLoadFailure(.osStatus(errSecInteractionNotAllowed))
    let engine = makeEngine(store: store)

    await engine.loadAccountAtLaunch()

    #expect(engine.account == .unreadable)
    #expect(marker == nil)
  }

  // MARK: The awaiting-start phase sends no Feedbin request

  @Test
  func syncSendsNoRequestWhileAwaitingStart() async throws {
    let client = FakeFeedbinClient()
    let engine = try await makeAwaitingEngine(client: client)

    await engine.sync()

    await expectNoFeedbinRequest(client)
    #expect(engine.lastSyncDate == nil)
  }

  @Test
  func readStateRoutineDoesNotStartWhileAwaitingStart() async throws {
    let client = FakeFeedbinClient()
    let engine = try await makeAwaitingEngine(client: client)

    #expect(engine.refreshReadState() == nil)

    await expectNoFeedbinRequest(client)
  }

  /// The unread-IDs gate holds a backfill that sent its first request, so a
  /// started backfill keeps `isSyncing` true.
  @Test
  func backfillSendsNoRequestWhileAwaitingStart() async throws {
    let client = FakeFeedbinClient()
    let gate = AsyncGate()
    await client.holdUnreadIDs(until: gate)
    let engine = try await makeAwaitingEngine(client: client)
    defer { gate.open() }

    engine.refetchHistory()
    await letStartedTasksRun()

    #expect(!engine.isSyncing)
    await expectNoFeedbinRequest(client)
  }

  @Test
  func longerKeepDaysSendsNoRequestWhileAwaitingStart() async throws {
    let client = FakeFeedbinClient()
    let gate = AsyncGate()
    await client.holdUnreadIDs(until: gate)
    let engine = try await makeAwaitingEngine(client: client)
    defer { gate.open() }

    engine.changeArticleKeepDays(to: 30)
    await letStartedTasksRun()

    #expect(storedArticleKeepDays(in: defaults) == 30)
    #expect(!engine.isSyncing)
    await expectNoFeedbinRequest(client)
  }

  // Runs only on the iOS Simulator. A periodic sync that starts can clear the
  // shared URL cache of the host, and the Mac test host shares the owner's app
  // container (`STACK.md § 3` → hygiene). A mutant of a client guard starts it.
  #if os(iOS)
    @Test
    func periodicSyncDoesNotStartWhileAwaitingStart() async throws {
      let client = FakeFeedbinClient()
      let engine = try await makeAwaitingEngine(client: client)

      engine.startPeriodicSync(interval: 3600)

      #expect(!engine.isPeriodicSyncActive)
      #expect(!engine.hasScheduledSyncWork)
      await expectNoFeedbinRequest(client)
    }
  #endif

  // MARK: Complete the setup

  @Test
  func completeSetupMovesThePendingClientAndStartsNoRequest() async throws {
    let client = FakeFeedbinClient()
    let engine = try await makeAwaitingEngine(client: client)
    let phasesAtCompletion = PhaseLog()
    engine.attachSetupCompletion { phasesAtCompletion.phases.append(engine.account) }
    #expect(phasesAtCompletion.phases.isEmpty)

    engine.completeSetup()

    #expect(engine.account == .signedIn(username: Self.stored.username))
    #expect(marker == SetupMarker.complete.rawValue)
    #expect(phasesAtCompletion.phases == [.awaitingStart(username: Self.stored.username)])
    #expect(!engine.isPeriodicSyncActive)
    await expectNoFeedbinRequest(client)

    engine.completeSetup()
    #expect(phasesAtCompletion.phases.count == 1)
    await engine.sync()
    #expect(await client.fetchSubscriptionsCallCount == 1)
  }

  @Test(arguments: [FeedbinAccountPhase.checking, .noAccount, .unreadable, .unused])
  func completeSetupOutsideAwaitingStartDoesNothing(phase: FeedbinAccountPhase) {
    let engine = makeEngine(store: MemoryFeedbinCredentialStore(), account: phase)

    engine.completeSetup()

    #expect(engine.account == phase)
    #expect(marker == nil)
  }

  @Test
  func setupCompletionRunsAtOnceForACompletedSetupOrAnUnusedAccount() {
    defaults.set(SetupMarker.complete.rawValue, forKey: setupMarkerUserDefaultsKey)
    let completions = StartMarker()
    makeEngine(store: MemoryFeedbinCredentialStore()).attachSetupCompletion { completions.mark() }
    #expect(completions.marks == 1)

    defaults.removeObject(forKey: setupMarkerUserDefaultsKey)
    makeEngine(store: MemoryFeedbinCredentialStore(), account: .unused).attachSetupCompletion { completions.mark() }
    #expect(completions.marks == 2)

    makeEngine(store: MemoryFeedbinCredentialStore()).attachSetupCompletion { completions.mark() }
    #expect(completions.marks == 2)
  }

  // MARK: Save

  @Test
  func saveFromNoAccountWritesPendingBeforeTheKeychainAdd() async throws {
    let store = RecordingFeedbinCredentialStore()
    let gate = AsyncGate()
    await store.holdAdd(until: gate)
    let client = FakeFeedbinClient()
    let engine = makeEngine(store: store, factory: RecordingClientFactory { _ in client })
    await engine.loadAccountAtLaunch()
    try #require(engine.account == .noAccount)

    let saving = Task { try await save(Self.next, with: engine) }
    try await waitUntil("the save reaches the Keychain add") { await store.calls.contains(.add(Self.next)) }
    #expect(marker == SetupMarker.pending.rawValue)
    gate.open()

    #expect(try await saving.value)
    #expect(engine.account == .awaitingStart(username: Self.next.username))
    #expect(marker == SetupMarker.pending.rawValue)
    await pushReadState(through: engine)
    #expect(await client.deleteUnreadEntriesCallLog.isEmpty)
  }

  @Test
  func rejectedSaveWritesNoMarker() async throws {
    let client = FakeFeedbinClient()
    await client.setVerifyResult(.success(false))
    let engine = makeEngine(
      store: MemoryFeedbinCredentialStore(), account: .noAccount, factory: RecordingClientFactory { _ in client })

    #expect(try await save(Self.next, with: engine) == false)

    #expect(engine.account == .noAccount)
    #expect(marker == nil)
  }

  @Test
  func saveFromNoAccountOfACompletedInstallSignsIn() async throws {
    defaults.set(SetupMarker.complete.rawValue, forKey: setupMarkerUserDefaultsKey)
    let store = RecordingFeedbinCredentialStore()
    let gate = AsyncGate()
    await store.holdAdd(until: gate)
    let engine = makeEngine(store: store, account: .noAccount)

    let saving = Task { try await save(Self.next, with: engine) }
    try await waitUntil("the save reaches the Keychain add") { await store.calls.contains(.add(Self.next)) }
    #expect(marker == SetupMarker.complete.rawValue)
    gate.open()

    #expect(try await saving.value)
    #expect(engine.account == .signedIn(username: Self.next.username))
    #expect(marker == SetupMarker.complete.rawValue)
  }

  @Test(arguments: [SetupMarker.pending, .complete])
  func failedAddKeepsTheMarker(stored: SetupMarker) async throws {
    defaults.set(stored.rawValue, forKey: setupMarkerUserDefaultsKey)
    let store = RecordingFeedbinCredentialStore()
    await store.configureAddFailure(.osStatus(errSecInteractionNotAllowed))
    let engine = makeEngine(store: store, account: .noAccount)

    await #expect(throws: KeychainError.osStatus(errSecInteractionNotAllowed)) {
      try await save(Self.next, with: engine)
    }

    #expect(engine.account == .noAccount)
    #expect(marker == stored.rawValue)
    engine.completeSetup()
    #expect(engine.account == .noAccount)
  }

  @Test
  func failedAddFromAwaitingStartDropsThePendingClient() async throws {
    let store = RecordingFeedbinCredentialStore(loadResult: .success(Self.stored))
    let client = FakeFeedbinClient()
    let engine = makeEngine(store: store, factory: RecordingClientFactory { _ in client })
    await engine.loadAccountAtLaunch()
    try #require(engine.account == .awaitingStart(username: Self.stored.username))
    await store.configureAddFailure(.osStatus(errSecInteractionNotAllowed))

    await #expect(throws: KeychainError.osStatus(errSecInteractionNotAllowed)) {
      try await save(Self.stored, with: engine)
    }

    #expect(engine.account == .noAccount)
    #expect(marker == SetupMarker.pending.rawValue)
    #expect(!engine.hasPendingClient)
    engine.completeSetup()
    #expect(engine.account == .noAccount)
    await pushReadState(through: engine)
    #expect(await client.deleteUnreadEntriesCallLog.isEmpty)
  }

  /// A save can still replace the pending client or fail, so a start during
  /// the save must not sign in with the earlier client.
  @Test
  func completeSetupDoesNothingWhileAnAccountSaveRuns() async throws {
    let store = RecordingFeedbinCredentialStore(loadResult: .success(Self.stored))
    let storedClient = FakeFeedbinClient()
    let savedClient = FakeFeedbinClient()
    let changed = FeedbinCredentials(username: Self.stored.username, password: "changed-secret")
    let engine = makeEngine(
      store: store, factory: RecordingClientFactory { $0 == changed ? savedClient : storedClient })
    await engine.loadAccountAtLaunch()
    try #require(engine.account == .awaitingStart(username: Self.stored.username))
    let gate = AsyncGate()
    await store.holdAdd(until: gate)

    let saving = Task { try await save(changed, with: engine) }
    try await waitUntil("the save reaches the Keychain add") { await store.calls.contains(.add(changed)) }
    #expect(engine.isSavingAccount)
    engine.completeSetup()
    #expect(engine.account == .awaitingStart(username: Self.stored.username))
    #expect(marker == SetupMarker.pending.rawValue)
    gate.open()
    #expect(try await saving.value)
    #expect(!engine.isSavingAccount)
    #expect(engine.account == .awaitingStart(username: Self.stored.username))

    engine.completeSetup()
    #expect(engine.account == .signedIn(username: Self.stored.username))
    #expect(marker == SetupMarker.complete.rawValue)
    await pushReadState(through: engine)
    #expect(await savedClient.deleteUnreadEntriesCallLog == [[42]])
    #expect(await storedClient.deleteUnreadEntriesCallLog.isEmpty)
  }

  @Test(arguments: [true, false])
  func saveFromUnreadableWithNoMarkerInfersTheMarker(hasSyncEvidence: Bool) async throws {
    if hasSyncEvidence { defaults.set(Date(), forKey: lastSyncDateUserDefaultsKey) }
    let engine = makeEngine(store: MemoryFeedbinCredentialStore(), account: .unreadable)

    #expect(try await save(Self.next, with: engine))

    let expected: FeedbinAccountPhase =
      hasSyncEvidence ? .signedIn(username: Self.next.username) : .awaitingStart(username: Self.next.username)
    #expect(engine.account == expected)
    #expect(marker == (hasSyncEvidence ? SetupMarker.complete : .pending).rawValue)
  }

  @Test
  func accountSwitchKeepsACompletedSetup() async throws {
    defaults.set(SetupMarker.complete.rawValue, forKey: setupMarkerUserDefaultsKey)
    let engine = makeEngine(
      store: MemoryFeedbinCredentialStore(credentials: Self.stored), account: .signedIn(username: Self.stored.username))

    #expect(try await save(Self.next, with: engine))

    #expect(engine.account == .signedIn(username: Self.next.username))
    #expect(marker == SetupMarker.complete.rawValue)
  }

  // MARK: Complete at once

  @Test
  func atOnceLaunchCompletesThePendingSetup() async {
    let client = FakeFeedbinClient()
    let engine = makeEngine(
      store: MemoryFeedbinCredentialStore(credentials: Self.stored), setupCompletion: .atOnce,
      factory: RecordingClientFactory { _ in client })
    let completions = StartMarker()
    engine.attachSetupCompletion { completions.mark() }
    #expect(completions.marks == 0)

    await engine.loadAccountAtLaunch()

    #expect(engine.account == .signedIn(username: Self.stored.username))
    #expect(marker == SetupMarker.complete.rawValue)
    #expect(completions.marks == 1)
    await pushReadState(through: engine)
    #expect(await client.deleteUnreadEntriesCallLog == [[42]])
  }

  @Test
  func atOnceSaveFromNoAccountSignsIn() async throws {
    let engine = makeEngine(store: MemoryFeedbinCredentialStore(), account: .noAccount, setupCompletion: .atOnce)

    #expect(try await save(Self.next, with: engine))

    #expect(engine.account == .signedIn(username: Self.next.username))
    #expect(marker == SetupMarker.complete.rawValue)
  }
}

// MARK: - Setup hold of the classification engine

/// Every classification entry point starts no task while the setup hold is
/// set. The writer holds one category and one pending article, so a task that
/// starts sends the article to the provider.
@MainActor
@Suite("Classification setup hold", .serialized, .timeLimit(.minutes(1)))
struct ClassificationSetupHoldTests {
  private let isolatedDefaults: IsolatedDefaults

  init() throws {
    isolatedDefaults = try IsolatedDefaults("ClassificationSetupHold")
  }

  private func makeWriterWithPendingArticle() async throws -> DataWriter {
    let writer = try await DataWriterTestSupport.makeWriter()
    try await writer.addCategory(label: "tech", displayName: "Tech", description: "Technology", sortOrder: 0)
    try await writer.addCategory(
      label: uncategorizedLabel, displayName: "Uncategorized", description: "Fallback", sortOrder: 1)
    try await writer.syncFeeds([try FeedbinFixtures.subscription(id: 1, feedId: 100)])
    let created = formatDateForFeedbin(Date().addingTimeInterval(-3600))
    let entry = try FeedbinFixtures.entry(id: 1, feedId: 100, published: created, createdAt: created)
    _ = try await writer.persistEntries([entry], unreadIDs: [1])
    return writer
  }

  private func makeHeldEngine(_ provider: FakeClassificationProvider) -> ClassificationEngine {
    ClassificationEngine(
      providerFactoryOverride: { provider }, sleep: { _ in try await Task.sleep(for: .seconds(3600)) },
      holds: [.setupIncomplete])
  }

  @Test
  func everyEntryPointStartsNoTaskWhileTheSetupHoldIsSet() async throws {
    let writer = try await makeWriterWithPendingArticle()
    let provider = FakeClassificationProvider()
    let engine = makeHeldEngine(provider)

    engine.startContinuousClassification(writer: writer)
    engine.configurationChanged(writer: writer)
    engine.resumeAfterAccountSwitch(writer: writer)
    engine.resumeInForeground(writer: writer)
    engine.applicationDidBecomeActive()
    await engine.classifyUnclassified(writer: writer)
    await engine.reclassifyAll(writer: writer)

    #expect(engine.currentClassificationTaskID == nil)
    #expect(!engine.isContinuousLoopActive)
    #expect(engine.currentHolds == [.setupIncomplete])
    #expect(await provider.callCount == 0)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 1)?.isClassified == false)
  }

  @Test
  func releasedSetupHoldLetsTheNextEntryPointStart() async throws {
    let writer = try await makeWriterWithPendingArticle()
    let provider = FakeClassificationProvider()
    let engine = makeHeldEngine(provider)

    engine.setupCompleted()
    await engine.classifyUnclassified(writer: writer)

    #expect(engine.currentHolds.isEmpty)
    #expect(await provider.callCount == 1)
  }

  @Test
  func otherHoldsKeepTheSetupHold() async throws {
    let writer = try await makeWriterWithPendingArticle()
    let provider = FakeClassificationProvider()
    let engine = makeHeldEngine(provider)

    await engine.pauseForAccountSwitch()
    engine.resumeAfterAccountSwitch(writer: writer)
    engine.suspendInBackground()
    engine.resumeInForeground(writer: writer)

    #expect(engine.currentHolds == [.setupIncomplete])
    #expect(engine.currentClassificationTaskID == nil)
  }

  /// `AppLaunch.bootstrap` wires the release; the account read runs after it.
  @Test
  func bootstrapReleasesTheHoldWhenTheSetupCompletes() async throws {
    let container = try DataWriterTestSupport.makeInMemoryContainer()
    let syncEngine = SyncEngine(
      defaults: isolatedDefaults.defaults,
      credentialStore: MemoryFeedbinCredentialStore(
        credentials: FeedbinCredentials(username: "reader@example.com", password: "secret")),
      makeClient: { _ in FakeFeedbinClient() })
    let classification = makeHeldEngine(FakeClassificationProvider())

    let phase = await AppLaunch.bootstrap(
      container: container, syncEngine: syncEngine, classificationEngine: classification)
    guard case .ready = phase else {
      Issue.record("Expected a ready bootstrap, got \(phase)")
      return
    }
    #expect(classification.currentHolds == [.setupIncomplete])

    await syncEngine.loadAccountAtLaunch()
    #expect(syncEngine.account == .awaitingStart(username: "reader@example.com"))
    #expect(classification.currentHolds == [.setupIncomplete])

    syncEngine.completeSetup()
    #expect(classification.currentHolds.isEmpty)
  }

  @Test
  func bootstrapOfACompletedInstallReleasesTheHoldAtOnce() async throws {
    isolatedDefaults.defaults.set(SetupMarker.complete.rawValue, forKey: setupMarkerUserDefaultsKey)
    let container = try DataWriterTestSupport.makeInMemoryContainer()
    let syncEngine = SyncEngine(defaults: isolatedDefaults.defaults, credentialStore: MemoryFeedbinCredentialStore())
    let classification = makeHeldEngine(FakeClassificationProvider())

    _ = await AppLaunch.bootstrap(container: container, syncEngine: syncEngine, classificationEngine: classification)

    #expect(classification.currentHolds.isEmpty)
  }

  @Test
  func headlessHostCountsAsSetUp() async throws {
    let container = try DataWriterTestSupport.makeInMemoryContainer()
    let environment = ["FEEDER_HEADLESS": "1"]
    let syncEngine = SyncEngine(
      defaults: isolatedDefaults.defaults, credentialStore: MemoryFeedbinCredentialStore(), account: .unused,
      makeClient: { _ in InertFeedbinClient() })
    let classification = ClassificationEngine.make(environment: environment)

    _ = await AppLaunch.bootstrap(container: container, syncEngine: syncEngine, classificationEngine: classification)

    #expect(syncEngine.isSetupComplete)
    #expect(classification.currentHolds.isEmpty)
  }
}
