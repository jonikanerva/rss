import Foundation
import Security
import Testing

@testable import Feeder

// MARK: - Window route

/// Pins which Mac window owns each account phase, and which variant the
/// settings panes use. No test here may call a `SecItem…` function, read
/// `UserDefaults.standard`, or start a periodic sync: the Mac test host shares
/// the owner's app container.
@Suite("Setup window route")
struct SetupWindowRouteTests {
  @Test(arguments: [
    (FeedbinAccountPhase.noAccount, SetupWindowRoute.setup),
    (.awaitingStart(username: "reader@example.com"), .setup),
    (.checking, .reading),
    (.signedIn(username: "reader@example.com"), .reading),
    (.unreadable, .reading),
    (.unused, .reading),
  ])
  func eachPhaseHasOneWindow(phase: FeedbinAccountPhase, route: SetupWindowRoute) {
    #expect(SetupWindowRoute(phase: phase) == route)
  }

  /// A Retry from the unreadable state reads again under a live main window.
  @Test
  func retryOfAnUnreadableAccountStaysInTheMainWindow() {
    let phases: [FeedbinAccountPhase] = [.unreadable, .checking, .signedIn(username: "reader@example.com")]
    #expect(phases.allSatisfy { SetupWindowRoute(phase: $0) == .reading })
  }

  @Test(arguments: [
    (FeedbinAccountPhase.noAccount, SettingsPaneVariant.setup),
    (.awaitingStart(username: "reader@example.com"), .setup),
    (.checking, .settings),
    (.signedIn(username: "reader@example.com"), .settings),
    (.unreadable, .settings),
    (.unused, .settings),
  ])
  func settingsPanesHideWorkControlsDuringTheSetup(phase: FeedbinAccountPhase, variant: SettingsPaneVariant) {
    #expect(SettingsPaneVariant(phase: phase, isSetupComplete: false) == variant)
  }

  /// A completed setup with no account shows the settings variant. A stored
  /// account that waits for the start cannot have a complete marker.
  @Test(arguments: [
    (FeedbinAccountPhase.noAccount, SettingsPaneVariant.settings),
    (.checking, .settings),
    (.signedIn(username: "reader@example.com"), .settings),
    (.unreadable, .settings),
    (.unused, .settings),
  ])
  func completedSetupShowsTheSettingsVariant(phase: FeedbinAccountPhase, variant: SettingsPaneVariant) {
    #expect(SettingsPaneVariant(phase: phase, isSetupComplete: true) == variant)
  }

  @Test
  func stepsKeepTheirOrder() {
    #expect(SetupStep.allCases == [.account, .classification, .categories, .sync, .ready])
    #expect(SetupStep.account.previous == nil)
    #expect(SetupStep.ready.next == nil)
  }
}

// MARK: - Flow

/// Pins the timeline of `SetupFlow` on the real `SyncEngine` with a stub
/// Feedbin client and an isolated defaults suite.
@MainActor
@Suite("Setup flow", .serialized, .timeLimit(.minutes(1)))
struct SetupFlowTests {
  nonisolated private static let stored = FeedbinCredentials(username: "reader@example.com", password: "stored-secret")

  private let isolatedDefaults: IsolatedDefaults
  private var defaults: UserDefaults { isolatedDefaults.defaults }

  init() throws {
    isolatedDefaults = try IsolatedDefaults("SetupFlow")
  }

  private func makeEngine(
    store: any FeedbinCredentialStore = MemoryFeedbinCredentialStore(), client: FakeFeedbinClient = FakeFeedbinClient()
  ) -> SyncEngine {
    SyncEngine(
      defaults: defaults, credentialStore: store,
      makeClient: RecordingClientFactory { _ in client }.make)
  }

  private func signIn(_ flow: SetupFlow) async {
    await flow.signIn(username: Self.stored.username, password: Self.stored.password)
  }

  private func expectNoFeedbinRequest(_ client: FakeFeedbinClient) async {
    #expect(await client.fetchSubscriptionsCallCount == 0)
    #expect(await client.unreadIDsCallCount == 0)
    #expect(await client.fetchEntryPagesCallCount == 0)
    #expect(await client.deleteUnreadEntriesCallLog.isEmpty)
    #expect(await client.createUnreadEntriesCallLog.isEmpty)
  }

