import Foundation
import SwiftUI
import Testing

@testable import Feeder

/// Records the periodic-sync starts and stops of a session, so no test starts
/// the real periodic sync and its read of the shared URL cache.
@MainActor
private final class RecordingPeriodicSync {
  private(set) var isActive = false
  private(set) var startCount = 0

  var control: PeriodicSyncControl {
    PeriodicSyncControl(
      isActive: { self.isActive },
      start: {
        self.isActive = true
        self.startCount += 1
      },
      stop: { self.isActive = false })
  }
}

/// Pins the Feedbin work of the iPhone scene (`STACK.md § 9`).
@MainActor
@Suite("Foreground session", .serialized)
struct ForegroundSessionTests {
  private let isolatedDefaults: IsolatedDefaults
  private let timer = ManualSleep()

  init() throws {
    isolatedDefaults = try IsolatedDefaults("ForegroundSession")
  }

  private func makeEngine(client: FakeFeedbinClient) async throws -> (SyncEngine, DataWriter) {
    let writer = try await DataWriterTestSupport.makeWriter()
    let timer = timer
    let engine = SyncEngine(
      defaults: isolatedDefaults.defaults, credentialStore: MemoryFeedbinCredentialStore(),
      account: .signedIn(username: "reader@example.com"), sleep: { try await timer.sleep($0) })
    engine.attachWriter(writer)
    engine.attachClient(client)
    return (engine, writer)
  }

  private func seedUnreadEntries(_ ids: [Int], in writer: DataWriter) async throws {
    try await writer.syncFeeds([try FeedbinFixtures.subscription(id: 1, feedId: 100)])
    let entries = try ids.map { try FeedbinFixtures.entry(id: $0, feedId: 100) }
    _ = try await writer.persistEntries(entries, unreadIDs: Set(ids))
  }

  @Test("An active scene starts the periodic sync, an inactive scene keeps it, and the background stops it")
  func periodicSyncFollowsTheScene() async throws {
    let (engine, _) = try await makeEngine(client: FakeFeedbinClient())
    let periodicSync = RecordingPeriodicSync()
    let session = ForegroundSession(syncEngine: engine, periodicSync: periodicSync.control)

    session.sceneChanged(to: .active)
    #expect(periodicSync.isActive)
    #expect(session.sessionStartCount == 1)

    session.sceneChanged(to: .inactive)
    #expect(periodicSync.isActive)

    session.sceneChanged(to: .background)
    #expect(!periodicSync.isActive)

    session.sceneChanged(to: .active)
    #expect(periodicSync.isActive)
    #expect(periodicSync.startCount == 2)
    #expect(session.sessionStartCount == 2)
  }

  @Test("A sign-in starts the periodic sync only in an active scene")
  func signInStartsTheSyncWhileActive() async throws {
    let (engine, _) = try await makeEngine(client: FakeFeedbinClient())
    let periodicSync = RecordingPeriodicSync()
    let session = ForegroundSession(syncEngine: engine, periodicSync: periodicSync.control)

    session.sceneChanged(to: .background)
    session.signInChanged()
    #expect(!periodicSync.isActive)

    session.sceneChanged(to: .active)
    #expect(periodicSync.isActive)
  }

  @Test("Each activation runs the read-state routine, also while the periodic sync runs")
  func activationRunsTheReadStateRoutine() async throws {
    let client = FakeFeedbinClient()
    let (engine, _) = try await makeEngine(client: client)
    let periodicSync = RecordingPeriodicSync()
    let session = ForegroundSession(syncEngine: engine, periodicSync: periodicSync.control)

    session.sceneChanged(to: .active)
    // A call during a routine joins that routine, so this waits until the
    // first routine ends.
    await session.refreshReadState()
    #expect(await client.unreadIDsCallCount == 1)
    session.sceneChanged(to: .inactive)
    session.sceneChanged(to: .active)

    try await waitUntil("the second routine pulls the unread IDs") { await client.unreadIDsCallCount == 2 }
    #expect(periodicSync.startCount == 1)
    #expect(await client.fetchSubscriptionsCallCount == 0)
  }

  @Test("Pull to refresh applies the unread state of Feedbin")
  func pullToRefreshAppliesTheUnreadState() async throws {
    let client = FakeFeedbinClient()
    let (engine, writer) = try await makeEngine(client: client)
    try await seedUnreadEntries([1, 2], in: writer)
    await client.setUnreadIDsResponse([2])
    let session = ForegroundSession(syncEngine: engine, periodicSync: RecordingPeriodicSync().control)

    await session.refreshReadState()

    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 1)?.isRead == true)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 2)?.isRead == false)
  }

  /// Without the stop, the held sync completes after the gate opens and
  /// records its sync date.
  @Test("A sync that Try Again starts stops when the app goes to the background")
  func userSyncStopsInTheBackground() async throws {
    let client = FakeFeedbinClient()
    let gate = AsyncGate()
    await client.setEntryPagesResponse([FeedbinFixtures.entriesPage([])])
    await client.holdEntryPages(until: gate)
    let (engine, _) = try await makeEngine(client: client)
    let session = ForegroundSession(syncEngine: engine, periodicSync: RecordingPeriodicSync().control)

    session.requestSync()
    try await waitUntil("the sync waits for its first page") { await client.fetchEntryPagesCallCount == 1 }
    session.sceneChanged(to: .background)
    gate.open()
    try await waitUntil("the sync ends") { await MainActor.run { !engine.isSyncing } }

    #expect(engine.lastSyncDate == nil)
    #expect(engine.lastError == nil)
  }
}
