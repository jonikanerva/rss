import SwiftUI

/// The value that the main `WindowGroup` presents. Feeder has one main window,
/// so the value has one case.
nonisolated enum MainWindow: String, Codable, Hashable, Sendable {
  case main

  static let sceneID = "main"
}

/// The main window after the bootstrap. A launch, a Dock reopen, or Window →
/// Feeder can open it while the account phase belongs to the setup: it then
/// opens the Set Up Feeder window and closes itself.
struct MainWindowGate: View {
  let store: StoreActors
  @Environment(SyncEngine.self)
  private var syncEngine
  @Environment(\.openWindow)
  private var openWindow
  @Environment(\.dismissWindow)
  private var dismissWindow

  var body: some View {
    // One branch for `ContentView`, so a phase change inside the reading route
    // keeps the window state.
    if SetupWindowRoute(phase: syncEngine.account) == .reading {
      ContentView(store: store, readQueue: syncEngine)
    } else {
      Color.clear
        .task {
          openWindow(id: SetupWindow.sceneID)
          dismissWindow(id: MainWindow.sceneID)
        }
    }
  }
}
