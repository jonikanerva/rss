import Foundation
import SwiftData
import Testing

@testable import Feeder

extension HeadlessModeTests {
  // MARK: - The test host boots headless

  /// `make test-all` sets `FEEDER_HEADLESS=1` on the host, so these run there;
  /// a bare Cmd-U without the flag skips them, and `LaunchGateTests` still
  /// cover the gates.
  @Test(
    "Under FEEDER_HEADLESS the store gate yields an in-memory store",
    .enabled(if: HeadlessMode.isEnabled))
  func headlessForcesInMemoryStore() {
    let app = FeederApp()
    #expect(app.storeConfiguration.isStoredInMemoryOnly)
  }

  @Test(
    "Under FEEDER_HEADLESS the host engine never reads the Keychain",
    .enabled(if: HeadlessMode.isEnabled))
  func headlessHostEngineIsUnused() {
    let engine = FeederApp.makeSyncEngine(environment: ProcessInfo.processInfo.environment)
    #expect(engine.credentialStore is MemoryFeedbinCredentialStore)
    #expect(engine.account == .unused)
  }
}
