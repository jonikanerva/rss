import Foundation
import OSLog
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
/// `articleNavigationDecision`. A load waits until `ArticleWebConfiguration`
/// is prepared, so no request of the article can store or send a cookie, or go
/// to an image URL with a user or a password.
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
    guard ArticleWebConfiguration.isPrepared else {
      loadTask = Task {
        await ArticleWebConfiguration.prepare()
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
/// share (`STACK.md § 8`): JavaScript off, one in-memory website data store
/// that refuses cookies, and one user content controller with the credential
/// image rule of `ArticleResourcePolicy`.
@MainActor
enum ArticleWebConfiguration {
  static let dataStore = WKWebsiteDataStore.nonPersistent()
  static let userContentController = WKUserContentController()
  private static let credentialRuleListIdentifier = "article-image-credentials"
  private(set) static var isPrepared = false
  private static var preparationTask: Task<Void, Never>?
  private static let logger = Logger(subsystem: "com.calmdonut.feeder", category: "ArticleWebConfiguration")

  static func make() -> WKWebViewConfiguration {
    let config = WKWebViewConfiguration()
    config.defaultWebpagePreferences.allowsContentJavaScript = false
    config.websiteDataStore = dataStore
    config.userContentController = userContentController
    startPreparation()
    return config
  }

  /// Returns when the cookie policy of `dataStore` is `.disallow` and the
  /// credential rule list is in `userContentController`. A rule list that
  /// does not compile is logged, and the articles load without it.
  static func prepare() async {
    await startPreparation().value
  }

  @discardableResult
  private static func startPreparation() -> Task<Void, Never> {
    if let preparationTask { return preparationTask }
    let task = Task {
      await dataStore.httpCookieStore.setCookiePolicy(.disallow)
      await addCredentialRuleList()
      isPrepared = true
    }
    preparationTask = task
    return task
  }

  /// The store is in the temporary folder: the rule list compiles again at
  /// each launch, so no compiled copy needs to persist.
  private static func addCredentialRuleList() async {
    let folder = URL.temporaryDirectory.appending(path: "ArticleContentRuleLists", directoryHint: .isDirectory)
    do {
      guard let store = WKContentRuleListStore(url: folder),
        let ruleList = try await store.compileContentRuleList(
          forIdentifier: credentialRuleListIdentifier,
          encodedContentRuleList: ArticleResourcePolicy.credentialImageRuleList)
      else {
        logger.error("Article content rule list is not available")
        return
      }
      userContentController.add(ruleList)
    } catch {
      logger.error("Article content rule list did not compile: \(String(describing: error), privacy: .public)")
    }
  }
}
