import Foundation
import SwiftData
import Testing
import UIKit

@testable import Feeder

/// Pins the loaded window of the iPhone article list: the canonical order,
/// the keyset pages, the refresh of the window, and the read filter. The
/// production writer and reader run on one in-memory container
/// (`STACK.md § 14`).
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

  private func query(showRead: Bool = false, accountDataVersion: Int = 0) -> TimelineQuery {
    TimelineQuery(scope: .all, showRead: showRead, cutoffDate: .distantPast, accountDataVersion: accountDataVersion)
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

  /// Three feeds with an icon each: feed 100 on example.com, 200 on
  /// example.org, and 300 on example.net.
  private func seedIconFeeds(_ writer: DataWriter) async throws {
    try await writer.syncFeeds([
      FeedbinFixtures.subscription(id: 1, feedId: 100, siteUrl: "https://example.com"),
      FeedbinFixtures.subscription(
        id: 2, feedId: 200, feedUrl: "https://example.org/feed.xml", siteUrl: "https://example.org"),
      FeedbinFixtures.subscription(
        id: 3, feedId: 300, feedUrl: "https://example.net/feed.xml", siteUrl: "https://example.net"),
    ])
    let png = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).pngData { context in
      context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
    }
    let hosts = ["example.com", "example.org", "example.net"]
    try await writer.syncIcons(
      hosts.map { FeedbinIcon(host: $0, url: "https://\($0)/icon.png") },
      prefetchedData: Dictionary(uniqueKeysWithValues: hosts.map { ("https://\($0)/icon.png", png) }))
  }

  /// Each append warms the feeds of its page, not the feeds of every loaded
  /// page. A refresh that changes no row, and a return to the list, warm
  /// nothing (`STACK.md § 4`).
  @Test("The favicon warm gets only the feeds of a new page or a changed result")
  func faviconWarmIsBoundedByThePage() async throws {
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
    let version = model.faviconWarmVersion

    await model.refresh(version: 1)
    await model.show(query(), refreshVersion: 1)
    #expect(model.faviconWarmVersion == version)
    #expect(model.unwarmedFeedIDs.isEmpty)

    await model.appendNextPage()
    #expect(model.unwarmedFeedIDs == [100])
    await model.warmFavicons(into: faviconStore)

    await model.appendNextPage()
    #expect(ids(model).count == count)
    #expect(model.unwarmedFeedIDs == [100, 200])
    #expect(faviconStore.image(for: 200) == nil)
    await model.warmFavicons(into: faviconStore)
    #expect(faviconStore.image(for: 200) != nil)
  }

  /// The user leaves the list during the warm. The warm creates no image and
  /// keeps its feeds, so the next warm loads them.
  @Test("A cancelled favicon warm keeps its feeds for the next warm")
  func cancelledFaviconWarmKeepsItsFeeds() async throws {
    let (writer, reader) = try await DataWriterTestSupport.makeWriterAndReader()
    try await seedIconFeeds(writer)
    _ = try await writer.persistEntries(
      [try FeedbinFixtures.entry(id: 1, feedId: 200, title: "Story 1", published: Self.published(1))],
      unreadIDs: [1])
    let model = TimelineListModel(reader: reader)
    let faviconStore = FaviconStore()
    await model.show(query(), refreshVersion: 0)
    let version = model.faviconWarmVersion

    let warm = Task { await model.warmFavicons(into: faviconStore) }
    warm.cancel()
    await warm.value
    #expect(faviconStore.image(for: 200) == nil)
    #expect(model.unwarmedFeedIDs == [200])
    #expect(model.faviconWarmVersion != version)

    await model.warmFavicons(into: faviconStore)
    #expect(faviconStore.image(for: 200) != nil)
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
