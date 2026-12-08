import Foundation
import Security
import Testing

@testable import Feeder

/// Covers the pure status mapping only. No test here may call a `SecItem…`
/// function: the test host runs in the owner's real app container and Keychain.
@Suite("KeychainHelper status rule")
struct KeychainHelperTests {
  private static let failedStatuses: [OSStatus] = [
    errSecAuthFailed, errSecUserCanceled, errSecInteractionNotAllowed, errSecParam, -1,
  ]

  @Test
  func successReturnsTheStoredValue() throws {
    #expect(try KeychainHelper.decodeReadResult(status: errSecSuccess, data: Data("sk-test".utf8)) == "sk-test")
  }

  @Test
  func emptyDataStaysAnEmptyValue() throws {
    #expect(try KeychainHelper.decodeReadResult(status: errSecSuccess, data: Data()) == "")
  }

  @Test(arguments: [nil, Data([0xC3, 0x28]), Data([0xFF])] as [Data?])
  func successWithoutUTF8DataIsAFailedRead(data: Data?) {
    #expect(throws: KeychainError.encodingFailed) {
      try KeychainHelper.decodeReadResult(status: errSecSuccess, data: data)
    }
  }

  @Test
  func missingItemIsNoKey() throws {
    #expect(try KeychainHelper.decodeReadResult(status: errSecItemNotFound, data: nil) == nil)
  }

  @Test(arguments: KeychainHelperTests.failedStatuses)
  func everyOtherStatusIsAFailedRead(status: OSStatus) {
    #expect(throws: KeychainError.osStatus(status)) {
      try KeychainHelper.decodeReadResult(status: status, data: Data("sk-test".utf8))
    }
  }

  @Test
  func probeReportsWhetherTheItemExists() throws {
    #expect(try KeychainHelper.decodeExistsResult(status: errSecSuccess))
    #expect(try !KeychainHelper.decodeExistsResult(status: errSecItemNotFound))
  }

  // MARK: - Add query

  @Test
  func systemDefaultAddQueryHoldsOnlyTheItemIdentityAndTheValue() {
    let query = KeychainHelper.addQuery(key: "test_account", value: "secret", accessibility: .systemDefault)

    #expect(
      Set(query.keys)
        == [kSecClass as String, kSecAttrService as String, kSecAttrAccount as String, kSecValueData as String])
    #expect(query[kSecClass as String] as? String == kSecClassGenericPassword as String)
    #expect(query[kSecAttrService as String] as? String == "com.calmdonut.feeder")
    #expect(query[kSecAttrAccount as String] as? String == "test_account")
    #expect(query[kSecValueData as String] as? Data == Data("secret".utf8))
  }

  @Test
  func deviceOnlyAddQueryIsReadableAfterTheFirstUnlockOnThisDeviceOnly() {
    let query = KeychainHelper.addQuery(
      key: "test_account", value: "secret", accessibility: .afterFirstUnlockThisDeviceOnly)
    let base = KeychainHelper.addQuery(key: "test_account", value: "secret", accessibility: .systemDefault)

    #expect(Set(query.keys) == Set(base.keys).union([kSecAttrAccessible as String]))
    #expect(
      query[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
  }

  /// The Mac add query stays without an accessibility attribute; the iPhone
  /// keeps each item on the device.
  @Test
  func eachPlatformAddsItsOwnAccessibility() {
    #if os(iOS)
      #expect(KeychainAccessibility.platformDefault == .afterFirstUnlockThisDeviceOnly)
    #else
      #expect(KeychainAccessibility.platformDefault == .systemDefault)
    #endif
  }

  @Test(arguments: KeychainHelperTests.failedStatuses)
  func failedProbeIsNotAMissingItem(status: OSStatus) {
    #expect(throws: KeychainError.osStatus(status)) {
      try KeychainHelper.decodeExistsResult(status: status)
    }
  }
}
