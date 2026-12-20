import Foundation
import Testing

@testable import Feeder

// MARK: - DataWriter Entry Tests

/// `.serialized`: the pinned-selection tests open a `DataReader` (2nd read-only
/// context) alongside the writer. Serialises WITHIN this suite; the target-wide
/// coordinator cap is the `make test` gate's `-parallel-testing-enabled NO`
/// (STACK.md §13). Not a production limitation.
@Suite(.serialized)
struct DataWriterEntryTests {
  // MARK: - Helpers

  private func makeWriter() async throws -> DataWriter {
    try await DataWriterTestSupport.makeWriter()
  }

  /// Reference instant for the tests that pass a cutoff, in place of the clock.
  private static let reference = Date(timeIntervalSince1970: 1_750_000_000)

  private func seedFeed(_ writer: DataWriter, id: Int = 1, feedId: Int = 100) async throws {
    let sub = try FeedbinFixtures.subscription(id: id, feedId: feedId)
    try await writer.syncFeeds([sub])
  }

  // MARK: - applyExtractedContent

  @Test
  func unavailableEntriesLeaveTheExtractedContentRequests() async throws {
    let writer = try await makeWriter()
    try await seedFeed(writer)
    let entries = [
      try FeedbinFixtures.entry(id: 1001, extractedContentURL: "https://extract.example.com/1"),
      try FeedbinFixtures.entry(id: 1002, extractedContentURL: "https://extract.example.com/2"),
      try FeedbinFixtures.entry(id: 1003, extractedContentURL: "https://extract.example.com/3"),
    ]
    _ = try await writer.persistEntries(entries, unreadIDs: [])

    try await writer.applyExtractedContent(
      results: [(entryID: 1001, content: "<p>Full</p>")], unavailableEntryIDs: [1002])

    let remaining = try await writer.fetchExtractedContentRequests(cutoffDate: .distantPast).map(\.entryID)
    #expect(remaining == [1003])
  }

  // MARK: - fetchExtractedContentRequests

  /// Only entries inside the keep-days window get a request, newest first in
  /// timeline order. An entry with extracted content or no extract URL gets none.
  @Test
  func extractedContentRequestsStayInsideTheWindowNewestFirst() async throws {
    let writer = try await makeWriter()
    try await seedFeed(writer)
    func published(_ offset: TimeInterval) -> String {
      formatDateForFeedbin(Self.reference.addingTimeInterval(offset))
    }
    let entries = [
      try FeedbinFixtures.entry(id: 1001, published: published(-1), extractedContentURL: "https://extract.example.com/1"),
      try FeedbinFixtures.entry(id: 1002, published: published(0), extractedContentURL: "https://extract.example.com/2"),
      try FeedbinFixtures.entry(id: 1003, published: published(3600), extractedContentURL: "https://extract.example.com/3"),
      try FeedbinFixtures.entry(id: 1004, published: published(3600), extractedContentURL: "https://extract.example.com/4"),
      try FeedbinFixtures.entry(id: 1005, published: published(60), extractedContentURL: "https://extract.example.com/5"),
      try FeedbinFixtures.entry(id: 1006, published: published(7200)),
    ]
    _ = try await writer.persistEntries(entries, unreadIDs: [])
    try await writer.applyExtractedContent(results: [(entryID: 1005, content: "<p>Full</p>")])

    let requests = try await writer.fetchExtractedContentRequests(cutoffDate: Self.reference)

    #expect(requests.map(\.entryID) == [1004, 1003, 1002])
    #expect(requests.first?.url == "https://extract.example.com/4")
  }

  // MARK: - persistEntries

  @Test
  func persistEntriesInsertsNewEntries() async throws {
    let writer = try await makeWriter()
    try await seedFeed(writer)

    let entries = [
      try FeedbinFixtures.entry(id: 1001),
      try FeedbinFixtures.entry(id: 1002, title: "Second Article"),
    ]
    let count = try await writer.persistEntries(entries, unreadIDs: Set(entries.map(\.id)))

    #expect(count == 2)
  }

  @Test
  func persistEntriesDeduplicates() async throws {
    let writer = try await makeWriter()
    try await seedFeed(writer)

    let entry = try FeedbinFixtures.entry(id: 1001)
    let first = try await writer.persistEntries([entry], unreadIDs: Set([1001]))
    let second = try await writer.persistEntries([entry], unreadIDs: Set([1001]))

    #expect(first == 1)
    #expect(second == 0)
  }