  /// The writer holds one category and one pending article, so a task that
  /// starts sends the article to the provider.
  private func addPendingArticle(with writer: DataWriter) async throws {
    try await writer.addCategory(label: "tech", displayName: "Tech", description: "Technology", sortOrder: 0)
    try await writer.syncFeeds([try FeedbinFixtures.subscription(id: 1, feedId: 100)])
    let created = formatDateForFeedbin(Date().addingTimeInterval(-3600))
    let entry = try FeedbinFixtures.entry(id: 1, feedId: 100, published: created, createdAt: created)
    _ = try await writer.persistEntries([entry], unreadIDs: [1])
  }

  // MARK: First step

  @Test
  func installWithoutAnAccountStartsAtTheAccountStep() async {
    let engine = makeEngine()
    await engine.loadAccountAtLaunch()

    let flow = SetupFlow(syncEngine: engine)

    #expect(engine.account == .noAccount)
    #expect(flow.phase == .step(.account))
    #expect(flow.path.isEmpty)
    #expect(flow.needsSignIn)
    #expect(!flow.canGoBack)
    #expect(!flow.canContinue)
  }

  @Test
  func storedAccountWithAPendingSetupResumesAtTheClassificationStep() async {
    let engine = makeEngine(store: MemoryFeedbinCredentialStore(credentials: Self.stored))
    await engine.loadAccountAtLaunch()

    let flow = SetupFlow(syncEngine: engine)

    #expect(engine.account == .awaitingStart(username: Self.stored.username))
    #expect(flow.phase == .step(.classification))
    #expect(flow.path == [.classification])
    #expect(!flow.needsSignIn)
    #expect(flow.canGoBack)
  }

  // MARK: Sign-in to start

  /// The production wiring of `AppLaunch.bootstrap` connects the setup hold of
  /// the classification engine. Each call below is one that a pane or the
  /// Settings window can make during the setup.
  @Test
  func noWorkStartsBetweenTheSignInAndTheStart() async throws {
    let client = FakeFeedbinClient()
    let engine = makeEngine(client: client)
    let container = try DataWriterTestSupport.makeInMemoryContainer()
    let provider = FakeClassificationProvider()
    let classification = ClassificationEngine(
      providerFactoryOverride: { provider }, sleep: { _ in try await Task.sleep(for: .seconds(3600)) },
      holds: [.setupIncomplete])
    guard
      case .ready(let store) = await AppLaunch.bootstrap(
        container: container, syncEngine: engine, classificationEngine: classification)
    else {
      Issue.record("Expected a ready bootstrap")
      return
    }
    try await addPendingArticle(with: store.writer)
    await engine.loadAccountAtLaunch()
    let flow = SetupFlow(syncEngine: engine)

    await signIn(flow)
    #expect(engine.account == .awaitingStart(username: Self.stored.username))
    #expect(flow.phase == .step(.classification))
    while flow.step != .ready { flow.continueToNextStep() }
    classification.configurationChanged(writer: store.writer)
    classification.stopContinuousClassification()
    classification.startContinuousClassification(writer: store.writer)
    engine.changeArticleKeepDays(to: 30)
    await engine.waitForBackfill()
    await engine.sync()
    await classification.classifyUnclassified(writer: store.writer)
    #expect(engine.refreshReadState() == nil)

    #expect(await client.verifyCallCount == 1)
    await expectNoFeedbinRequest(client)
    #expect(!engine.isSyncing)
    #expect(classification.currentClassificationTaskID == nil)
    #expect(classification.currentHolds == [.setupIncomplete])
    #expect(await provider.callCount == 0)

    flow.start()

    #expect(engine.account == .signedIn(username: Self.stored.username))
    #expect(classification.currentHolds.isEmpty)
    #expect(!engine.isPeriodicSyncActive)
    await expectNoFeedbinRequest(client)
  }

