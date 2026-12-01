import Foundation
import Security
import Testing

@testable import Feeder

/// Pins the message of a sign-in form for each save outcome. A failed Keychain
/// write must never read as rejected credentials.
@MainActor
@Suite("Feedbin sign-in message")
struct FeedbinSignInTests {
  @Test
  func savedAccountShowsNoMessage() async {
    #expect(await feedbinSignInFailureMessage { true } == nil)
  }

  @Test
  func rejectedCredentialsShowTheRejectedCopy() async {
    #expect(await feedbinSignInFailureMessage { false } == feedbinRejectedSignInMessage)
  }

  @Test(arguments: [KeychainError.osStatus(errSecDuplicateItem), .osStatus(errSecInteractionNotAllowed), .encodingFailed])
  func failedKeychainWriteShowsTheKeychainCopy(error: KeychainError) async {
    #expect(await feedbinSignInFailureMessage { throw error } == feedbinKeychainSaveFailureMessage)
  }

  @Test
  func otherFailureShowsItsDescription() async {
    let error = URLError(.notConnectedToInternet)

    #expect(await feedbinSignInFailureMessage { throw error } == error.localizedDescription)
  }
}