  @Test
  func persistEntriesComputesPlainText() async throws {
    let writer = try await makeWriter()
    try await seedFeed(writer)

    let entry = try FeedbinFixtures.entry(
      id: 1001, content: "<p>Hello <b>world</b></p>")
    _ = try await writer.persistEntries([entry], unreadIDs: Set([1001]))

    let inputs = try await writer.fetchUnclassifiedInputs(cutoffDate: .distantPast, limit: .max)
    let persisted = inputs.first { $0.entryID == 1001 }
    #expect(persisted != nil)
    #expect(persisted?.body.contains("Hello") == true)
    #expect(persisted?.body.contains("world") == true)
    // HTML tags should be stripped
    #expect(persisted?.body.contains("<p>") == false)
  }

  @Test
  func persistEntriesAssociatesWithFeed() async throws {
    let writer = try await makeWriter()
    let sub = try FeedbinFixtures.subscription(
      id: 1, feedId: 100,
      siteUrl: "https://www.theverge.com")
    try await writer.syncFeeds([sub])

    let entry = try FeedbinFixtures.entry(id: 1001, feedId: 100)
    let count = try await writer.persistEntries([entry], unreadIDs: Set([1001]))

    #expect(count == 1)
    let inputs = try await writer.fetchUnclassifiedInputs(cutoffDate: .distantPast, limit: .max)
    #expect(inputs.count == 1)
    #expect(inputs.first?.title == "Test Article")
  }

  @Test
  func persistEntriesMarksAsRead() async throws {
    let writer = try await makeWriter()
    try await seedFeed(writer)

    let unreadEntry = try FeedbinFixtures.entry(id: 1001)
    let readEntry = try FeedbinFixtures.entry(id: 1002, title: "Read One")
    _ = try await writer.persistEntries([unreadEntry], unreadIDs: Set([1001]))
    _ = try await writer.persistEntries([readEntry], unreadIDs: Set())

    let snap1 = try await writer.fetchEntrySnapshot(feedbinEntryID: 1001)
    let snap2 = try await writer.fetchEntrySnapshot(feedbinEntryID: 1002)
    #expect(snap1?.isRead == false)
    #expect(snap2?.isRead == true)
  }

  @Test
  func persistEntriesWithUnreadIDsSetsReadState() async throws {
    let writer = try await makeWriter()
    try await seedFeed(writer)

    let entries = [
      try FeedbinFixtures.entry(id: 1001),
      try FeedbinFixtures.entry(id: 1002, title: "Read Article"),
    ]
    // 1001 is unread, 1002 is not in unread set so it's read
    let count = try await writer.persistEntries(entries, unreadIDs: Set([1001]))

    #expect(count == 2)

    let snap1 = try await writer.fetchEntrySnapshot(feedbinEntryID: 1001)
    let snap2 = try await writer.fetchEntrySnapshot(feedbinEntryID: 1002)
    #expect(snap1?.isRead == false)
    #expect(snap2?.isRead == true)
  }

  // MARK: - applyClassification

  @Test
  func applyClassificationSetsFields() async throws {
    let writer = try await makeWriter()
    try await seedFeed(writer)

    let entry = try FeedbinFixtures.entry(id: 1001)
    _ = try await writer.persistEntries([entry], unreadIDs: Set([1001]))

    try await writer.addFolder(label: "tech", displayName: "Tech", sortOrder: 0)
    try await writer.addCategory(
      label: "apple", displayName: "Apple",
      description: "Apple news", sortOrder: 0, folderLabel: "tech")

    let result = ClassificationResult(
      entryID: 1001,
      categoryLabel: "apple"
    )
    try await writer.applyClassification(entryID: 1001, result: result)

    let snapshot = try await writer.fetchEntrySnapshot(feedbinEntryID: 1001)
    #expect(snapshot?.isClassified == true)
    #expect(snapshot?.primaryCategory == "apple")
    #expect(snapshot?.primaryFolder == "tech")
  }