  @Test
  func startCompletesTheSetupOnce() async throws {
    let engine = makeEngine(store: MemoryFeedbinCredentialStore(credentials: Self.stored))
    await engine.loadAccountAtLaunch()
    let completions = StartMarker()
    engine.attachSetupCompletion { completions.mark() }
    let flow = SetupFlow(syncEngine: engine, phase: .step(.ready))
    #expect(flow.canStart)

    flow.start()
    flow.start()

    #expect(completions.marks == 1)
    #expect(engine.account == .signedIn(username: Self.stored.username))
    #expect(defaults.string(forKey: setupMarkerUserDefaultsKey) == SetupMarker.complete.rawValue)
    #expect(!flow.canStart)
  }

  @Test(arguments: [SetupStep.account, .classification, .categories, .sync])
  func startBeforeTheReadyStepDoesNothing(step: SetupStep) async {
    let engine = makeEngine(store: MemoryFeedbinCredentialStore(credentials: Self.stored))
    await engine.loadAccountAtLaunch()
    let flow = SetupFlow(syncEngine: engine, phase: .step(step))

    flow.start()

    #expect(!flow.canStart)
    #expect(engine.account == .awaitingStart(username: Self.stored.username))
  }

  @Test
  func startWaitsWhileTheSettingsWindowSavesAnAccount() async throws {
    let store = RecordingFeedbinCredentialStore(loadResult: .success(Self.stored))
    let engine = makeEngine(store: store)
    await engine.loadAccountAtLaunch()
    let flow = SetupFlow(syncEngine: engine, phase: .step(.ready))
    let gate = AsyncGate()
    await store.holdAdd(until: gate)

    let saving = Task { try await engine.saveAccount(username: Self.stored.username, password: "changed") }
    try await waitUntil("the save reaches the Keychain add") {
      await store.calls.contains(.add(FeedbinCredentials(username: Self.stored.username, password: "changed")))
    }
    #expect(!flow.canStart)
    flow.start()
    #expect(engine.account == .awaitingStart(username: Self.stored.username))
    gate.open()
    #expect(try await saving.value)

    #expect(flow.canStart)
    flow.start()
    #expect(engine.account == .signedIn(username: Self.stored.username))
  }

  // MARK: A completed setup with no account

  @Test
  func completedInstallWithoutAnAccountUsesTheSettingsVariant() async {
    defaults.set(SetupMarker.complete.rawValue, forKey: setupMarkerUserDefaultsKey)
    let engine = makeEngine()
    await engine.loadAccountAtLaunch()

    #expect(engine.account == .noAccount)
    #expect(SettingsPaneVariant(phase: engine.account, isSetupComplete: engine.isSetupComplete) == .settings)
  }

  @Test
  func newInstallWithoutAnAccountUsesTheSetupVariant() async {
    let engine = makeEngine()
    await engine.loadAccountAtLaunch()

    #expect(engine.account == .noAccount)
    #expect(SettingsPaneVariant(phase: engine.account, isSetupComplete: engine.isSetupComplete) == .setup)
  }

  @Test
  func completedInstallWithoutAnAccountGoesFromTheAccountStepToReading() async {
    defaults.set(SetupMarker.complete.rawValue, forKey: setupMarkerUserDefaultsKey)
    let engine = makeEngine()
    await engine.loadAccountAtLaunch()
    let flow = SetupFlow(syncEngine: engine)
    #expect(SetupWindowRoute(phase: engine.account) == .setup)
    #expect(flow.phase == .step(.account))

    await signIn(flow)

    #expect(engine.account == .signedIn(username: Self.stored.username))
    #expect(SetupWindowRoute(phase: engine.account) == .reading)
    #expect(flow.phase == .step(.account))
  }

  // MARK: Sign-in failures

  @Test
  func rejectedSignInStaysAtTheAccountStep() async {
    let client = FakeFeedbinClient()
    await client.setVerifyResult(.success(false))
    let engine = makeEngine(client: client)
    await engine.loadAccountAtLaunch()
    let flow = SetupFlow(syncEngine: engine)

    await signIn(flow)

    #expect(flow.phase == .signInFailed(feedbinRejectedSignInMessage))
    #expect(flow.step == .account)
    #expect(engine.account == .noAccount)
    #expect(!flow.canContinue)
  }

