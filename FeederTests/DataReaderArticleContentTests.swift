import Foundation
import Testing

@testable import Feeder

/// Pins the read of one stored article for the iPhone reader: the reader
/// shows these values and reads no `Entry` model. The production writer and
/// reader run on one in-memory container (`STACK.md § 14`).
@Suite("DataReader article content", .serialized)
struct DataReaderArticleContentTests {
  @Test("The read returns the stored article with the feed favicon")
  func readReturnsTheStoredArticle() async throws {
    let (writer, reader) = try await DataWriterTestSupport.makeWriterAndReader()
    try await writer.syncFeeds([FeedbinFixtures.subscription(title: "Verge", siteUrl: "https://www.theverge.com")])
    let favicon = Data([0x89, 0x50, 0x4E, 0x47])
    try await writer.syncIcons(
      [FeedbinIcon(host: "theverge.com", url: "https://theverge.com/icon.png")],
      prefetchedData: ["https://theverge.com/icon.png": favicon])
    _ = try await writer.persistEntries(
      [FeedbinFixtures.entry(id: 7, title: "Chips", content: "<p>Body</p>", url: "https://theverge.com/7")],
      unreadIDs: [7])

    let content = try #require(try await reader.fetchArticleContent(feedbinEntryID: 7))

    #expect(content.feedbinEntryID == 7)
    #expect(content.title == "Chips")
    #expect(content.url == "https://theverge.com/7")
    #expect(content.feedHTML == "<p>Body</p>")
    #expect(content.faviconBase64 == favicon.base64EncodedString())
    #expect(content.feedTitleInitial == "V")
    #expect(content.plainText.contains("Body"))
  }

  /// A list read hydrates only the row columns of the entry on the same
  /// context. The tap follows that read, so the article read must still see
  /// the full article.
  @Test("The read after a list read returns the full article")
  func readAfterListReadReturnsTheFullArticle() async throws {
    let (writer, reader) = try await DataWriterTestSupport.makeWriterAndReader()
    try await writer.syncFeeds([FeedbinFixtures.subscription(title: "Verge", siteUrl: "https://www.theverge.com")])
    let favicon = Data([0x89, 0x50, 0x4E, 0x47])
    try await writer.syncIcons(
      [FeedbinIcon(host: "theverge.com", url: "https://theverge.com/icon.png")],
      prefetchedData: ["https://theverge.com/icon.png": favicon])
    _ = try await writer.persistEntries(
      [FeedbinFixtures.entry(id: 7, content: "<p>Body</p>", summary: "Short")], unreadIDs: [7])
    let list = try await reader.fetchEntrySections(
      scope: .all, showRead: false, cutoffDate: .distantPast, window: .firstPage(limit: 10))
    try #require(list.sections.first?.rows.first?.feedbinEntryID == 7)

    let content = try #require(try await reader.fetchArticleContent(feedbinEntryID: 7))

    #expect(content.feedHTML == "<p>Body</p>")
    #expect(content.plainText.contains("Body"))
    #expect(content.faviconBase64 == favicon.base64EncodedString())
  }

  /// `Entry.feedHTML` owns the fallback; the read must keep it.
  @Test("An article with no content reads the summary")
  func readKeepsTheSummaryFallback() async throws {
    let (writer, reader) = try await DataWriterTestSupport.makeWriterAndReader()
    try await writer.syncFeeds([FeedbinFixtures.subscription()])
    _ = try await writer.persistEntries(
      [FeedbinFixtures.entry(id: 8, content: nil, summary: "A summary")], unreadIDs: [])

    let content = try #require(try await reader.fetchArticleContent(feedbinEntryID: 8))

    #expect(content.feedHTML == "A summary")
    #expect(content.faviconBase64 == nil)
  }

  /// The iPhone header shows this string and does no date formatting on the
  /// main actor. The web reader then replaces the header at the same place.
  @Test("The read makes the date line of the web header")
  func readMakesTheWebHeaderDate() async throws {
    let (writer, reader) = try await DataWriterTestSupport.makeWriterAndReader()
    try await writer.syncFeeds([FeedbinFixtures.subscription()])
    _ = try await writer.persistEntries([FeedbinFixtures.entry(id: 11)], unreadIDs: [11])

    let content = try #require(try await reader.fetchArticleContent(feedbinEntryID: 11))

    let webDate = renderArticleHTML(
      feedHTMLBody: "", title: nil, author: nil, publishedAt: content.publishedAt, displayDomain: nil,
      faviconBase64: nil, feedTitleInitial: nil, scaleFactor: 1, template: "[[date]]", css: "")
    #expect(content.headerDate == webDate)
  }

  @Test("An entry that the store does not hold reads as nil")
  func missingEntryReadsAsNil() async throws {
    let (writer, reader) = try await DataWriterTestSupport.makeWriterAndReader()
    try await writer.syncFeeds([FeedbinFixtures.subscription()])
    _ = try await writer.persistEntries([FeedbinFixtures.entry(id: 9)], unreadIDs: [9])

    #expect(try await reader.fetchArticleContent(feedbinEntryID: 10) == nil)
  }
}
