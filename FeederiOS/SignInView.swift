import SwiftUI

/// The Feedbin sign-in form. A successful save changes the account phase of
/// `SyncEngine`, and then `onSaved` runs.
struct SignInView: View {
  @Environment(SyncEngine.self)
  private var syncEngine
  @State
  private var username: String
  @State
  private var password = ""
  @State
  private var isVerifying = false
  @State
  private var errorMessage: String?
  let title: String
  let onSaved: () -> Void

  /// `isVerifying` and `errorMessage` seed the previews of those states.
  init(
    title: String = "Welcome to Feeder", username: String = "", errorMessage: String? = nil,
    isVerifying: Bool = false, onSaved: @escaping () -> Void = {}
  ) {
    self.title = title
    _username = State(initialValue: username)
    _errorMessage = State(initialValue: errorMessage)
    _isVerifying = State(initialValue: isVerifying)
    self.onSaved = onSaved
  }

  private var canConnect: Bool { !username.isEmpty && !password.isEmpty && !isVerifying }

  var body: some View {
    Form {
      Section {
        TextField("Email", text: $username)
          .textContentType(.username)
          .keyboardType(.emailAddress)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
        SecureField("Password", text: $password)
          .textContentType(.password)
          .onSubmit(connect)
      } header: {
        Text("Connect your Feedbin account to get started.")
          .textCase(nil)
      } footer: {
        if let errorMessage {
          Text(errorMessage)
            .foregroundStyle(.red)
        }
      }

      Section {
        Button(action: connect) {
          if isVerifying {
            ProgressView()
              .frame(maxWidth: .infinity)
              .accessibilityLabel("Connecting")
          } else {
            Text("Connect")
              .frame(maxWidth: .infinity)
          }
        }
        .disabled(!canConnect)
      }
    }
    .navigationTitle(title)
  }

  private func connect() {
    guard canConnect else { return }
    Task { await signIn() }
  }

  private func signIn() async {
    isVerifying = true
    errorMessage = nil
    errorMessage = await feedbinSignInFailureMessage {
      try await syncEngine.saveAccount(username: username, password: password)
    }
    isVerifying = false
    if errorMessage == nil { onSaved() }
  }
}

// MARK: - Previews

#Preview("Sign In - Empty") {
  NavigationStack {
    SignInView()
  }
  .environment(SyncEngine.preview(account: .noAccount))
}

#Preview("Sign In - Verifying") {
  NavigationStack {
    SignInView(username: "reader@example.com", isVerifying: true)
  }
  .environment(SyncEngine.preview(account: .noAccount))
}

#Preview("Sign In - Rejected") {
  NavigationStack {
    SignInView(username: "reader@example.com", errorMessage: feedbinRejectedSignInMessage)
  }
  .environment(SyncEngine.preview(account: .noAccount))
}

#Preview("Sign In - Offline") {
  NavigationStack {
    SignInView(username: "reader@example.com", errorMessage: "The Internet connection appears to be offline.")
  }
  .environment(SyncEngine.preview(account: .noAccount))
}

#Preview("Sign In - Keychain Error, Largest Text") {
  NavigationStack {
    SignInView(username: "reader@example.com", errorMessage: feedbinKeychainSaveFailureMessage)
  }
  .environment(SyncEngine.preview(account: .noAccount))
  .dynamicTypeSize(.accessibility5)
}
