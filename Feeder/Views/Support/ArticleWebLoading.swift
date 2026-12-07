import Foundation
import WebKit

// MARK: - Static resource loading

/// Load a bundle resource as a UTF-8 string. Used by the host view to cache
/// immutable template + CSS files in static `let` bindings.
nonisolated func loadStaticResource(_ name: String, ext: String) -> String {
  guard let url = Bundle.main.url(forResource: name, withExtension: ext),
    let contents = try? String(contentsOf: url, encoding: .utf8)
  else {
    return ""
  }
  return contents
}

// MARK: - Article web coordinator

/// Loads the article HTML into the web reader of either app and enforces
/// `articleNavigationDecision`. A load waits until the shared cookie policy
/// applies, so no request of the article can store or send a cookie.
final class ArticleWebCoordinator: NSObject, WKNavigationDelegate {
  private struct ArticleLoad {
    let html: String
    let baseURL: URL?
  }

  weak var webView: WKWebView?
  var currentEntryID: Int?
  var currentHTMLHash: Int?
  var pageSequence = DetailPageCommand.initial.sequence
  /// Runs when the main frame of a load commits, so the web view has content
  /// to draw, and when the web content process ends with no load to start.
  /// The iPhone reader shows its header until then.
  var onLoadEnded: (() -> Void)?
  /// Opens a link of a user click in the default browser. The decision has
  /// already checked the scheme.
  private let openLink: @MainActor (URL) -> Void
  /// True from `loadHTMLString` until its main-frame decision. Feeder starts
  /// no other load in that time, so the next main-frame decision without a
  /// user click belongs to this load. Any later one is a meta refresh or a
  /// redirect, and the policy cancels it.
  private var isAwaitingLoadDecision = false
  /// The newest load that arrived while a decision was pending. It replaces
  /// an older queued load, and starts after that decision.
  private var queuedLoad: ArticleLoad?
  private var loadTask: Task<Void, Never>?
  private var queuedStartTask: Task<Void, Never>?

  init(openLink: @escaping @MainActor (URL) -> Void) {
    self.openLink = openLink
  }

  func load(_ html: String, baseURL: URL?) {
    loadTask?.cancel()
    loadTask = nil
    let load = ArticleLoad(html: html, baseURL: baseURL)
    guard ArticleWebConfiguration.isCookiePolicyApplied else {
      loadTask = Task {
        await ArticleWebConfiguration.applyCookiePolicy()
        guard !Task.isCancelled else { return }
        request(load)
      }
      return
    }
    request(load)
  }

  private func request(_ load: ArticleLoad) {
    guard !isAwaitingLoadDecision else {
      queuedLoad = load
      return
    }
    start(load)
  }

  /// The stale-load branch of the decision sets the flag before this call, so
  /// a load in that gap queues. A missing web view clears the flag again.
  private func start(_ load: ArticleLoad) {
    guard let webView else {
      isAwaitingLoadDecision = false
      return
    }
    isAwaitingLoadDecision = true
    webView.loadHTMLString(load.html, baseURL: load.baseURL)
  }

  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationAction: WKNavigationAction
  ) async -> WKNavigationActionPolicy {
    let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? false
    let isUserClick = navigationAction.navigationType == .linkActivated
    let isLoadDecision = isMainFrame && !isUserClick && isAwaitingLoadDecision
    if isLoadDecision {
      isAwaitingLoadDecision = false
      if let queuedLoad {
        // The queued load is newer, so this load is stale. It starts after
        // this decision returns: a load started inside the decision would
        // replace the navigation that the decision is for.
        self.queuedLoad = nil
        isAwaitingLoadDecision = true
        queuedStartTask = Task { start(queuedLoad) }
        return .cancel
      }
    }
    let decision = articleNavigationDecision(
      isUserClick: isUserClick,
      isMainFrame: isMainFrame,
      url: navigationAction.request.url,
      isPendingProgrammaticLoad: isLoadDecision
    )
    switch decision {
    case .allow:
      return .allow
    case .cancel:
      return .cancel
    case .openInBrowser(let url):
      openLink(url)
      return .cancel
    }
  }

  func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
    onLoadEnded?()
  }

  /// A terminated web content process drops a pending decision, so the queued
  /// load starts now. The terminated load does not restart: an article that
  /// ends the process each time would loop.
  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    isAwaitingLoadDecision = false
    guard let queuedLoad else {
      onLoadEnded?()
      return
    }
    self.queuedLoad = nil
    start(queuedLoad)
  }
}

// MARK: - Configuration

/// The web view configuration that the article readers and `WebKitPreheat`
/// share (`STACK.md § 8`): JavaScript off, and one in-memory website data
/// store that refuses cookies.
@MainActor
enum ArticleWebConfiguration {
  static let dataStore = WKWebsiteDataStore.nonPersistent()
  private(set) static var isCookiePolicyApplied = false
  private static var cookiePolicyTask: Task<Void, Never>?

  static func make() -> WKWebViewConfiguration {
    let config = WKWebViewConfiguration()
    config.defaultWebpagePreferences.allowsContentJavaScript = false
    config.websiteDataStore = dataStore
    startCookiePolicy()
    return config
  }

  /// Returns when the cookie policy of `dataStore` is `.disallow`.
  static func applyCookiePolicy() async {
    await startCookiePolicy().value
  }

  @discardableResult
  private static func startCookiePolicy() -> Task<Void, Never> {
    if let cookiePolicyTask { return cookiePolicyTask }
    let task = Task {
      await dataStore.httpCookieStore.setCookiePolicy(.disallow)
      isCookiePolicyApplied = true
    }
    cookiePolicyTask = task
    return task
  }
}
