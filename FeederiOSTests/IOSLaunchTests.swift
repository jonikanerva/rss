import Foundation
import SwiftData
import SwiftUI
import Testing

@testable import Feeder

/// Pins the iPhone launch: the headless host store, the foreground sync rule,
/// and the sync state that the scope list shows.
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

  @Test(
    arguments: [
      (SyncStatusDisplay.syncing(fetched: 4, total: 10), "Fetching 4 of 10"),
      (.syncing(fetched: 0, total: 0), "Syncing"),
      (.failed(.authFailed("Invalid Feedbin credentials")), "Sign in expired"),
      (.failed(.network("The Internet connection appears to be offline.")), "Offline"),
      (.failed(.other("Feedbin returned an unexpected response.")), "Sync failed"),
      (.notSynced, "Not synced yet"),
    ])
  func statusTextNamesTheState(display: SyncStatusDisplay, text: String) {
    #expect(display.statusText == text)
  }

  @Test
  func syncedStatusTextNamesTheUpdate() {
    #expect(SyncStatusDisplay.synced(Self.lastSync).statusText.hasPrefix("Updated "))
  }

  /// The second line of the bottom bar shows only a drain that reports a count.
  @Test(
    arguments: [
      (true, 12, 200, "Categorizing 12 of 200"),
      (true, 0, 0, nil),
      (false, 12, 200, nil),
    ] as [(Bool, Int, Int, String?)])
  func categorizingTextNeedsARunningDrainWithACount(isClassifying: Bool, classified: Int, total: Int, text: String?) {
    #expect(categorizingStatusText(isClassifying: isClassifying, classifiedCount: classified, totalToClassify: total) == text)
  }
}
