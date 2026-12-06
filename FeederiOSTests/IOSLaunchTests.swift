import Foundation
import SwiftData
import SwiftUI
import Testing

@testable import Feeder

/// Pins the iPhone launch: the headless host store and the foreground sync
/// rule.
@MainActor
@Suite("iPhone launch")
struct IOSLaunchTests {
  // MARK: - Headless host

  /// `make test` sets `FEEDER_HEADLESS=1` on the host; a run without the flag
  /// skips this, and `LaunchGateTests` still cover the gate.
  @Test(.enabled(if: HeadlessMode.isEnabled))
  func headlessHostOpensAnInMemoryStore() {
    #expect(FeederiOSApp().storeConfiguration.isStoredInMemoryOnly)
  }

  // MARK: - Foreground sync

  @Test
  func activeSceneWithAnAccountStartsTheSync() {
    #expect(foregroundSyncAction(scenePhase: .active, isSignedIn: true, isPeriodicSyncActive: false) == .start)
  }

  @Test
  func activeSceneKeepsARunningSync() {
    #expect(foregroundSyncAction(scenePhase: .active, isSignedIn: true, isPeriodicSyncActive: true) == .keep)
  }

  @Test
  func activeSceneWithoutAnAccountStartsNothing() {
    #expect(foregroundSyncAction(scenePhase: .active, isSignedIn: false, isPeriodicSyncActive: false) == .keep)
  }

  @Test(arguments: [false, true])
  func backgroundSceneStopsARunningSync(isSignedIn: Bool) {
    #expect(
      foregroundSyncAction(scenePhase: .background, isSignedIn: isSignedIn, isPeriodicSyncActive: true) == .stop)
    #expect(
      foregroundSyncAction(scenePhase: .background, isSignedIn: isSignedIn, isPeriodicSyncActive: false) == .keep)
  }

  @Test(arguments: [false, true])
  func inactiveSceneKeepsTheSyncState(isPeriodicSyncActive: Bool) {
    #expect(
      foregroundSyncAction(scenePhase: .inactive, isSignedIn: true, isPeriodicSyncActive: isPeriodicSyncActive)
        == .keep)
  }
}
