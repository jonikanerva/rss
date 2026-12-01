import SwiftUI

/// What the iPhone does with the periodic sync after a change of the scene
/// phase or of the sign-in.
enum ForegroundSyncAction: Equatable {
  case start
  case stop
  case keep
}

/// The iPhone syncs only while its scene is active: an active scene with a
/// signed-in account starts the periodic sync, and a scene in the background
/// stops it. An inactive scene, for example during an incoming call, keeps the
/// current state.
nonisolated func foregroundSyncAction(
  scenePhase: ScenePhase, isSignedIn: Bool, isPeriodicSyncActive: Bool
) -> ForegroundSyncAction {
  switch scenePhase {
  case .active:
    isSignedIn && !isPeriodicSyncActive ? .start : .keep
  case .background:
    isPeriodicSyncActive ? .stop : .keep
  default:
    .keep
  }
}

/// Shows the screen of the Feedbin account phase of this device. A failed
/// Keychain read shows the unreadable state, never the sign-in form.
struct AccountGate: View {
  @Environment(SyncEngine.self)
  private var syncEngine
  @Environment(\.scenePhase)
  private var scenePhase
  @State
  private var sessionStartCount = 0
  /// Runs in a task that this view owns, after each start of the periodic sync.
  let startSession: () async -> Void

  var body: some View {
    content
      .task { await syncEngine.loadAccountAtLaunch() }
      .task(id: sessionStartCount) {
        guard sessionStartCount > 0 else { return }
        await startSession()
      }
      .onChange(of: scenePhase, initial: true) { applyForegroundSync() }
      .onChange(of: syncEngine.account.isSignedIn) { applyForegroundSync() }
  }

  @ViewBuilder
  private var content: some View {
    switch syncEngine.account {
    case .checking:
      ProgressView()
    case .noAccount:
      NavigationStack {
        SignInView()
      }
    case .unreadable:
      AccountUnreadableScreen()
    case .signedIn, .unused:
      SyncStatusScreen()
    }
  }

  private func applyForegroundSync() {
    let action = foregroundSyncAction(
      scenePhase: scenePhase, isSignedIn: syncEngine.account.isSignedIn,
      isPeriodicSyncActive: syncEngine.isPeriodicSyncActive)
    switch action {
    case .start:
      syncEngine.startPeriodicSync()
      sessionStartCount += 1
    case .stop:
      syncEngine.stopPeriodicSync()
    case .keep:
      break
    }
  }
}

/// The account state after a failed Keychain read. Retry reads the Keychain
/// again.
struct AccountUnreadableScreen: View {
  @Environment(SyncEngine.self)
  private var syncEngine

  var body: some View {
    ContentUnavailableView {
      Label("Feeder could not read your Feedbin account", systemImage: "key.slash")
    } description: {
      Text("Keychain did not return the Feedbin password. Try again.")
    } actions: {
      Button("Try Again") {
        Task { await syncEngine.retryAccount() }
      }
      .buttonStyle(.borderedProminent)
    }
  }
}

// MARK: - Previews

// The memory credential store answers at once, so the checking state turns
// into the sign-in form.
#Preview("Account - Checking, Then No Account") {
  AccountGate(startSession: {})
    .environment(SyncEngine.preview(account: .checking))
}

#Preview("Account - Unreadable") {
  AccountUnreadableScreen()
    .environment(SyncEngine.preview(account: .unreadable))
}

#Preview("Account - Unreadable, Largest Text") {
  AccountUnreadableScreen()
    .environment(SyncEngine.preview(account: .unreadable))
    .dynamicTypeSize(.accessibility5)
}
