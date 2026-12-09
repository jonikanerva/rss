import SwiftData
import SwiftUI

/// The iPhone app. It opens its own store, signs in to Feedbin on this device,
/// syncs and classifies, and shows the articles (`STACK.md § 9`).
@main
struct FeederiOSApp: App {
  let storeConfiguration: ModelConfiguration
  @State
  private var launch: StoreLaunch
  @State
  private var syncEngine: SyncEngine
  @State
  private var classificationEngine: ClassificationEngine
  @State
  private var taxonomySync: TaxonomySync
  @State
  private var session: ForegroundSession
  @State
  private var backgroundRefresh: BackgroundRefresh
  /// The one web view configuration of the article readers and the preheat.
  @State
  private var articleWebConfiguration = ArticleWebConfiguration()

  /// Opens no store and reads no Keychain item: a launch in the background
  /// can run before the first unlock. `StoreLaunch` opens the store later.
  init() {
    let environment = ProcessInfo.processInfo.environment
    let useInMemoryStore = AppLaunch.usesInMemoryStores(in: environment)
    let configuration = AppLaunch.makeStoreConfiguration(isStoredInMemoryOnly: useInMemoryStore)
    storeConfiguration = configuration
    let engine = AppLaunch.makeSyncEngine(environment: environment)
    let classification = ClassificationEngine.make(environment: environment)
    let taxonomySync = TaxonomySync.make(environment: environment)
    let launch = StoreLaunch(
      configuration: configuration,
      protectedData: useInMemoryStore ? .alwaysAvailable : .live(storeURL: configuration.url),
      runBootstrap: { container in
        // The engine read the keep-days setting at init, which can run before
        // the first unlock. The bootstrap runs after the protected-data check.
        engine.refreshArticleCutoff()
        return await AppLaunch.bootstrap(
          container: container, syncEngine: engine, classificationEngine: classification, taxonomySync: taxonomySync)
      })
    let session = ForegroundSession(
      syncEngine: engine, classificationEngine: classification,
      backgroundRefreshSchedule: useInMemoryStore ? .none : .live(), taxonomySync: taxonomySync)
    _launch = State(initialValue: launch)
    _syncEngine = State(initialValue: engine)
    _classificationEngine = State(initialValue: classification)
    _taxonomySync = State(initialValue: taxonomySync)
    _session = State(initialValue: session)
    _backgroundRefresh = State(
      initialValue: BackgroundRefresh(launch: launch, syncEngine: engine, session: session))
  }

  var body: some Scene {
    // The task action is `@Sendable`: it captures the owner, never the state.
    let refresh = backgroundRefresh
    WindowGroup {
      storeGate
        .environment(syncEngine)
        .environment(classificationEngine)
        .environment(taxonomySync)
        .environment(session)
        .environment(articleWebConfiguration)
        .defaultAppStorage(AppDefaults.current)
    }
    .backgroundTask(.appRefresh(BackgroundRefresh.taskIdentifier)) {
      _ = await refresh.run()
    }
  }

  // MARK: - Store gate

  @ViewBuilder
  private var storeGate: some View {
    switch launch.storePhase {
    case nil:
      StoreOpenWait(launch: launch)
    case .ready(let container):
      bootstrapGate
        .modelContainer(container)
    case .failed(let failure):
      StoreRecoveryScreen(failure: failure, startOver: launch.startOver)
    }
  }

  // MARK: - Bootstrap gate

  @ViewBuilder
  private var bootstrapGate: some View {
    switch launch.bootstrapPhase {
    case .pending:
      ProgressView()
        .task { _ = await launch.bootstrap() }
    case .ready(let store):
      AccountGate(store: store)
    case .failed(let message):
      BootstrapFailedScreen(message: message)
    }
  }
}

/// Opens the store when the scene shows or becomes active. An active scene
/// runs on an unlocked device, so the store opens at the latest then.
private struct StoreOpenWait: View {
  let launch: StoreLaunch
  @Environment(\.scenePhase)
  private var scenePhase

  var body: some View {
    ProgressView()
      .onChange(of: scenePhase, initial: true) { launch.openStoreIfAvailable() }
  }
}
