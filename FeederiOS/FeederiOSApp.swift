import SwiftData
import SwiftUI

/// The iPhone app. It opens its own store, signs in to Feedbin on this device,
/// syncs and classifies in the foreground, and shows the articles.
@main
struct FeederiOSApp: App {
  let storeConfiguration: ModelConfiguration
  /// `StoreRecovery` sets this phase. A failed open keeps every store file.
  @State
  private var storePhase: StorePhase
  @State
  private var syncEngine: SyncEngine
  @State
  private var classificationEngine: ClassificationEngine
  @State
  private var session: ForegroundSession
  @State
  private var bootstrapPhase: BootstrapPhase = .pending
  /// A new scene during `.pending` starts a new bootstrap task. This flag keeps
  /// one bootstrap run per store open.
  @State
  private var isBootstrapRunning = false

  init() {
    let useInMemoryStore = AppLaunch.usesInMemoryStores(in: ProcessInfo.processInfo.environment)
    let configuration = AppLaunch.makeStoreConfiguration(isStoredInMemoryOnly: useInMemoryStore)
    storeConfiguration = configuration
    // The `ModelContainer` open runs synchronously on MainActor, here and in
    // Start Over.
    _storePhase = State(initialValue: AppLaunch.openStore(configuration))
    let environment = ProcessInfo.processInfo.environment
    let engine = AppLaunch.makeSyncEngine(environment: environment)
    let classification = ClassificationEngine.make(environment: environment)
    _syncEngine = State(initialValue: engine)
    _classificationEngine = State(initialValue: classification)
    _session = State(initialValue: ForegroundSession(syncEngine: engine, classificationEngine: classification))
  }

  var body: some Scene {
    WindowGroup {
      storeGate
        .environment(syncEngine)
        .environment(classificationEngine)
        .environment(session)
        .defaultAppStorage(AppDefaults.current)
    }
  }

  // MARK: - Store gate

  @ViewBuilder
  private var storeGate: some View {
    switch storePhase {
    case .ready(let container):
      bootstrapGate(container: container)
        .modelContainer(container)
    case .failed(let failure):
      StoreRecoveryScreen(failure: failure, startOver: startOver)
    }
  }

  private func startOver() {
    bootstrapPhase = .pending
    storePhase = AppLaunch.startOver(storeConfiguration)
  }

  // MARK: - Bootstrap gate

  @ViewBuilder
  private func bootstrapGate(container: ModelContainer) -> some View {
    switch bootstrapPhase {
    case .pending:
      ProgressView()
        .task { await runBootstrap(container: container) }
    case .ready(let store):
      AccountGate(store: store)
    case .failed(let message):
      BootstrapFailedScreen(message: message)
    }
  }

  private func runBootstrap(container: ModelContainer) async {
    guard !isBootstrapRunning else { return }
    isBootstrapRunning = true
    defer { isBootstrapRunning = false }
    bootstrapPhase = await AppLaunch.bootstrap(
      container: container, syncEngine: syncEngine, classificationEngine: classificationEngine)
  }
}