  @Test
  func applyClassificationSetsPrimaryFolderForRootCategory() async throws {
    let writer = try await makeWriter()
    try await seedFeed(writer)

    let entry = try FeedbinFixtures.entry(id: 1001)
    _ = try await writer.persistEntries([entry], unreadIDs: Set([1001]))

    try await writer.addCategory(
      label: "science", displayName: "Science",
      description: "Science", sortOrder: 0)

    let result = ClassificationResult(
      entryID: 1001,
      categoryLabel: "science"
    )
    try await writer.applyClassification(entryID: 1001, result: result)

    let snapshot = try await writer.fetchEntrySnapshot(feedbinEntryID: 1001)
    #expect(snapshot?.primaryCategory == "science")
    #expect(snapshot?.primaryFolder == "")
  }

  @Test
  func applyClassificationFallsBackToUncategorized() async throws {
    let writer = try await makeWriter()
    try await seedFeed(writer)

    let entry = try FeedbinFixtures.entry(id: 1001)
    _ = try await writer.persistEntries([entry], unreadIDs: Set([1001]))

    let result = ClassificationResult(
      entryID: 1001,
      categoryLabel: "nonexistent"
    )
    try await writer.applyClassification(entryID: 1001, result: result)

    let snapshot = try await writer.fetchEntrySnapshot(feedbinEntryID: 1001)
    #expect(snapshot?.primaryCategory == uncategorizedLabel)
  }

  @Test
  func applyClassificationHandlesMissingEntry() async throws {
    let writer = try await makeWriter()

    let result = ClassificationResult(
      entryID: 99999,
      categoryLabel: "technology"
    )
    // Should not crash — guard returns early for missing entry
    try await writer.applyClassification(entryID: 99999, result: result)
  }

  @Test
  func classificationUsesPublisherSiteAndLinkHostOnly() async throws {
    let writer = try await makeWriter()
    let feed = try FeedbinFixtures.subscription(
      title: "Publisher", feedUrl: "https://relay.example/feed?key=private", siteUrl: "https://www.publisher.example/blog")
    try await writer.syncFeeds([feed])
    let entry = try FeedbinFixtures.entry(url: "https://link.example:8080/path?tracking=private#section")
    _ = try await writer.persistEntries([entry], unreadIDs: [])
    let inputs = try await writer.fetchUnclassifiedInputs(cutoffDate: .distantPast, limit: 1)
    #expect(inputs.first?.source == ClassificationSource(feed: "Publisher", feedDomain: "publisher.example", articleDomain: "link.example"))
  }

  // MARK: - countUnclassifiedEntries / fetchUnclassifiedInputs(limit:)

  /// The live classification denominator comes from `countUnclassifiedEntries`,
  /// so it must count exactly the rows the runner would drain: unclassified and
  /// inside the retention window. The count and the bounded fetch can never
  /// disagree.
  @Test
  func countUnclassifiedRespectsCutoffAndClassifiedFlag() async throws {
    let writer = try await makeWriter()
    try await seedFeed(writer)
    try await writer.addCategory(
      label: "tech", displayName: "Tech", description: "Tech news", sortOrder: 0)

    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let referenceIso = iso.string(from: Self.reference)
    // One entry well outside a one-year window, two inside it.
    let old = try FeedbinFixtures.entry(id: 1001, published: "2020-01-01T00:00:00.000000Z")
    let recentA = try FeedbinFixtures.entry(id: 1002, title: "Recent A", published: referenceIso)
    let recentB = try FeedbinFixtures.entry(id: 1003, title: "Recent B", published: referenceIso)
    _ = try await writer.persistEntries([old, recentA, recentB], unreadIDs: Set([1001, 1002, 1003]))

    let oneYearBefore = Self.reference.addingTimeInterval(-365 * 86_400)
    // Old entry is before the cutoff → excluded; both recent are unclassified.
    #expect(try await writer.countUnclassifiedEntries(cutoffDate: oneYearBefore) == 2)

    // Classifying one recent entry drops the pending count by one.
    try await writer.applyClassification(
      entryID: 1002,
      result: ClassificationResult(entryID: 1002, categoryLabel: "tech"))
    #expect(try await writer.countUnclassifiedEntries(cutoffDate: oneYearBefore) == 1)

    // A distant-past cutoff pulls the older entry back into scope.
    #expect(try await writer.countUnclassifiedEntries(cutoffDate: .distantPast) == 2)
  }

