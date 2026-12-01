import Foundation
import SwiftData
import SwiftUI
import Testing
import WebKit

@testable import Feeder

/// Pins the iPhone reading stack: the navigation path, the web reader setup,
/// the web reader text scale, and the link that Open in Browser opens.
@MainActor
@Suite("Reading stack")
struct ReadingStackTests {
  // MARK: - Navigation path

  @Test("The path names its scope and its article")
  func pathNamesScopeAndArticle() {
    let id = PreviewSupport.mintEntryIdentifiers(count: 1)[0]
    let path: [ReadingRoute] = [.scope(.category("apple")), .article(id)]

    #expect(ReadingPath.scope(in: path) == .category("apple"))
    #expect(ReadingPath.article(in: path) == id)
    #expect(ReadingPath.scope(in: []) == nil)
    #expect(ReadingPath.article(in: [.scope(.allArticles)]) == nil)
  }

  @Test("Closing the article keeps the scope")
  func closingTheArticleKeepsTheScope() {
    let id = PreviewSupport.mintEntryIdentifiers(count: 1)[0]
    let path: [ReadingRoute] = [.scope(.folder("technology")), .article(id)]

    #expect(ReadingPath.closingArticle(path) == [.scope(.folder("technology"))])
    #expect(ReadingPath.closingArticle([.scope(.allArticles)]) == [.scope(.allArticles)])
  }

  // MARK: - Web reader

  /// A long-press link preview would show the link destination inside the
  /// app, so the reader must turn it off (`STACK.md § 8`).
  @Test("The web reader turns off the link preview and uses the shared policy")
  func webReaderSetup() {
    let coordinator = ArticleWebCoordinator(openLink: { _ in })
    let webView = ArticleWebReader.makeWebView(coordinator: coordinator)

    #expect(webView.allowsLinkPreview == false)
    #expect(webView.navigationDelegate === coordinator)
    #expect(coordinator.webView === webView)
    #expect(webView.configuration.websiteDataStore === ArticleWebConfiguration.dataStore)
    #expect(webView.configuration.defaultWebpagePreferences.allowsContentJavaScript == false)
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
