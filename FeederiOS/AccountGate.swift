import SwiftData
import SwiftUI

/// Shows the screen of the Feedbin account phase of this device. A failed
/// Keychain read shows the unreadable state, never the sign-in form. The
/// reading stack shows for a signed-in account, and for a launch that uses no
/// account, such as the headless test host.
struct AccountGate: View {
  let store: StoreActors
  @Environment(SyncEngine.self)
  private var syncEngine
  @Environment(ForegroundSession.self)
  private var session
  @Environment(\.scenePhase)
  private var scenePhase

  var body: some View {
    content
      .task { await syncEngine.loadAccountAtLaunch() }
      .onChange(of: scenePhase, initial: true) { session.sceneChanged(to: scenePhase) }
      .onChange(of: syncEngine.account.isSignedIn) { session.signInChanged() }
  }

  @ViewBuilder
  private var content: some View {
    switch syncEngine.account {
    // The production engine completes the setup at once, so it never rests in
    // `.awaitingStart`.
    case .checking, .awaitingStart:
      ProgressView()
    case .noAccount:
      NavigationStack {
        SignInView()
      }
    case .unreadable:
      AccountUnreadableScreen()
    case .signedIn, .unused:
      ReadingRootView(store: store, readQueue: syncEngine)
    }
  }
}

/// The account state after a failed Keychain read. Retry reads the Keychain
/// again.
struct AccountUnreadableScreen: View {
  @Environment(SyncEngine.self)
  private var syncEngine

  var body: some View {
    ScrollableUnavailableView {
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
}

// MARK: - Previews

/// Builds the store actors for a preview container before the gate exists.
private struct AccountGatePreviewHost: View {
  @State
  private var container = PreviewSupport.makeContainer()
  @State
  private var syncEngine = SyncEngine.preview(account: .checking)
  @State
  private var classificationEngine = ClassificationEngine()
  @State
  private var store: StoreActors?

  var body: some View {
    Group {
      if let store {
        AccountGate(store: store)
      } else {
        ProgressView()
      }
    }
    .task {
      let writer = await DataWriter.makeDetached(modelContainer: container)
      let reader = await DataReader.makeDetached(modelContainer: container)
      store = StoreActors(writer: writer, reader: reader)
    }
    .environment(syncEngine)
    .environment(classificationEngine)
    .environment(ForegroundSession(syncEngine: syncEngine, classificationEngine: classificationEngine))
    .modelContainer(container)
  }
}

// The memory credential store answers at once, so the checking state turns
// into the sign-in form.
#Preview("Account - Checking, Then No Account") {
  AccountGatePreviewHost()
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