  /// The runner drains in bounded chunks: `fetchUnclassifiedInputs(limit:)`
  /// must cap the row set at `limit` and hand back the newest entries first
  /// (createdAt-descending), so classification stays bounded in memory
  /// (`STACK.md § 4`) and processes fresh articles ahead of the backlog.
  @Test
  func fetchUnclassifiedInputsHonoursLimitNewestFirst() async throws {
    let writer = try await makeWriter()
    try await seedFeed(writer)

    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    // createdAt == published in the fixture; ascending IDs get ascending
    // timestamps, so the newest-first sort returns them in descending-ID order.
    let entries = try (0..<5).map { index in
      try FeedbinFixtures.entry(
        id: 1001 + index,
        title: "Article \(index)",
        published: iso.string(from: Self.reference.addingTimeInterval(Double(index) * 60))
      )
    }
    _ = try await writer.persistEntries(entries, unreadIDs: Set(entries.map(\.id)))

    let limited = try await writer.fetchUnclassifiedInputs(cutoffDate: .distantPast, limit: 3)
    #expect(limited.count == 3)
    #expect(limited.map(\.entryID) == [1005, 1004, 1003])

    // A limit past the row count returns every pending entry.
    let all = try await writer.fetchUnclassifiedInputs(cutoffDate: .distantPast, limit: 50)
    #expect(all.count == 5)
  }

  // MARK: - updateReadState

