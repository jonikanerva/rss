import Foundation
import SwiftData
import Testing

@testable import Feeder

/// The retention purge of the iPhone reading stack keeps the open article,
/// and guards the rows of the deleted entries (`STACK.md § 9`). The engine
/// uses isolated defaults and the real writer on an in-memory store.
@MainActor
@Suite("Retention purge")
struct RetentionPurgeTests {
  private let isolatedDefaults: IsolatedDefaults
  /// Whole seconds, so the millisecond wire format round-trips it exactly.
  private static let now = Date(timeIntervalSince1970: 1_700_000_000)

  init() throws {
    isolatedDefaults = try IsolatedDefaults("RetentionPurge")
  }

  private func makeEngine(writer: DataWriter) -> SyncEngine {
    let engine = SyncEngine(
      defaults: isolatedDefaults.defaults, credentialStore: MemoryFeedbinCredentialStore(), account: .unused,
      makeClient: { _ in InertFeedbinClient() }, now: { Self.now })
    engine.attachWriter(writer)
    return engine
  }

  /// Entries 1 and 2 are past the 30-day ceiling; entry 3 is not.
  private func seedEntries(in writer: DataWriter) async throws {
    try await writer.syncFeeds([try FeedbinFixtures.subscription(id: 1, feedId: 100)])
    let entries = try [(1, 40.0), (2, 31.0), (3, 2.0)].map { id, daysAgo in
      try FeedbinFixtures.entry(
        id: id, feedId: 100, published: formatDateForFeedbin(Self.now.addingTimeInterval(-daysAgo * 86_400)))
    }
    _ = try await writer.persistEntries(entries, unreadIDs: [1, 2, 3])
  }

  @Test
  func purgeKeepsTheOpenArticleAndGuardsTheDeletedRows() async throws {
    let writer = try await DataWriterTestSupport.makeWriter()
    try await seedEntries(in: writer)
    let engine = makeEngine(writer: writer)
    let open = try #require(try await writer.fetchEntrySnapshot(feedbinEntryID: 2))
    let expired = try #require(try await writer.fetchEntrySnapshot(feedbinEntryID: 1))
    let version = engine.lastPersistedPageVersion

    let deleted = await engine.purgeExpiredEntries(keeping: [2], now: Self.now)

    #expect(deleted == [expired.persistentModelID])
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 1) == nil)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 2) != nil)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 3) != nil)
    #expect(engine.isDeletedEntry(expired.persistentModelID))
    #expect(!engine.isDeletedEntry(open.persistentModelID))
    #expect(engine.lastPersistedPageVersion == version &+ 1)
  }

  @Test
  func purgeWithNothingToDeleteSendsNoRefreshSignal() async throws {
    let writer = try await DataWriterTestSupport.makeWriter()
    try await seedEntries(in: writer)
    let engine = makeEngine(writer: writer)
    let version = engine.lastPersistedPageVersion

    let deleted = await engine.purgeExpiredEntries(keeping: [1, 2], now: Self.now)

    #expect(deleted.isEmpty)
    #expect(engine.lastPersistedPageVersion == version)
  }
}
