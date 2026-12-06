import Foundation

/// The rows of the Feedbin account in Settings, on both apps. Settings never
/// reads the stored password, so the password row shows only a mask.
nonisolated struct FeedbinAccountRows: Equatable {
  let email: String
  let password: String
  let isPlaceholder: Bool
  let isEditEnabled: Bool

  init(phase: FeedbinAccountPhase) {
    switch phase {
    case .checking:
      self.init(email: "Checking…", password: "Checking…", isPlaceholder: true, isEditEnabled: false)
    case .noAccount, .unused:
      self.init(email: "Not configured", password: "Not set", isPlaceholder: true, isEditEnabled: phase == .noAccount)
    case .signedIn(let username), .awaitingStart(let username):
      self.init(email: username, password: "•••••", isPlaceholder: false, isEditEnabled: true)
    case .unreadable:
      self.init(
        email: "Could not read from Keychain", password: "Could not read from Keychain", isPlaceholder: false,
        isEditEnabled: true)
    }
  }

  private init(email: String, password: String, isPlaceholder: Bool, isEditEnabled: Bool) {
    self.email = email
    self.password = password
    self.isPlaceholder = isPlaceholder
    self.isEditEnabled = isEditEnabled
  }
}
