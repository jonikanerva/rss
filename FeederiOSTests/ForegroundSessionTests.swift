import Foundation
import SwiftUI
import Testing

@testable import Feeder

/// Pins the Feedbin work of the iPhone scene (`STACK.md § 9`). Each start of
/// the periodic sync reads the shared URL cache for credential residue; that
/// cache belongs to the simulator device of the run.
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
    let client = FakeFeedbinClient()
    let (engine, _) = try await makeEngine(client: client)
    let session = ForegroundSession(syncEngine: engine)

    session.sceneChanged(to: .active)
    #expect(engine.isPeriodicSyncActive)
    #expect(session.sessionStartCount == 1)

    session.sceneChanged(to: .inactive)
    #expect(engine.isPeriodicSyncActive)

    session.sceneChanged(to: .background)
    #expect(!engine.isPeriodicSyncActive)

    session.sceneChanged(to: .active)
    #expect(engine.isPeriodicSyncActive)
    #expect(session.sessionStartCount == 2)
    session.sceneChanged(to: .background)
  }

  @Test("A sign-in starts the periodic sync only in an active scene")
  func signInStartsTheSyncWhileActive() async throws {
    let client = FakeFeedbinClient()
    let (engine, _) = try await makeEngine(client: client)
    let session = ForegroundSession(syncEngine: engine)

    session.sceneChanged(to: .background)
    session.signInChanged()
    #expect(!engine.isPeriodicSyncActive)

    session.sceneChanged(to: .active)
    #expect(engine.isPeriodicSyncActive)
    session.sceneChanged(to: .background)
  }

  @Test("Each activation runs the read-state routine, also while the periodic sync waits")
  func activationRunsTheReadStateRoutine() async throws {
    let client = FakeFeedbinClient()
    let (engine, _) = try await makeEngine(client: client)
    let session = ForegroundSession(syncEngine: engine)
    session.sceneChanged(to: .active)
    try await waitUntil("the first sync ends") { await MainActor.run { engine.lastSyncDate != nil } }
    let pullsBefore = await client.unreadIDsCallCount
    let syncsBefore = await client.fetchSubscriptionsCallCount

    session.sceneChanged(to: .inactive)
    session.sceneChanged(to: .active)

    try await waitUntil("the routine pulls the unread IDs") {
      await client.unreadIDsCallCount > pullsBefore
    }
    #expect(await client.fetchSubscriptionsCallCount == syncsBefore)
    session.sceneChanged(to: .background)
  }

  @Test("Pull to refresh applies the unread state of Feedbin")
  func pullToRefreshAppliesTheUnreadState() async throws {
    let client = FakeFeedbinClient()
    let (engine, writer) = try await makeEngine(client: client)
    try await seedUnreadEntries([1, 2], in: writer)
    await client.setUnreadIDsResponse([2])
    let session = ForegroundSession(syncEngine: engine)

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
    let session = ForegroundSession(syncEngine: engine)

    session.requestSync()
    try await waitUntil("the sync waits for its first page") { await client.fetchEntryPagesCallCount == 1 }
    session.sceneChanged(to: .background)
    gate.open()
    try await waitUntil("the sync ends") { await MainActor.run { !engine.isSyncing } }

    #expect(engine.lastSyncDate == nil)
    #expect(engine.lastError == nil)
  }
}
