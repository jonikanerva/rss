import Foundation
import SwiftData
import SwiftUI
import Testing
import WebKit

@testable import Feeder

@MainActor
private final class LoadEndCount {
  var value = 0
}

/// Pins the iPhone reading stack: the navigation path, the web reader setup,
/// the web reader text scale, and the link that Open in Browser opens.
@MainActor
@Suite("Reading stack")
struct ReadingStackTests {
  // MARK: - Navigation path

  /// The article screen shows the title of the route row, so the push
  /// needs no store read.
  @Test("The path names its scope and the row of its article")
  func pathNamesScopeAndArticle() {
    let row = EntryRowDTO.fixture(PreviewSupport.mintEntryIdentifiers(count: 1)[0])
    let path: [ReadingRoute] = [.scope(.category("apple")), .article(row)]

    #expect(ReadingPath.scope(in: path) == .category("apple"))
    #expect(ReadingPath.articleRow(in: path) == row)
    #expect(ReadingPath.article(in: path) == row.persistentID)
    #expect(ReadingPath.scope(in: []) == nil)
    #expect(ReadingPath.article(in: [.scope(.allArticles)]) == nil)
  }

  @Test("Closing the article keeps the scope")
  func closingTheArticleKeepsTheScope() {
    let row = EntryRowDTO.fixture(PreviewSupport.mintEntryIdentifiers(count: 1)[0])
    let path: [ReadingRoute] = [.scope(.folder("technology")), .article(row)]

    #expect(ReadingPath.closingArticle(path) == [.scope(.folder("technology"))])
    #expect(ReadingPath.closingArticle([.scope(.allArticles)]) == [.scope(.allArticles)])
  }

  /// An article that the user opened while the purge ran is not in the kept
  /// set, so the purge can delete it; the stack then closes it.
  @Test("A purge that deleted the open article closes it, and only then")
  func purgeClosesOnlyADeletedArticle() {
    let ids = PreviewSupport.mintEntryIdentifiers(count: 2)
    let path: [ReadingRoute] = [.scope(.allArticles), .article(.fixture(ids[0]))]

    #expect(ReadingPath.closingArticle(path, deleted: [ids[0]]) == [.scope(.allArticles)])
    #expect(ReadingPath.closingArticle(path, deleted: [ids[1]]) == path)
    #expect(ReadingPath.closingArticle(path, deleted: []) == path)
    #expect(ReadingPath.closingArticle([.scope(.allArticles)], deleted: [ids[0]]) == [.scope(.allArticles)])
  }

  /// The purge of the reading stack with the real engine and store: the
  /// expired article that the user opened during the purge closes, and its row
  /// opens nothing.
  @Test("A purge of the open article closes it and guards its row")
  func purgeOfTheOpenArticleClosesIt() async throws {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let defaults = try IsolatedDefaults("ReadingStackPurge")
    let writer = try await DataWriterTestSupport.makeWriter()
    try await writer.syncFeeds([try FeedbinFixtures.subscription(id: 1, feedId: 100)])
    let expired = try FeedbinFixtures.entry(
      id: 1, feedId: 100, published: formatDateForFeedbin(now.addingTimeInterval(-40 * 86_400)))
    _ = try await writer.persistEntries([expired], unreadIDs: [1])
    let open = try #require(try await writer.fetchEntrySnapshot(feedbinEntryID: 1)).persistentModelID
    let engine = SyncEngine(
      defaults: defaults.defaults, credentialStore: MemoryFeedbinCredentialStore(), account: .unused,
      makeClient: { _ in InertFeedbinClient() }, now: { now })
    engine.attachWriter(writer)
    let path: [ReadingRoute] = [.scope(.allArticles), .article(.fixture(open))]

    let deleted = await engine.purgeExpiredEntries(keeping: [])

    #expect(ReadingPath.closingArticle(path, deleted: deleted) == [.scope(.allArticles)])
    #expect(engine.isDeletedEntry(open))
    withExtendedLifetime(defaults) {}
  }

  // MARK: - Web reader

  /// A long-press link preview would show the link destination inside the
  /// app, so the reader must turn it off (`STACK.md § 8`).
  @Test("The web reader turns off the link preview and uses the shared policy")
  func webReaderSetup() {
    let configuration = ArticleWebConfiguration.makeForTesting()
    let coordinator = ArticleWebCoordinator(openLink: { _ in }, configuration: configuration)
    let webView = ArticleWebReader.makeWebView(coordinator: coordinator)

    #expect(webView.allowsLinkPreview == false)
    #expect(webView.navigationDelegate === coordinator)
    #expect(coordinator.webView === webView)
    #expect(webView.configuration.websiteDataStore === configuration.dataStore)
    #expect(webView.configuration.userContentController === configuration.userContentController)
    #expect(webView.configuration.defaultWebpagePreferences.allowsContentJavaScript == false)
  }

  /// The article screen covers the web view with its header until this call,
  /// so a missing call keeps the article hidden.
  @Test("The web reader reports that its article committed")
  func webReaderReportsTheCommit() async throws {
    let configuration = ArticleWebConfiguration.makeForTesting()
    await configuration.prepare()
    let coordinator = ArticleWebCoordinator(openLink: { _ in }, configuration: configuration)
    let webView = ArticleWebReader.makeWebView(coordinator: coordinator)
    let commits = LoadEndCount()
    coordinator.onLoadEnded = { commits.value += 1 }

    coordinator.load("<p>Article</p>", baseURL: nil)

    try await waitUntil("the article commits") { await MainActor.run { commits.value > 0 } }
    withExtendedLifetime(webView) {}
  }

  /// A web content process that ends before the commit must not leave the
  /// header and its spinner on screen.
  @Test("The web reader reports the end of a load whose web content process ended")
  func webReaderReportsATerminatedLoad() {
    let coordinator = ArticleWebCoordinator(openLink: { _ in }, configuration: .makeForTesting())
    let webView = ArticleWebReader.makeWebView(coordinator: coordinator)
    let ends = LoadEndCount()
    coordinator.onLoadEnded = { ends.value += 1 }

    coordinator.webViewWebContentProcessDidTerminate(webView)

    #expect(ends.value == 1)
  }

  @Test("The web reader text is as large as the body text style")
  func webScaleFollowsDynamicType() {
    #expect(abs(articleWebScale(for: .large) - 17.0 / 16.0) < 0.01, "scale \(articleWebScale(for: .large))")
    #expect(articleWebScale(for: .xSmall) < articleWebScale(for: .large))
    #expect(articleWebScale(for: .xxxLarge) > articleWebScale(for: .large))
    #expect(articleWebScale(for: .accessibility5) > articleWebScale(for: .xxxLarge))
  }

  // MARK: - Open in Browser

  @Test(
    "Open in Browser opens only an http or https link",
    arguments: [
      ("https://example.com/post", true), ("http://example.com/post", true), ("mailto:a@example.com", false),
      ("javascript:alert(1)", false), ("file:///etc/hosts", false), ("", false),
    ])
  func browserLinkAllowsOnlyHTTP(link: String, isAllowed: Bool) {
    #expect((browserURL(forEntryLink: link) != nil) == isAllowed)
  }
}
