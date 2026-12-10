import AppKit
import SwiftData
import SwiftUI

@main
struct FeederApp: App {
  let storeConfiguration: ModelConfiguration
  /// `StoreRecovery` sets this phase. A failed open keeps every store file.
  @State
  private var storePhase: StorePhase

  @State
  private var syncEngine = AppLaunch.makeSyncEngine(environment: ProcessInfo.processInfo.environment)
  @State
  private var classificationEngine = ClassificationEngine.make(environment: ProcessInfo.processInfo.environment)
  @State
  private var taxonomySync = TaxonomySync.make(environment: ProcessInfo.processInfo.environment)
  @State
  private var bootstrapPhase: BootstrapPhase = .pending
  /// A reopen during `.pending`, from the Dock or from Window → Feeder, creates
  /// a new window and a new bootstrap task. This flag keeps one bootstrap run
  /// per store open.
  @State
  private var isBootstrapRunning = false
  /// App-wide font settings, injected into both scenes. A size change
  /// re-renders only the views that read a font alias, so `ContentView`'s
  /// selection, focus, and scroll anchor survive it.
  @State
  private var fontSettings = AppFontSettings()
  /// The one web view configuration of the article readers and the preheat.
  @State
  private var articleWebConfiguration = ArticleWebConfiguration()
  /// Declare no second adaptor: SwiftUI allows one per app, so every app
  /// delegate hook belongs in `FeederAppDelegate`.
  @NSApplicationDelegateAdaptor(FeederAppDelegate.self)
  private var appDelegate

  init() {
    let useInMemoryStore = AppLaunch.usesInMemoryStores(in: ProcessInfo.processInfo.environment)
    let configuration = AppLaunch.makeStoreConfiguration(isStoredInMemoryOnly: useInMemoryStore)
    storeConfiguration = configuration

    // The `ModelContainer` open runs synchronously on MainActor, here and in
    // Start Over. `DataWriter.bootstrap()` handles everything after it on the
    // background actor.
    _storePhase = State(initialValue: AppLaunch.openStore(configuration))
  }

  var body: some Scene {
    WindowGroup(id: MainWindow.sceneID, for: MainWindow.self) { _ in
      newMainWindowContent
    } defaultValue: {
      .main
    }
    .commands { FeederCommands() }

    // The main window is the launch scene. Only `MainWindowGate` opens this
    // window, so it needs no launch presentation, no restoration, and no
    // Window menu item.
    Window(SetupWindow.title, id: SetupWindow.sceneID) {
      setupWindowContent
        .environment(syncEngine)
        .environment(classificationEngine)
        .environment(fontSettings)
        .defaultAppStorage(AppDefaults.current)
    }
    .defaultLaunchBehavior(.suppressed)
    .restorationBehavior(.disabled)
    .commandsRemoved()
    .windowResizability(.contentSize)

    Settings {
      settingsContent
        .environment(syncEngine)
        .environment(classificationEngine)
        .environment(fontSettings)
        .defaultAppStorage(AppDefaults.current)
    }
    .windowResizability(.contentSize)
  }

  // MARK: - Store gate

  /// The content of each new main window. The removal must run before the
  /// window's split view exists (`SplitViewAutosaveReset`). SwiftUI also
  /// reads this when the scene state changes; a repeated removal is harmless.
  private var newMainWindowContent: some View {
    SplitViewAutosaveReset.removeStaleFrames()
    return
      mainWindowContent
      .environment(syncEngine)
      .environment(classificationEngine)
      .environment(taxonomySync)
      .environment(fontSettings)
      .environment(articleWebConfiguration)
      .defaultAppStorage(AppDefaults.current)
  }

  @ViewBuilder
  private var mainWindowContent: some View {
    switch storePhase {
    case .ready(let container):
      bootstrapGate(container: container)
        .modelContainer(container)
    case .failed(let failure):
      StoreRecoveryView(failure: failure, startOver: startOver)
    }
  }

  @ViewBuilder
  private var settingsContent: some View {
    switch storePhase {
    case .ready(let container):
      SettingsView()
        .modelContainer(container)
    case .failed:
      StoreUnavailableSettingsView()
    }
  }

  /// The main window runs the bootstrap and reads the account before it opens
  /// this window, so the spinner shows only if that order breaks.
  @ViewBuilder
  private var setupWindowContent: some View {
    switch (storePhase, bootstrapPhase) {
    case (.ready(let container), .ready):
      SetupWindowContent()
        .modelContainer(container)
    default:
      bootstrapPendingView
        .frame(width: SetupView.width, height: SetupView.height)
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
      bootstrapPendingView
        .task { await runBootstrap(container: container) }
    case .ready(let store):
      MainWindowGate(store: store)
    case .failed(let message):
      bootstrapFailedView(message: message)
    }
  }

  private var bootstrapPendingView: some View {
    // The macOS HIG says not to label a spinning progress indicator, so this
    // stays a plain centred spinner.
    ProgressView()
      .controlSize(.large)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private func bootstrapFailedView(message: String) -> some View {
    ContentUnavailableView {
      Label("Couldn't open your feeds", systemImage: "exclamationmark.triangle")
    } description: {
      Text(message)
    } actions: {
      Button("Show in Finder") {
        NSWorkspace.shared.activateFileViewerSelecting([storeConfiguration.url.deletingLastPathComponent()])
      }
      Button("Quit Feeder") { NSApp.terminate(nil) }
    }
  }

  private func runBootstrap(container: ModelContainer) async {
    guard !isBootstrapRunning else { return }
    isBootstrapRunning = true
    defer { isBootstrapRunning = false }
    appDelegate.syncEngine = syncEngine
    appDelegate.classificationEngine = classificationEngine
    appDelegate.taxonomySync = taxonomySync
    taxonomySync.setActive(true)
    bootstrapPhase = await AppLaunch.bootstrap(
      container: container, syncEngine: syncEngine, classificationEngine: classificationEngine,
      taxonomySync: taxonomySync)
  }
}

// MARK: - App delegate

/// The app's `NSApplicationDelegate`. At activation it starts the read-state
/// routine, lets the classification engine end a loop wait, and reads the
/// taxonomy of iCloud again. At quit it
/// records the reads that no window wrote to the store yet. It adds no UI and
/// never calls `exit()`.
final class FeederAppDelegate: NSObject, NSApplicationDelegate {
  /// `FeederApp` owns the engines and sets these references in its bootstrap.
  weak var syncEngine: SyncEngine?
  weak var classificationEngine: ClassificationEngine?
  weak var taxonomySync: TaxonomySync?

  // MARK: - Launch

  func applicationWillFinishLaunching(_ notification: Notification) {
    // Feeder has one main window. A window tab is a second window, so remove
    // the tab commands and the tab bar's new-tab button.
    NSWindow.allowsAutomaticWindowTabbing = false
  }

  // MARK: - Activation

  func applicationDidBecomeActive(_ notification: Notification) {
    syncEngine?.refreshReadState()
    classificationEngine?.applicationDidBecomeActive()
    taxonomySync?.applicationDidBecomeActive()
  }

  // MARK: - Quit

  func applicationWillTerminate(_ notification: Notification) {
    // Keep this call synchronous: the process exits when this method returns,
    // so a Task or an actor hop started here can be lost (`STACK.md § 13`).
    syncEngine?.recordUnflushedReads()
  }
}
