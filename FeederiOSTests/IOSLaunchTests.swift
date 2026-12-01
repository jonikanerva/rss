import Foundation
import SwiftData
import SwiftUI
import Testing

@testable import Feeder

/// Pins the iPhone launch: the headless host store, the foreground sync rule,
/// and the sync state that the signed-in screen shows.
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

  // MARK: - Sync status

  private static let lastSync = Date(timeIntervalSince1970: 1_700_000_000)
  private static let offline = SyncError.network("The Internet connection appears to be offline.")

  @Test
  func runningSyncComesBeforeAnEarlierFailure() {
    let display = SyncStatusDisplay.of(
      isSyncing: true, fetchedCount: 4, totalToFetch: 10, lastError: Self.offline, lastSyncDate: Self.lastSync)

    #expect(display == .syncing(fetched: 4, total: 10))
  }

  @Test
  func failureComesBeforeTheLastSuccess() {
    let display = SyncStatusDisplay.of(
      isSyncing: false, fetchedCount: 0, totalToFetch: 0, lastError: Self.offline, lastSyncDate: Self.lastSync)

    #expect(display == .failed(Self.offline))
  }

  @Test
  func lastSuccessShowsWithoutAFailure() {
    let display = SyncStatusDisplay.of(
      isSyncing: false, fetchedCount: 0, totalToFetch: 0, lastError: nil, lastSyncDate: Self.lastSync)

    #expect(display == .synced(Self.lastSync))
  }

  @Test
  func noSyncYetShowsNotSynced() {
    let display = SyncStatusDisplay.of(
      isSyncing: false, fetchedCount: 0, totalToFetch: 0, lastError: nil, lastSyncDate: nil)

    #expect(display == .notSynced)
  }
}
