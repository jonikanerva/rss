import Foundation

/// Every Feedbin account form must show this copy for a failed Keychain write.
nonisolated let feedbinKeychainSaveFailureMessage = "Could not save the Feedbin password to Keychain. Try again."

/// The sign-in copy for credentials that Feedbin rejects.
nonisolated let feedbinRejectedSignInMessage = "Invalid credentials. Please try again."

/// The message that a sign-in form shows after `save`, or nil when the save
/// stored the account. `save` follows `SyncEngine.saveAccount(username:password:)`.
func feedbinSignInFailureMessage(save: () async throws -> Bool) async -> String? {
  do {
    return try await save() ? nil : feedbinRejectedSignInMessage
  } catch is KeychainError {
    return feedbinKeychainSaveFailureMessage
  } catch {
    return error.localizedDescription
  }
}