  @Test
  func accountFromTheSettingsWindowAfterAFailedSignInLetsTheFlowContinue() async throws {
    let rejecting = FakeFeedbinClient()
    await rejecting.setVerifyResult(.success(false))
    let engine = SyncEngine(
      defaults: defaults, credentialStore: MemoryFeedbinCredentialStore(),
      makeClient: RecordingClientFactory { $0 == Self.stored ? FakeFeedbinClient() : rejecting }.make)
    await engine.loadAccountAtLaunch()
    let flow = SetupFlow(syncEngine: engine)
    await flow.signIn(username: Self.stored.username, password: "wrong")
    try #require(flow.phase == .signInFailed(feedbinRejectedSignInMessage))

    #expect(try await engine.saveAccount(username: Self.stored.username, password: Self.stored.password))
    flow.accountChanged()

    #expect(engine.account == .awaitingStart(username: Self.stored.username))
    #expect(flow.phase == .step(.account))
    #expect(flow.canContinue)
  }

  @Test
  func failedKeychainAddReturnsTheFlowToTheAccountStep() async throws {
    let store = RecordingFeedbinCredentialStore(loadResult: .success(Self.stored))
    let engine = makeEngine(store: store)
    await engine.loadAccountAtLaunch()
    let flow = SetupFlow(syncEngine: engine, phase: .step(.sync))
    await store.configureAddFailure(.osStatus(errSecInteractionNotAllowed))

    _ = try? await engine.saveAccount(username: Self.stored.username, password: "changed")
    flow.accountChanged()

    #expect(engine.account == .noAccount)
    #expect(flow.phase == .step(.account))
    #expect(flow.needsSignIn)
  }

  // MARK: Back and the navigation stack

  @Test
  func backAndThePopOfTheStackMoveOnlyBackward() async {
    let engine = makeEngine(store: MemoryFeedbinCredentialStore(credentials: Self.stored))
    await engine.loadAccountAtLaunch()
    let flow = SetupFlow(syncEngine: engine, phase: .step(.sync))
    #expect(flow.path == [.classification, .categories, .sync])

    flow.showPath([.classification, .categories, .sync, .ready])
    #expect(flow.step == .sync)
    flow.showPath([.classification])
    #expect(flow.step == .classification)
    flow.goBack()
    #expect(flow.step == .account)
    #expect(!flow.canGoBack)
    flow.goBack()
    #expect(flow.step == .account)
    #expect(flow.canContinue)
    flow.continueToNextStep()
    #expect(flow.step == .classification)
  }
}

// MARK: - Summary

@Suite("Setup summary")
struct SetupSummaryTests {
  private let isolatedDefaults: IsolatedDefaults

  init() throws {
    isolatedDefaults = try IsolatedDefaults("SetupSummary")
  }

  @Test
  func summaryShowsTheStoredValues() {
    let defaults = isolatedDefaults.defaults
    ClassificationProviderKind.persist(.vercel, in: defaults)
    VercelDecisionModel.persist(.microsoftDecision, in: defaults)
    SyncSchedule.storeInterval(900, in: defaults)
    defaults.set(14, forKey: articleKeepDaysUserDefaultsKey)

    let summary = SetupSummary(username: "reader@example.com", categoryCount: 12, defaults: defaults)

    #expect(summary.account == "reader@example.com")
    #expect(summary.provider == "Vercel AI Gateway, Decision-1.1 (Microsoft)")
    #expect(summary.categoryCount == 12)
    #expect(summary.syncInterval == "15 minutes")
    #expect(summary.keepPeriod == "14 days")
  }

  @Test
  func summaryOfAnUntouchedInstallShowsTheDefaults() {
    let summary = SetupSummary(username: "reader@example.com", categoryCount: 0, defaults: isolatedDefaults.defaults)

    #expect(summary.provider == "Apple Foundation Models")
    #expect(summary.syncInterval == "5 minutes")
    #expect(summary.keepPeriod == "7 days")
  }
}
