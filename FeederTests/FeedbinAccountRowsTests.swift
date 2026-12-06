import Foundation
import Testing

@testable import Feeder

extension FeedbinAccountTests {
  // MARK: Settings rows

  @Test
  func settingsRowsFollowThePhase() {
    let checking = FeedbinAccountRows(phase: .checking)
    #expect(checking.email == "Checking…" && checking.isPlaceholder && !checking.isEditEnabled)

    let noAccount = FeedbinAccountRows(phase: .noAccount)
    #expect(noAccount.email == "Not configured" && noAccount.password == "Not set")
    #expect(noAccount.isPlaceholder && noAccount.isEditEnabled)

    let unused = FeedbinAccountRows(phase: .unused)
    #expect(unused.email == "Not configured" && !unused.isEditEnabled)

    let signedIn = FeedbinAccountRows(phase: .signedIn(username: Self.stored.username))
    #expect(signedIn.email == Self.stored.username && signedIn.password == "•••••")
    #expect(!signedIn.isPlaceholder && signedIn.isEditEnabled)
    #expect(FeedbinAccountRows(phase: .awaitingStart(username: Self.stored.username)) == signedIn)

    let unreadable = FeedbinAccountRows(phase: .unreadable)
    #expect(unreadable.email == "Could not read from Keychain" && unreadable.isEditEnabled)
  }
}