  @Test
  func updateReadStateBulkUpdate() async throws {
    let writer = try await makeWriter()
    try await seedFeed(writer)

    let entries = [
      try FeedbinFixtures.entry(id: 1001),
      try FeedbinFixtures.entry(id: 1002, title: "Second"),
      try FeedbinFixtures.entry(id: 1003, title: "Third"),
    ]
    _ = try await writer.persistEntries(entries, unreadIDs: Set(entries.map(\.id)))

    // Mark 1001 as unread, 1002 and 1003 become read — 2 flips (1002, 1003)
    let firstFlips = try await writer.updateReadState(unreadIDs: Set([1001]), queuedReadIDs: [], queuedUnreadIDs: [], heldIDs: [])
    #expect(firstFlips == 2)

    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 1001)?.isRead == false)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 1002)?.isRead == true)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 1003)?.isRead == true)

    // Flip: only 1002 unread, rest become read — 2 flips (1001 read, 1002 unread)
    let secondFlips = try await writer.updateReadState(unreadIDs: Set([1002]), queuedReadIDs: [], queuedUnreadIDs: [], heldIDs: [])
    #expect(secondFlips == 2)

    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 1001)?.isRead == true)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 1002)?.isRead == false)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 1003)?.isRead == true)
  }

  @Test
  func updateReadStateNoChangesSkipsSave() async throws {
    let writer = try await makeWriter()

    // No entries exist — should not crash, should report 0 flips
    let flips = try await writer.updateReadState(unreadIDs: Set(), queuedReadIDs: [], queuedUnreadIDs: [], heldIDs: [])
    #expect(flips == 0)
  }

  @Test
  func updateReadStateKeepsQueuedIDsRead() async throws {
    let writer = try await makeWriter()
    try await seedFeed(writer)
    let (queuedRead, queuedUnread, readNotQueued) = (1001, 1002, 1003)
    let serverUnreadIDs: Set = [queuedRead, queuedUnread, readNotQueued]
    let entries = try serverUnreadIDs.map { try FeedbinFixtures.entry(id: $0) }
    _ = try await writer.persistEntries(entries, unreadIDs: serverUnreadIDs)
    try await writer.markEntriesRead(feedbinEntryIDs: [queuedRead, readNotQueued])

    let flips = try await writer.updateReadState(
      unreadIDs: serverUnreadIDs, queuedReadIDs: [queuedRead, queuedUnread], queuedUnreadIDs: [], heldIDs: [])

    #expect(flips == 2)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: queuedRead)?.isRead == true)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: queuedUnread)?.isRead == true)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: readNotQueued)?.isRead == false)
  }

  @Test
  func updateReadStateKeepsQueuedUnreadIDsUnread() async throws {
    let writer = try await makeWriter()
    try await seedFeed(writer)
    let (queuedUnread, serverRead) = (1001, 1002)
    let entries = try [queuedUnread, serverRead].map { try FeedbinFixtures.entry(id: $0) }
    _ = try await writer.persistEntries(entries, unreadIDs: [])

    let flips = try await writer.updateReadState(unreadIDs: [], queuedReadIDs: [], queuedUnreadIDs: [queuedUnread], heldIDs: [])

    #expect(flips == 1)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: queuedUnread)?.isRead == false)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: serverRead)?.isRead == true)
  }

  @Test
  func updateReadStateKeepsTheStoredStateOfHeldIDs() async throws {
    let writer = try await makeWriter()
    try await seedFeed(writer)
    let (heldUnread, heldRead, notHeld) = (1001, 1002, 1003)
    let entries = try [heldUnread, heldRead, notHeld].map { try FeedbinFixtures.entry(id: $0) }
    _ = try await writer.persistEntries(entries, unreadIDs: [heldUnread, notHeld])
    try await writer.markEntriesRead(feedbinEntryIDs: [heldRead])

    let flips = try await writer.updateReadState(
      unreadIDs: [heldRead], queuedReadIDs: [heldUnread], queuedUnreadIDs: [], heldIDs: [heldUnread, heldRead])

    #expect(flips == 1)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: heldUnread)?.isRead == false)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: heldRead)?.isRead == true)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: notHeld)?.isRead == true)
  }

  // MARK: - markEntriesUnread

  @Test
  func markEntriesUnreadWritesOnlyTheGivenIDs() async throws {
    let writer = try await makeWriter()
    try await seedFeed(writer)
    let entries = try [1001, 1002].map { try FeedbinFixtures.entry(id: $0) }
    _ = try await writer.persistEntries(entries, unreadIDs: [])

    try await writer.markEntriesUnread(feedbinEntryIDs: [1001])

    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 1001)?.isRead == false)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 1002)?.isRead == true)
  }

  // MARK: - fetchUnreadEntryIDs

  @Test
  func fetchUnreadEntryIDsReturnsOnlyUnreadCategoryEntries() async throws {
    let writer = try await makeWriter()
    try await seedFeed(writer)

    let entry1 = try FeedbinFixtures.entry(id: 2001, title: "Tech 1")
    let entry2 = try FeedbinFixtures.entry(id: 2002, title: "Tech 2")
    let entry3 = try FeedbinFixtures.entry(id: 2003, title: "World 1")
    _ = try await writer.persistEntries([entry1, entry2, entry3], unreadIDs: Set([2001, 2002, 2003]))

    try await writer.addCategory(
      label: "technology", displayName: "Technology",
      description: "Tech news", sortOrder: 0)
    try await writer.addCategory(
      label: "world_news", displayName: "World News",
      description: "World news", sortOrder: 1)

    for (id, cat) in [(2001, "technology"), (2002, "technology"), (2003, "world_news")] {
      let result = ClassificationResult(
        entryID: id, categoryLabel: cat)
      try await writer.applyClassification(entryID: id, result: result)
    }

    let technologyIDs = try await writer.fetchUnreadEntryIDs(in: .category("technology"), cutoffDate: .distantPast)
    #expect(technologyIDs == [2001, 2002])

    try await writer.markEntriesRead(feedbinEntryIDs: technologyIDs)
    #expect(try await writer.fetchUnreadEntryIDs(in: .category("technology"), cutoffDate: .distantPast).isEmpty)
    #expect(try await writer.fetchUnreadEntryIDs(in: .category("world_news"), cutoffDate: .distantPast) == [2003])
  }

  /// The All Articles scope also returns an article that has no category yet.
  @Test
  func fetchUnreadEntryIDsForAllArticlesIncludesUnassignedEntries() async throws {
    let writer = try await makeWriter()
    try await writer.syncFeeds([FeedbinFixtures.subscription()])
    let entries = try [2101, 2102, 2103].map { try FeedbinFixtures.entry(id: $0) }
    _ = try await writer.persistEntries(entries, unreadIDs: [2101, 2102])
    try await writer.addCategory(label: "technology", displayName: "Technology", description: "Tech", sortOrder: 0)
    try await writer.applyClassification(entryID: 2101, result: .init(entryID: 2101, categoryLabel: "technology"))

    #expect(try await writer.fetchUnreadEntryIDs(in: .all, cutoffDate: .distantPast) == [2101, 2102])
  }

  @Test
  func fetchUnreadEntryIDsWithNoUnreadReturnsEmpty() async throws {
    let writer = try await makeWriter()
    let result = try await writer.fetchUnreadEntryIDs(in: .category("technology"), cutoffDate: .distantPast)
    #expect(result.isEmpty)
  }

  // MARK: - fetchEntrySections (pinned selection retention)

  /// Helper: seed a feed, two classified entries in `technology`, and mark
  /// `readEntryID` as read. Returns the writer ready for fetch assertions.
  private func seedPinTestData(readEntryID: Int) async throws -> DataWriter {
    let writer = try await makeWriter()
    try await seedFeed(writer)

    let unreadEntry = try FeedbinFixtures.entry(id: 3001, title: "Unread Tech")
    let readEntry = try FeedbinFixtures.entry(id: readEntryID, title: "Read Tech")
    _ = try await writer.persistEntries(
      [unreadEntry, readEntry], unreadIDs: Set([3001, readEntryID]))

    try await writer.addCategory(
      label: "technology", displayName: "Technology",
      description: "Tech news", sortOrder: 0)
    for id in [3001, readEntryID] {
      let result = ClassificationResult(
        entryID: id, categoryLabel: "technology")
      try await writer.applyClassification(entryID: id, result: result)
    }

    // Flip readEntryID to read — mirrors a cross-device sync mark.
    try await writer.markEntriesRead(feedbinEntryIDs: Set([readEntryID]))
    return writer
  }

  @Test
  func fetchEntrySectionsExcludesReadEntryWithoutPin() async throws {
    let writer = try await seedPinTestData(readEntryID: 3002)
    let reader = await DataWriterTestSupport.makeReader(sharing: writer)

    let result = try await reader.fetchEntrySections(
      scope: .category("technology"), showRead: false,
      cutoffDate: .distantPast, pinnedFeedbinEntryID: nil, window: .firstPage(limit: 10_000))

    let ids = result.allEntryIDs
    #expect(ids.count == 1)
    // Only the unread entry should appear when no pin is set.
    let unreadSnapshot = try await writer.fetchEntrySnapshot(feedbinEntryID: 3001)
    #expect(ids.first == unreadSnapshot?.persistentModelID)
  }

  @Test
  func fetchEntrySectionsRetainsPinnedReadEntry() async throws {
    let writer = try await seedPinTestData(readEntryID: 3002)
    let reader = await DataWriterTestSupport.makeReader(sharing: writer)

    let result = try await reader.fetchEntrySections(
      scope: .category("technology"), showRead: false,
      cutoffDate: .distantPast, pinnedFeedbinEntryID: 3002, window: .firstPage(limit: 10_000))

    let ids = result.allEntryIDs
    // Both the unread row and the pinned read row should appear.
    #expect(ids.count == 2)
    let readSnapshot = try await writer.fetchEntrySnapshot(feedbinEntryID: 3002)
    #expect(ids.contains(where: { $0 == readSnapshot?.persistentModelID }))
  }

  @Test
  func fetchEntrySectionsPinSentinelDoesNotMatchPositiveIDs() async throws {
    // Pinning with `nil` (translated internally to sentinel 0) must not retain
    // any read row — verifies the sentinel doesn't accidentally match valid IDs.
    let writer = try await seedPinTestData(readEntryID: 3002)
    let reader = await DataWriterTestSupport.makeReader(sharing: writer)

    let result = try await reader.fetchEntrySections(
      scope: .category("technology"), showRead: false,
      cutoffDate: .distantPast, window: .firstPage(limit: 10_000))

    let ids = result.allEntryIDs
    #expect(ids.count == 1)
  }

  /// The reader must return the flat ID sequence in section order. Order
  /// matters: the view requests the next page when the selection reaches the
  /// last ID, so a reorder requests it at the wrong row.
  @Test
  func fetchEntrySectionsAllEntryIDsMatchSectionsFlatMap() async throws {
    let writer = try await seedPinTestData(readEntryID: 3002)
    let reader = await DataWriterTestSupport.makeReader(sharing: writer)

    let result = try await reader.fetchEntrySections(
      scope: .category("technology"), showRead: false,
      cutoffDate: .distantPast, pinnedFeedbinEntryID: 3002, window: .firstPage(limit: 10_000))

    #expect(result.allEntryIDs == result.sections.flatMap(\.rows).map(\.persistentID))
  }
}
