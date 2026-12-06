import SwiftUI

/// Each new main window reports the sign-in, also after a Dock reopen. The
/// session starts only while no periodic sync runs, so a new window never
/// restarts the sync or the classification. `startSync` must start the
/// periodic sync synchronously, before its first suspension.
nonisolated func startsSignedInSession(isSignedIn: Bool, isPeriodicSyncActive: Bool) -> Bool {
  isSignedIn && !isPeriodicSyncActive
}

/// Reads the account at launch and starts the session at the sign-in. The
/// Set Up Feeder window owns the phases without an account or with a setup
/// that is not complete (`SetupWindowRoute`).
struct FeedbinAccountLifecycle: ViewModifier {
  @Environment(SyncEngine.self)
  private var syncEngine
  let startSync: () -> Void

  func body(content: Content) -> some View {
    content
      .task { await syncEngine.loadAccountAtLaunch() }
      .onChange(of: syncEngine.account.isSignedIn, initial: true) { _, isSignedIn in
        if startsSignedInSession(isSignedIn: isSignedIn, isPeriodicSyncActive: syncEngine.isPeriodicSyncActive) {
          startSync()
        }
      }
  }
}
