import Foundation
import SwiftData
import Testing

@testable import Feeder

/// Keyset paging integration pins: pages tile exactly through an
/// equal-timestamp run, an insert above the cursor never shifts a page seam,
/// the cursor row leaving the filter never skips rows, `hasMore` is exact at a
/// page boundary, pin coverage grows the first page to the pinned row's
/// position, and the Read filter returns only read rows plus the pinned row.
/// The refresh pins hold the trust condition behind refresh
/// suppression: every write that changes the visible window must show in the
/// fetches that the view consumes. It runs the production writer and reader on
/// one shared in-memory container; the serial unit-target run caps coordinator
/// pressure (`STACK.md § 14`), because `.serialized` orders tests within the
/// suite only.
@Suite("DataReader keyset paging", .serialized)
struct DataReaderPagingTests {
  /// Base instant for generated `published` timestamps — matches the
  /// fixture-default era so the ISO strings decode through the production
  /// Feedbin decoder.
  private static let base = Date(timeIntervalSince1970: 1_750_000_000)

  private static func publishedString(secondsBeforeBase seconds: Int) -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSSSS'Z'"
    formatter.timeZone = TimeZone(identifier: "UTC")
    formatter.locale = Locale(identifier: "en_US_POSIX")
    return formatter.string(from: base.addingTimeInterval(-Double(seconds)))
  }

  /// One seeded row: `id`, seconds before the base instant (bigger = older),
  /// read state, and category. A nil category leaves the row unassigned. The
  /// fetches read the `tech` category unless a test names another scope.
  private struct RowSpec {
    let id: Int
    let age: Int
    let read: Bool
    let category: String?

    init(id: Int, age: Int, read: Bool = false, category: String? = "tech") {
      self.id = id
      self.age = age
      self.read = read
      self.category = category
    }
  }

  /// Seed a feed, the `tech` and `other` categories, and the given rows through
  /// the production write path (`persistEntries` + `applyClassification`), each
  /// row in the category of its spec, then return the writer + reader pair.
  private func makeSeededPair(_ specs: [RowSpec]) async throws -> (DataWriter, DataReader) {
    let (writer, reader) = try await DataWriterTestSupport.makeWriterAndReader()
    try await writer.syncFeeds([FeedbinFixtures.subscription()])
    try await writer.addCategory(
      label: "tech", displayName: "Tech", description: "Tech news", sortOrder: 0)
    try await writer.addCategory(
      label: "other", displayName: "Other", description: "Everything else", sortOrder: 1)
    let entries = try specs.map { spec in
      try FeedbinFixtures.entry(
        id: spec.id, title: "Story \(spec.id)",
        published: Self.publishedString(secondsBeforeBase: spec.age))
    }
    let unreadIDs = Set(specs.filter { !$0.read }.map(\.id))
    _ = try await writer.persistEntries(entries, unreadIDs: unreadIDs)
    for spec in specs {
      guard let category = spec.category else { continue }
      try await writer.applyClassification(
        entryID: spec.id,
        result: ClassificationResult(entryID: spec.id, categoryLabel: category))
    }
    return (writer, reader)
  }

  private func fetch(
    _ reader: DataReader, window: EntryListWindow, pinned: Int? = nil, showRead: Bool = false,
    scope: EntryScope = .category("tech")
  ) async throws -> EntryListFetchResult {
    try await reader.fetchEntrySections(
      scope: scope, showRead: showRead,
      cutoffDate: .distantPast, pinnedFeedbinEntryID: pinned, window: window)
  }

  private func cursor(_ result: EntryListFetchResult) throws -> EntryListCursor {
    try #require(entryListCursor(of: result.sections))
  }

  private func rowIDs(_ result: EntryListFetchResult) -> [Int] {
    result.sections.flatMap(\.rows).map(\.feedbinEntryID)
  }

  // MARK: - Tiling

  /// Pages must tile the canonical order exactly — including through a run of
  /// EQUAL `publishedAt` values straddling a page boundary, where only the
  /// `feedbinEntryID` tiebreak orders the seam.
  @Test
  func keysetPagesTileExactly() async throws {
    // 25 rows; ids 1008–1012 share ONE timestamp and straddle the first page
    // boundary at K=10 (they sort 1012, 1011, 1010, 1009, 1008 by the id
    // tiebreak, positions 8–12).
    let specs = (1...25).map { index in
      RowSpec(id: 1000 + index, age: (8...12).contains(index) ? 600 : index * 60)
    }
    let (_, reader) = try await makeSeededPair(specs)

    let unbounded = try await fetch(reader, window: .firstPage(limit: 1000))
    let page1 = try await fetch(reader, window: .firstPage(limit: 10))
    let page2 = try await fetch(reader, window: .after(cursor(page1), limit: 10))
    let page3 = try await fetch(reader, window: .after(cursor(page2), limit: 10))

    #expect(page1.allEntryIDs.count == 10)
    #expect(page2.allEntryIDs.count == 10)
    #expect(page3.allEntryIDs.count == 5)
    #expect(
      page1.allEntryIDs + page2.allEntryIDs + page3.allEntryIDs == unbounded.allEntryIDs)
    #expect(page1.hasMore && page2.hasMore && !page3.hasMore)
    #expect(!unbounded.hasMore)
  }

  /// The All Articles scope tiles every row, assigned or not, in canonical
  /// order through an equal-timestamp run. The pin grows the first page to an
  /// unassigned read row, and an `atOrAbove` refresh keeps `hasMore` exact.
  @Test
  func allArticlesPagesTileAcrossCategoriesAndUnassignedRows() async throws {
    let categories: [String?] = ["tech", "other", nil]
    var specs = (1...24).map { index in
      RowSpec(
        id: 1000 + index, age: (8...12).contains(index) ? 600 : index * 60,
        category: categories[index % categories.count])
    }
    let pinnedID = 3001
    specs.append(RowSpec(id: pinnedID, age: 20 * 60 + 30, read: true, category: nil))
    let (_, reader) = try await makeSeededPair(specs)

    let unbounded = try await fetch(reader, window: .firstPage(limit: 1000), scope: .all)
    let page1 = try await fetch(reader, window: .firstPage(limit: 10), scope: .all)
    let page2 = try await fetch(reader, window: .after(cursor(page1), limit: 10), scope: .all)
    let page3 = try await fetch(reader, window: .after(cursor(page2), limit: 10), scope: .all)
    #expect(unbounded.allEntryIDs.count == 24)
    #expect(page1.allEntryIDs + page2.allEntryIDs + page3.allEntryIDs == unbounded.allEntryIDs)
    #expect(page1.hasMore && page2.hasMore && !page3.hasMore)
    #expect(rowIDs(unbounded) == specs.filter { !$0.read }.sorted { ($0.age, -$0.id) < ($1.age, -$1.id) }.map(\.id))

    let pinned = try await fetch(reader, window: .firstPage(limit: 10), pinned: pinnedID, scope: .all)
    #expect(rowIDs(pinned).last == pinnedID)
    #expect(pinned.allEntryIDs.count == 21)
    let refresh = try await fetch(reader, window: .atOrAbove(cursor(page1)), scope: .all)
    #expect(refresh.allEntryIDs == page1.allEntryIDs)
    #expect(refresh.hasMore)
  }

  /// A sync page landing NEWER rows must not shift an existing page seam:
  /// `after(C)` still returns exactly the rows below C, and the whole-window
  /// An `atOrAbove` refresh returns the inserts and the loaded window with no
  /// duplicate and no skip.
  @Test
  func insertAboveDoesNotShiftPages() async throws {
    let specs = (1...15).map { RowSpec(id: 1000 + $0, age: $0 * 60) }
    let (writer, reader) = try await makeSeededPair(specs)
    let page1 = try await fetch(reader, window: .firstPage(limit: 10))
    let seam = try cursor(page1)
    let belowBefore = try await fetch(reader, window: .after(seam, limit: 10))

    // Five NEWER rows land above everything (negative age = after base).
    let inserts = (1...5).map { RowSpec(id: 2000 + $0, age: -$0 * 60) }
    let insertEntries = try inserts.map { spec in
      try FeedbinFixtures.entry(
        id: spec.id, title: "Story \(spec.id)",
        published: Self.publishedString(secondsBeforeBase: spec.age))
    }
    _ = try await writer.persistEntries(insertEntries, unreadIDs: Set(inserts.map(\.id)))
    for spec in inserts {
      try await writer.applyClassification(
        entryID: spec.id,
        result: ClassificationResult(entryID: spec.id, categoryLabel: "tech"))
    }

    let belowAfter = try await fetch(reader, window: .after(seam, limit: 10))
    let refreshed = try await fetch(reader, window: .atOrAbove(seam))

    #expect(rowIDs(belowAfter) == rowIDs(belowBefore))
    #expect(rowIDs(refreshed) == [2005, 2004, 2003, 2002, 2001] + rowIDs(page1))
    #expect(refreshed.hasMore)
  }

  /// The cursor row leaving the unread filter (mark-read) must not skip or
  /// duplicate rows below the seam — the `after` clause orders on the
  /// immutable `(publishedAt, feedbinEntryID)` key, not on row membership.
  @Test
  func cursorRowFlipsReadStillTiles() async throws {
    let specs = (1...15).map { RowSpec(id: 1000 + $0, age: $0 * 60) }
    let (writer, reader) = try await makeSeededPair(specs)
    let page1 = try await fetch(reader, window: .firstPage(limit: 10))
    let seam = try cursor(page1)
    let belowBefore = try await fetch(reader, window: .after(seam, limit: 10))

    try await writer.markEntriesRead(feedbinEntryIDs: [seam.feedbinEntryID])

    let belowAfter = try await fetch(reader, window: .after(seam, limit: 10))
    #expect(rowIDs(belowAfter) == rowIDs(belowBefore))
    // The whole-window refresh drops the flipped row in place (9 rows) —
    // membership changed, the seam did not.
    let refreshed = try await fetch(reader, window: .atOrAbove(seam))
    #expect(rowIDs(refreshed) == Array(rowIDs(page1).dropLast()))
  }

  // MARK: - hasMore exactness

  @Test
  func hasMoreIsExactAtThePageBoundary() async throws {
    // Exactly K rows → no false positive.
    let (_, readerAtK) = try await makeSeededPair(
      (1...10).map { RowSpec(id: 1000 + $0, age: $0 * 60) })
    let exactlyFull = try await fetch(readerAtK, window: .firstPage(limit: 10))
    #expect(exactlyFull.allEntryIDs.count == 10)
    #expect(!exactlyFull.hasMore)

    // K+1 rows → true, and the follow-up page is the single remaining row.
    let (_, readerPastK) = try await makeSeededPair(
      (1...11).map { RowSpec(id: 1000 + $0, age: $0 * 60) })
    let full = try await fetch(readerPastK, window: .firstPage(limit: 10))
    #expect(full.allEntryIDs.count == 10)
    #expect(full.hasMore)
    let lastPage = try await fetch(readerPastK, window: .after(cursor(full), limit: 10))
    #expect(lastPage.allEntryIDs.count == 1)
    #expect(!lastPage.hasMore)
  }

  // MARK: - Refresh trust

  /// Reclassification lands an older row below the loaded window's cursor. The
  /// whole-window refresh returns identical sections and flips `hasMore`, which
  /// re-arms the append trigger, so "the row must appear" holds as "the row
  /// becomes reachable". The view consumes that flag through its own guard
  /// branch for a sections-unchanged result.
  @Test
  func reclassificationBelowCursorFlipsOnlyHasMore() async throws {
    var specs = (1...5).map { RowSpec(id: 1000 + $0, age: $0 * 60) }
    let olderID = 2001
    specs.append(RowSpec(id: olderID, age: 600, category: "other"))
    let (writer, reader) = try await makeSeededPair(specs)

    let window = try await fetch(reader, window: .firstPage(limit: 10))
    #expect(window.allEntryIDs.count == 5)
    #expect(!window.hasMore)
    let cursor = try #require(entryListCursor(of: window.sections))

    // The reclassification write: the older row moves INTO the visible axis,
    // strictly below the loaded window's bottom edge. A result applies only
    // to a pending entry, so the reset comes first.
    try await writer.resetClassification()
    try await writer.applyClassification(
      entryID: olderID,
      result: ClassificationResult(entryID: olderID, categoryLabel: "tech"))

    let refreshed = try await fetch(reader, window: .atOrAbove(cursor))
    #expect(refreshed.sections == window.sections)
    #expect(refreshed.hasMore)

    // Reachability: the re-armed append path returns the reclassified row.
    let nextPage = try await fetch(reader, window: .after(cursor, limit: 10))
    #expect(nextPage.sections.flatMap(\.rows).map(\.feedbinEntryID) == [olderID])
  }

  /// An empty visible category that gains its first row must surface it
  /// without user action. The view's refresh path fetches a first page when
  /// the window has no cursor; this pins the data shape that path consumes —
  /// empty before the write, one row after.
  @Test
  func emptyCategoryGainsItsFirstRow() async throws {
    let (writer, reader) = try await makeSeededPair(
      [RowSpec(id: 3001, age: 60, category: "other")])

    let empty = try await fetch(reader, window: .firstPage(limit: 10))
    #expect(empty.sections.isEmpty)
    #expect(!empty.hasMore)
    #expect(entryListCursor(of: empty.sections) == nil)

    // A result applies only to a pending entry, so the reset comes first.
    try await writer.resetClassification()
    try await writer.applyClassification(
      entryID: 3001,
      result: ClassificationResult(entryID: 3001, categoryLabel: "tech"))

    let firstPage = try await fetch(reader, window: .firstPage(limit: 10))
    #expect(firstPage.sections.flatMap(\.rows).map(\.feedbinEntryID) == [3001])
    #expect(!firstPage.hasMore)
  }

  // MARK: - Pin coverage

  /// A pinned (selected) row deeper than the first page grows the page to the
  /// pin's sort position, so the selection never points outside the loaded
  /// window.
  @Test
  func pinCoverageGrowsFirstPageToThePinnedRow() async throws {
    // 30 unread rows one minute apart; one READ row pinned between ages 24
    // and 25 → sort position 25 among the eligible (unread OR pinned) set.
    var specs = (1...30).map { RowSpec(id: 1000 + $0, age: $0 * 60) }
    let pinnedID = 3001
    specs.append(RowSpec(id: pinnedID, age: 24 * 60 + 30, read: true))
    let (_, reader) = try await makeSeededPair(specs)

    let result = try await fetch(reader, window: .firstPage(limit: 10), pinned: pinnedID)

    #expect(result.allEntryIDs.count == 25)
    #expect(rowIDs(result).contains(pinnedID))
    #expect(rowIDs(result).last == pinnedID)
    #expect(result.hasMore)
  }

  // MARK: - Read filter

  @Test
  func readFilterReturnsOnlyReadRowsPlusThePinnedRow() async throws {
    let pinnedID = 4004
    let specs = [
      RowSpec(id: 4001, age: 60, read: true),
      RowSpec(id: 4002, age: 120),
      RowSpec(id: 4003, age: 180, read: true),
      RowSpec(id: pinnedID, age: 240),
      RowSpec(id: 4005, age: 300, read: true),
      RowSpec(id: 4006, age: 360),
      RowSpec(id: 4007, age: 420, read: true),
    ]
    let (_, reader) = try await makeSeededPair(specs)

    let result = try await fetch(reader, window: .firstPage(limit: 10), pinned: pinnedID, showRead: true)

    #expect(rowIDs(result) == [4001, 4003, pinnedID, 4005, 4007])
    #expect(!result.hasMore)
  }

  // MARK: - Interleaved refresh and append

  /// The window that a view holds after a first page and one append.
  @MainActor
  private func appended(_ firstPage: EntryListFetchResult, _ page: EntryListFetchResult) -> EntryListFetchResult {
    firstPage.appending(page)
  }

  /// An append lands while a refresh fetch runs. The refresh result is older
  /// than the window, so it is retried from the new cursor. The retry keeps
  /// the appended tail, shows a newer row on top, and holds no duplicate.
  @Test
  func refreshThatAnAppendOvertookIsRetriedAndKeepsTheTail() async throws {
    let specs = (1...6).map { RowSpec(id: 1000 + $0, age: $0 * 60) }
    let (writer, reader) = try await makeSeededPair(specs)
    let firstPage = try await fetch(reader, window: .firstPage(limit: 3))
    let refreshStart = try cursor(firstPage)
    let staleRefresh = try await fetch(reader, window: .atOrAbove(refreshStart))
    let window = await appended(firstPage, try await fetch(reader, window: .after(refreshStart, limit: 3)))

    #expect(
      windowRefreshDecision(
        fetchStart: refreshStart, current: entryListCursor(of: window.sections),
        window: .atOrAbove(refreshStart), result: staleRefresh) == .retry)

    let newer = try FeedbinFixtures.entry(id: 2001, published: Self.publishedString(secondsBeforeBase: 0))
    _ = try await writer.persistEntries([newer], unreadIDs: [2001])
    try await writer.applyClassification(
      entryID: 2001, result: ClassificationResult(entryID: 2001, categoryLabel: "tech"))
    let retryStart = try cursor(window)
    let retried = try await fetch(reader, window: .atOrAbove(retryStart))

    #expect(
      windowRefreshDecision(
        fetchStart: retryStart, current: entryListCursor(of: window.sections),
        window: .atOrAbove(retryStart), result: retried) == .apply)
    #expect(rowIDs(retried) == [2001, 1001, 1002, 1003, 1004, 1005, 1006])
    #expect(Set(rowIDs(retried)).count == rowIDs(retried).count)
  }

  /// A refresh lands while an append fetch runs and moves the window end, here
  /// because the last row was read in the unread filter. The append page is
  /// discarded instead of glued onto the new window.
  @Test
  func appendThatARefreshOvertookIsDiscarded() async throws {
    let specs = (1...6).map { RowSpec(id: 1000 + $0, age: $0 * 60) }
    let (writer, reader) = try await makeSeededPair(specs)
    let firstPage = try await fetch(reader, window: .firstPage(limit: 3))
    let appendStart = try cursor(firstPage)
    let page = try await fetch(reader, window: .after(appendStart, limit: 3))

    try await writer.markEntriesRead(feedbinEntryIDs: [1003])
    let refreshed = try await fetch(reader, window: .atOrAbove(appendStart))

    #expect(rowIDs(refreshed) == [1001, 1002])
    #expect(!appendPageApplies(fetchStart: appendStart, current: entryListCursor(of: refreshed.sections)))
    #expect(appendPageApplies(fetchStart: appendStart, current: entryListCursor(of: firstPage.sections)))
    #expect(rowIDs(page) == [1004, 1005, 1006])
  }

  /// Every loaded row left the filter during the refresh: the decision is one
  /// first-page fetch, not an empty window.
  @Test
  func refreshWithNoRowLeftFallsBackToTheFirstPage() async throws {
    let specs = (1...4).map { RowSpec(id: 1000 + $0, age: $0 * 60) }
    let (writer, reader) = try await makeSeededPair(specs)
    let firstPage = try await fetch(reader, window: .firstPage(limit: 2))
    let start = try cursor(firstPage)

    try await writer.markEntriesRead(feedbinEntryIDs: [1001, 1002])
    let refreshed = try await fetch(reader, window: .atOrAbove(start))

    #expect(
      windowRefreshDecision(
        fetchStart: start, current: start, window: .atOrAbove(start), result: refreshed) == .firstPage)
  }
}
