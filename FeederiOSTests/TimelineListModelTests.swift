import Foundation
import SwiftData
import Testing
import UIKit

@testable import Feeder

/// Pins the loaded window of the iPhone article list: the canonical order,
/// the keyset pages, the refresh of the window, and the read filter. The
/// production writer and reader run on one in-memory container
/// (`STACK.md § 13`).
@MainActor
@Suite("Timeline list model", .serialized)
struct TimelineListModelTests {
  private static let base = Date(timeIntervalSince1970: 1_750_000_000)

  /// A larger `id` is newer, so the canonical order is descending `id`.
  private static func published(_ id: Int) -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSSSS'Z'"
    formatter.timeZone = TimeZone(identifier: "UTC")
    formatter.locale = Locale(identifier: "en_US_POSIX")
    return formatter.string(from: base.addingTimeInterval(Double(id) * 60))
  }

  private func seed(_ ids: ClosedRange<Int>, readIDs: Set<Int> = []) async throws -> (DataWriter, DataReader) {
    let (writer, reader) = try await DataWriterTestSupport.makeWriterAndReader()
    try await writer.syncFeeds([FeedbinFixtures.subscription()])
    try await persist(ids, readIDs: readIDs, in: writer)
    return (writer, reader)
  }

  private func persist(_ ids: ClosedRange<Int>, readIDs: Set<Int> = [], in writer: DataWriter) async throws {
    let entries = try ids.map {
      try FeedbinFixtures.entry(id: $0, title: "Story \($0)", published: Self.published($0))
    }
    _ = try await writer.persistEntries(entries, unreadIDs: Set(ids).subtracting(readIDs))
  }

  private func query(
    showRead: Bool = false, accountDataVersion: Int = 0, search: ArticleSearchTerm? = nil
  ) -> TimelineQuery {
    TimelineQuery(
      scope: .all, showRead: showRead, cutoffDate: .distantPast, accountDataVersion: accountDataVersion, search: search)
  }

  private func ids(_ model: TimelineListModel) -> [Int] {
    model.sections.flatMap(\.rows).map(\.feedbinEntryID)
  }

  @Test("The first page shows the newest rows in canonical order")
  func firstPageIsCanonical() async throws {
    let (_, reader) = try await seed(1...5)
    let model = TimelineListModel(reader: reader)

    await model.show(query(), refreshVersion: 0)

    #expect(model.phase == .resolved)
    #expect(ids(model) == [5, 4, 3, 2, 1])
    #expect(model.renderedUnreadIDs == [1, 2, 3, 4, 5])
    #expect(!model.hasMore)
    #expect(model.appendTriggerID == nil)
  }

  @Test("An empty list resolves with no rows")
  func emptyListResolves() async throws {
    let (_, reader) = try await DataWriterTestSupport.makeWriterAndReader()
    let model = TimelineListModel(reader: reader)

    await model.show(query(), refreshVersion: 0)

    #expect(model.phase == .resolved)
    #expect(model.sections.isEmpty)
  }

  @Test("Pages tile the canonical order with no gap and no duplicate")
  func pagesTile() async throws {
    let count = TimelineListModel.pageSize + 30
    let (_, reader) = try await seed(1...count)
    let model = TimelineListModel(reader: reader)

    await model.show(query(), refreshVersion: 0)
    #expect(model.hasMore)
    #expect(ids(model).count == TimelineListModel.pageSize)
    #expect(model.appendTriggerID != nil)

    await model.appendNextPage()

    #expect(ids(model) == Array((1...count).reversed()))
    #expect(!model.hasMore)
    #expect(model.appendTriggerID == nil)
  }

  /// Feeds 100, 200, and 300 have an icon each. Feed 400 has no icon.
  private func seedIconFeeds(_ writer: DataWriter) async throws {
    try await writer.syncFeeds([
      FeedbinFixtures.subscription(id: 1, feedId: 100, siteUrl: "https://example.com"),
      FeedbinFixtures.subscription(
        id: 2, feedId: 200, feedUrl: "https://example.org/feed.xml", siteUrl: "https://example.org"),
      FeedbinFixtures.subscription(
        id: 3, feedId: 300, feedUrl: "https://example.net/feed.xml", siteUrl: "https://example.net"),
      FeedbinFixtures.subscription(
        id: 4, feedId: 400, feedUrl: "https://example.io/feed.xml", siteUrl: "https://example.io"),
    ])
    let png = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).pngData { context in
      context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
    }
    let hosts = ["example.com", "example.org", "example.net"]
    try await writer.syncIcons(
      hosts.map { FeedbinIcon(host: $0, url: "https://\($0)/icon.png") },
      prefetchedData: Dictionary(uniqueKeysWithValues: hosts.map { ("https://\($0)/icon.png", png) }))
  }

  private func persistEntry(_ id: Int, feedID: Int, in writer: DataWriter) async throws {
    _ = try await writer.persistEntries(
      [try FeedbinFixtures.entry(id: id, feedId: feedID, title: "Story \(id)", published: Self.published(id))],
      unreadIDs: [id])
  }

  @Test("The favicon warm gets only the feeds that no earlier result handed over")
  func faviconWarmGetsOnlyNewFeeds() async throws {
    let pageSize = TimelineListModel.pageSize
    let count = 2 * pageSize + 30
    let (writer, reader) = try await DataWriterTestSupport.makeWriterAndReader()
    try await seedIconFeeds(writer)
    // Page 1 (newest): feeds 100 and 300. Page 2: feed 100. Page 3: 100 and 200.
    let entries = try (1...count).map { id in
      let other = id <= 30 ? 200 : (id > count - pageSize ? 300 : 100)
      let feedID = id.isMultiple(of: 2) ? 100 : other
      return try FeedbinFixtures.entry(id: id, feedId: feedID, title: "Story \(id)", published: Self.published(id))
    }
    _ = try await writer.persistEntries(entries, unreadIDs: Set(1...count))
    let model = TimelineListModel(reader: reader)
    let faviconStore = FaviconStore()

    await model.show(query(), refreshVersion: 0)
    #expect(model.unwarmedFeedIDs == [100, 300])
    await model.warmFavicons(into: faviconStore)
    #expect(model.unwarmedFeedIDs.isEmpty)
    #expect(faviconStore.image(for: 300) != nil)

    await model.appendNextPage()
    #expect(model.unwarmedFeedIDs.isEmpty)
    await model.appendNextPage()
    #expect(ids(model).count == count)
    #expect(model.unwarmedFeedIDs == [200])
    await model.warmFavicons(into: faviconStore)
    #expect(faviconStore.image(for: 200) != nil)
    let version = model.faviconWarmVersion

    try await persistEntry(count + 1, feedID: 300, in: writer)
    await model.refresh(version: 1)
    #expect(ids(model).count == count + 1)
    #expect(model.unwarmedFeedIDs.isEmpty)
    #expect(model.faviconWarmVersion == version)

    try await persistEntry(count + 2, feedID: 400, in: writer)
    await model.refresh(version: 2)
    #expect(ids(model).count == count + 2)
    #expect(model.unwarmedFeedIDs == [400])
    #expect(model.faviconWarmVersion == version + 1)
  }

  /// A second version change before the first warm starts would cancel that
  /// warm.
  @Test("Feeds that wait for a warm do not change the warm version")
  func queuedFeedsKeepTheWarmVersion() async throws {
    let count = TimelineListModel.pageSize + 30
    let (writer, reader) = try await DataWriterTestSupport.makeWriterAndReader()
    try await seedIconFeeds(writer)
    // Page 1: feed 100. Page 2: feed 200.
    let entries = try (1...count).map { id in
      try FeedbinFixtures.entry(
        id: id, feedId: id <= 30 ? 200 : 100, title: "Story \(id)", published: Self.published(id))
    }
    _ = try await writer.persistEntries(entries, unreadIDs: Set(1...count))
    let model = TimelineListModel(reader: reader)

    await model.show(query(), refreshVersion: 0)
    let version = model.faviconWarmVersion
    #expect(model.unwarmedFeedIDs == [100])

    await model.appendNextPage()
    #expect(model.unwarmedFeedIDs == [100, 200])
    #expect(model.faviconWarmVersion == version)
  }

  /// The user opens an article during the warm, and goes back to the list.
  /// The cancel comes before the store read; a cancel during the read takes
  /// the same branch of the model.
  @Test("A cancelled favicon warm keeps its feeds pending for the next run")
  func cancelledFaviconWarmKeepsItsFeedsPending() async throws {
    let (writer, reader) = try await DataWriterTestSupport.makeWriterAndReader()
    try await seedIconFeeds(writer)
    try await persistEntry(1, feedID: 200, in: writer)
    let model = TimelineListModel(reader: reader)
    let faviconStore = FaviconStore()
    await model.show(query(), refreshVersion: 0)

    let warm = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      await model.warmFavicons(into: faviconStore)
    }
    await warm.value
    #expect(faviconStore.image(for: 200) == nil)
    #expect(model.unwarmedFeedIDs == [200])

    await model.warmFavicons(into: faviconStore)
    #expect(faviconStore.image(for: 200) != nil)
    #expect(model.unwarmedFeedIDs.isEmpty)
  }

  @Test("A run after a successful favicon warm has nothing to load")
  func successfulFaviconWarmLeavesNothingPending() async throws {
    let (writer, reader) = try await DataWriterTestSupport.makeWriterAndReader()
    try await seedIconFeeds(writer)
    try await persistEntry(1, feedID: 200, in: writer)
    let model = TimelineListModel(reader: reader)
    let faviconStore = FaviconStore()
    await model.show(query(), refreshVersion: 0)
    await model.warmFavicons(into: faviconStore)
    #expect(faviconStore.image(for: 200) != nil)
    #expect(model.unwarmedFeedIDs.isEmpty)
    let version = model.faviconWarmVersion

    await model.warmFavicons(into: faviconStore)
    #expect(model.unwarmedFeedIDs.isEmpty)
    #expect(model.faviconWarmVersion == version)
  }

  /// Pending feeds of a cancelled warm must not hold back the warm of a new
  /// feed while the list stays on screen.
  @Test("A new feed after a cancelled favicon warm changes the warm version")
  func newFeedAfterCancelledWarmChangesTheVersion() async throws {
    let (writer, reader) = try await DataWriterTestSupport.makeWriterAndReader()
    try await seedIconFeeds(writer)
    try await persistEntry(1, feedID: 200, in: writer)
    let model = TimelineListModel(reader: reader)
    await model.show(query(), refreshVersion: 0)
    let warm = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      await model.warmFavicons(into: FaviconStore())
    }
    await warm.value
    let version = model.faviconWarmVersion

    try await persistEntry(2, feedID: 300, in: writer)
    await model.refresh(version: 1)
    #expect(model.unwarmedFeedIDs == [200, 300])
    #expect(model.faviconWarmVersion == version + 1)
  }

  /// The list shows again when the user goes back from an article. Without
  /// the keep, the window drops to its first page.
  @Test("Showing the same query again keeps the window and its appended rows")
  func sameQueryKeepsTheWindow() async throws {
    let count = TimelineListModel.pageSize + 30
    let (writer, reader) = try await seed(1...count)
    let model = TimelineListModel(reader: reader)
    await model.show(query(), refreshVersion: 0)
    await model.appendNextPage()

    await model.show(query(), refreshVersion: 0)
    #expect(ids(model) == Array((1...count).reversed()))

    try await persist((count + 1)...(count + 1), in: writer)
    await model.show(query(), refreshVersion: 1)
    #expect(ids(model) == Array((1...(count + 1)).reversed()))
  }

  @Test("A refresh shows new rows above and keeps the appended rows")
  func refreshKeepsTheWindow() async throws {
    let count = TimelineListModel.pageSize + 10
    let (writer, reader) = try await seed(1...count)
    let model = TimelineListModel(reader: reader)
    await model.show(query(), refreshVersion: 0)
    await model.appendNextPage()

    try await persist((count + 1)...(count + 2), in: writer)
    await model.refresh(version: 1)

    #expect(ids(model) == Array((1...(count + 2)).reversed()))
  }

  @Test("A refresh of a version that a fetch covers reads nothing")
  func coveredVersionIsSkipped() async throws {
    let (writer, reader) = try await seed(1...3)
    let model = TimelineListModel(reader: reader)
    await model.show(query(), refreshVersion: 4)

    try await persist(4...4, in: writer)
    await model.refresh(version: 4)
    #expect(ids(model) == [3, 2, 1])

    await model.refresh(version: 5)
    #expect(ids(model) == [4, 3, 2, 1])
  }

  @Test("A read flip that empties the window shows the rows below it")
  func refreshFallsBackToTheFirstPage() async throws {
    let (writer, reader) = try await seed(1...3)
    let model = TimelineListModel(reader: reader)
    await model.show(query(), refreshVersion: 0)

    try await writer.markEntriesRead(feedbinEntryIDs: [1, 2, 3])
    await model.refresh(version: 1)

    #expect(model.phase == .resolved)
    #expect(model.sections.isEmpty)
    #expect(model.renderedUnreadIDs.isEmpty)
  }

  // MARK: - Search

  /// Even IDs are "Apple" stories and odd IDs are "Pear" stories.
  private func persistFruit(_ ids: ClosedRange<Int>, in writer: DataWriter) async throws {
    let entries = try ids.map {
      try FeedbinFixtures.entry(
        id: $0, title: "\($0.isMultiple(of: 2) ? "Apple" : "Pear") story \($0)", published: Self.published($0))
    }
    _ = try await writer.persistEntries(entries, unreadIDs: Set(ids))
  }

  private func searchQuery(_ text: String) throws -> TimelineQuery {
    let term = try #require(ArticleSearchTerm(text))
    return query(search: term)
  }

  /// Without the term in the fetch, the window holds every row.
  @Test("A search narrows the first page, the appended page, and the refresh to the matches in canonical order")
  func searchNarrowsEveryFetch() async throws {
    let (writer, reader) = try await DataWriterTestSupport.makeWriterAndReader()
    try await writer.syncFeeds([FeedbinFixtures.subscription()])
    try await persistFruit(1...250, in: writer)
    let model = TimelineListModel(reader: reader)
    let apple = try searchQuery("apple")
    let matches = Array(stride(from: 250, through: 2, by: -2))

    await model.show(apple, refreshVersion: 0)
    #expect(ids(model) == Array(matches.prefix(TimelineListModel.pageSize)))
    #expect(model.hasMore)
    await model.appendNextPage()
    #expect(ids(model) == matches)

    await model.show(apple, refreshVersion: 0)
    #expect(ids(model) == matches)

    try await persistFruit(251...252, in: writer)
    await model.refresh(version: 1)
    #expect(ids(model) == [252] + matches)
  }

  @Test("A search with no match resolves with no rows and shows the search empty state")
  func searchWithNoMatchIsEmpty() async throws {
    let (_, reader) = try await seed(1...3)
    let model = TimelineListModel(reader: reader)
    let query = try searchQuery("nothing matches this")

    await model.show(query, refreshVersion: 0)

    #expect(model.phase == .resolved)
    #expect(model.sections.isEmpty)
    let state = entryListDisplayState(
      phase: model.phase, hasSections: !model.sections.isEmpty, isAuthFailed: false, isOffline: false)
    let term = try #require(query.search)
    #expect(TimelineUnavailableContent.of(state, search: query.search) == .noSearchMatch(term))
  }

  @Test("A failure outranks the search empty state, and a list with no term shows No Articles")
  func searchEmptyStatePrecedence() throws {
    let term = try #require(ArticleSearchTerm("apple"))

    #expect(TimelineUnavailableContent.of(.offline, search: term) == .offline)
    #expect(TimelineUnavailableContent.of(.authFailed, search: term) == .authFailed)
    #expect(TimelineUnavailableContent.of(.error, search: term) == .error)
    #expect(TimelineUnavailableContent.of(.noArticles, search: nil) == .noArticles)
  }

  @Test("The search field commits a trimmed term, and a blank field ends the search")
  func searchFieldCommitsTheTerm() async throws {
    let (_, reader) = try await seed(1...1)
    let model = TimelineListModel(reader: reader)

    model.searchText = "  apple "
    model.commitSearchText()
    #expect(model.searchTerm?.text == "apple")
    #expect(model.searchText == "  apple ")

    model.searchText = "   "
    model.commitSearchText()
    #expect(model.searchTerm == nil)
  }

  /// A cancel stands for a new keystroke during the pause.
  @Test("The typing pause commits the term, a cancel during the pause commits nothing, and a cleared field commits")
  func typingPauseCommitsTheTerm() async throws {
    let (_, reader) = try await seed(1...1)
    let model = TimelineListModel(reader: reader)

    model.searchText = "apple"
    await model.commitSearchTextAfterPause()
    #expect(model.searchTerm?.text == "apple")

    model.searchText = "pear"
    let interrupted = Task { await model.commitSearchTextAfterPause() }
    interrupted.cancel()
    await interrupted.value
    #expect(model.searchTerm?.text == "apple")

    model.searchText = ""
    await model.commitSearchTextAfterPause()
    #expect(model.searchTerm == nil)
  }

  @Test("The read filter shows only read rows, and the pin keeps the open article")
  func readFilterAndPin() async throws {
    let (_, reader) = try await seed(1...4, readIDs: [2, 4])
    let model = TimelineListModel(reader: reader)

    await model.show(query(showRead: true), refreshVersion: 0)
    #expect(ids(model) == [4, 2])

    model.pinnedFeedbinEntryID = 3
    await model.show(query(showRead: true, accountDataVersion: 1), refreshVersion: 0)
    #expect(ids(model) == [4, 3, 2])
  }
}
