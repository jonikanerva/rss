import Foundation
import SwiftData
import Testing

@testable import Feeder

extension HeadlessModeTests {
  // MARK: - The test host boots headless

  /// `make test-all` sets `FEEDER_HEADLESS=1` on the host, so this runs there;
  /// a bare Cmd-U without the flag skips it, and `LaunchGateTests` still cover
  /// the gate.
  @Test(
    "Under FEEDER_HEADLESS the store gate yields an in-memory store",
    .enabled(if: HeadlessMode.isEnabled))
  func headlessForcesInMemoryStore() {
    let app = FeederApp()
    #expect(app.storeConfiguration.isStoredInMemoryOnly)
  }
}
