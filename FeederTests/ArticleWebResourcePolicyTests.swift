import Foundation
import Testing
import WebKit

@testable import Feeder

// MARK: - Fixture transport

/// Serves every request of the fixture schemes from memory and records its
/// URL. No request reaches the network. `WKURLSchemeHandler` cannot serve
/// https, so the allowed-image fixtures use `ArticleWebPolicyFixture.scheme`
/// and add it to `img-src`. The blocked scheme has a handler too, so a request
/// that the policy fails to block is recorded, not dropped.
@MainActor
private final class RecordingSchemeHandler: NSObject, WKURLSchemeHandler {
  private(set) var requestedURLs: [URL] = []

  func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
    guard let url = urlSchemeTask.request.url else { return }
    requestedURLs.append(url)
    let isImage = url.pathExtension == "png"
    let body = isImage ? ArticleWebPolicyFixture.png : Data("<html><body>frame</body></html>".utf8)
    let response = URLResponse(
      url: url, mimeType: isImage ? "image/png" : "text/html",
      expectedContentLength: body.count, textEncodingName: nil)
    urlSchemeTask.didReceive(response)
    urlSchemeTask.didReceive(body)
    urlSchemeTask.didFinish()
  }

  func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}

  func paths() -> Set<String> { Set(requestedURLs.map(\.path)) }
}

/// Forwards each decision to the production coordinator and records it, so a
/// test can wait for a cancelled navigation instead of sleeping.
@MainActor
private final class RecordingNavigationDelegate: NSObject, WKNavigationDelegate {
  let coordinator: ArticleWebCoordinator
  private(set) var decisions: [(url: URL?, policy: WKNavigationActionPolicy)] = []
  private(set) var finishedLoads = 0

  init(coordinator: ArticleWebCoordinator) {
    self.coordinator = coordinator
  }

  func webView(
    _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction
  ) async -> WKNavigationActionPolicy {
    let policy = await coordinator.webView(webView, decidePolicyFor: navigationAction)
    decisions.append((navigationAction.request.url, policy))
    return policy
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    finishedLoads += 1
  }
}

/// Set when the injected rule list compile starts.
@MainActor
private final class CompileStart {
  var hasStarted = false
}

private enum ArticleWebPolicyFixture {
  static let scheme = "feeder-fixture"
  static let blockedScheme = "feeder-blocked"
  static let baseURL = URL(string: "feeder-fixture://site.example/post")
  // A 1×1 transparent PNG.
  static let png =
    Data(
      base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=")
    ?? Data()
  static let testPolicy = ArticleResourcePolicy.contentSecurityPolicy(imageSources: ["https:", "\(scheme):"])

  /// Images with a user or a password in every image element, and controls
  /// with an `@` in the path or the query, which is not a credential.
  static let credentialImagesBody = """
    <p>Credential images</p>
    <img src="feeder-fixture://user:secret@images.example/user-password.png" alt="">
    <img src="feeder-fixture://user@images.example/user-only.png" alt="">
    <img src="feeder-fixture://:secret@images.example/password-only.png" alt="">
    <img srcset="feeder-fixture://user:secret@images.example/srcset.png 1x" alt="">
    <picture><source srcset="feeder-fixture://user:secret@images.example/source.png"><img alt=""></picture>
    <img src="feeder-fixture://%FF@images.example/encoded-user.png" alt="">
    <img src="feeder-fixture://:%FF@images.example/encoded-password.png" alt="">
    <img src="feeder-fixture://a%40b@images.example/encoded-at.png" alt="">
    <img src="feeder-fixture://a%3Ab@images.example/encoded-colon.png" alt="">
    <img src="feeder-fixture://@images.example/empty-user.png" alt="">
    <img src="feeder-fixture://:@images.example/empty-user-password.png" alt="">
    <img src="feeder-fixture://images.example/at@path.png" alt="">
    <img src="feeder-fixture://images.example/query.png?a=b@c" alt="">
    <img src="feeder-fixture://images.example/control.png" alt="">
    """
  static let credentialImagePaths: Set<String> = [
    "/user-password.png", "/user-only.png", "/password-only.png", "/srcset.png", "/source.png",
    "/encoded-user.png", "/encoded-password.png", "/encoded-at.png", "/encoded-colon.png",
  ]
  static let emptyUserInfoPaths: Set<String> = ["/empty-user.png", "/empty-user-password.png"]
  static let controlImagePaths: Set<String> = ["/control.png", "/at@path.png", "/query.png"]
}

// MARK: - Test configuration

/// Compiles the production rule list into a new temporary store, so no test
/// shares a compiled rule list with the app or with another test. The store
/// folder goes after the compile, also after a failure: the unit-test host of
/// the Mac runs in the owner's app container. The compiled rule list stays
/// usable.
func compileCredentialRuleListInTestStore(
  folder: URL = URL.temporaryDirectory.appending(
    path: "ArticleContentRuleListTests-\(UUID().uuidString)", directoryHint: .isDirectory)
) async throws -> WKContentRuleList? {
  defer { try? FileManager.default.removeItem(at: folder) }
  return try await ArticleWebConfiguration.compileCredentialRuleList(in: folder)
}

extension ArticleWebConfiguration {
  /// A configuration with the production rules in its own rule list store.
  static func makeForTesting() -> ArticleWebConfiguration {
    ArticleWebConfiguration { try await compileCredentialRuleListInTestStore() }
  }
}

// MARK: - Harness

/// Records the image rule of `articleConfiguration` at each `loadHTMLString`
/// call, so a test sees whether the coordinator submits a load before the
/// preparation ends.
@MainActor
private final class RecordingWebView: WKWebView {
  var articleConfiguration: ArticleWebConfiguration?
  private(set) var submittedImageRules: [ArticleWebConfiguration.ImageRule?] = []

  @discardableResult
  override func loadHTMLString(_ string: String, baseURL: URL?) -> WKNavigation? {
    submittedImageRules.append(articleConfiguration?.preparedImageRule)
    return super.loadHTMLString(string, baseURL: baseURL)
  }
}

/// One web view with the production coordinator, a test configuration, the
/// fixture scheme handlers, and a recording navigation delegate. The web view
/// comes from the configuration of the coordinator, as in both readers. With
/// `attachesDelegate: false`, WebKit allows every navigation and the
/// coordinator gets no decision until `attachDelegate()`.
@MainActor
private struct Harness {
  let webView: RecordingWebView
  let handler: RecordingSchemeHandler
  let delegate: RecordingNavigationDelegate

  var coordinator: ArticleWebCoordinator { delegate.coordinator }
  var configuration: ArticleWebConfiguration { coordinator.configuration }

  init(attachesDelegate: Bool = true, configuration: ArticleWebConfiguration = .makeForTesting()) {
    let coordinator = ArticleWebCoordinator(openLink: { _ in }, configuration: configuration)
    let config = coordinator.configuration.make()
    let handler = RecordingSchemeHandler()
    config.setURLSchemeHandler(handler, forURLScheme: ArticleWebPolicyFixture.scheme)
    config.setURLSchemeHandler(handler, forURLScheme: ArticleWebPolicyFixture.blockedScheme)
    let webView = RecordingWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
    webView.articleConfiguration = configuration
    coordinator.webView = webView
    let delegate = RecordingNavigationDelegate(coordinator: coordinator)
    if attachesDelegate { webView.navigationDelegate = delegate }
    self.webView = webView
    self.handler = handler
    self.delegate = delegate
  }

  func attachDelegate() {
    webView.navigationDelegate = delegate
  }

  func loadAndFinish(_ html: String, baseURL: URL? = ArticleWebPolicyFixture.baseURL) async throws {
    let finishedBefore = delegate.finishedLoads
    coordinator.load(html, baseURL: baseURL)
    try await waitForFinish(after: finishedBefore)
  }

  func waitForFinish(after finishedBefore: Int) async throws {
    let delegate = delegate
    try await waitUntil("the fixture load finishes") {
      await MainActor.run { delegate.finishedLoads > finishedBefore }
    }
  }

  func bodyText() async throws -> String? {
    try await webView.callAsyncJavaScript("return document.body.innerText", contentWorld: .defaultClient) as? String
  }
}

private func render(_ body: String, policy: String = ArticleResourcePolicy.contentSecurityPolicy()) -> String {
  renderArticleHTML(
    feedHTMLBody: body,
    title: "Fixture",
    author: nil,
    publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
    displayDomain: "site.example",
    faviconBase64: nil,
    feedTitleInitial: Character("F"),
    scaleFactor: 1,
    template: loadStaticResource("article-template", ext: "html"),
    css: "",
    contentSecurityPolicy: policy
  )
}

// MARK: - Web reader behaviour

/// Loads controlled fixtures through the production configuration type and
/// coordinator, and records which requests WebKit sends.
@MainActor
@Suite(.serialized)
struct ArticleWebResourcePolicyTests {
  @Test
  func templateCarriesThePolicy() {
    let template = loadStaticResource("article-template", ext: "html")
    #expect(template.contains(#"<meta http-equiv="Content-Security-Policy" content="[[csp]]">"#))
    #expect(template.contains(#"<meta name="referrer" content="no-referrer">"#))
    let html = render("<p>Body</p>", policy: ArticleResourcePolicy.contentSecurityPolicy())
    #expect(html.contains("default-src 'none'"))
    #expect(!html.contains("[[csp]]"))
  }

  @Test
  func testStoreFolderIsGoneAfterTheCompile() async throws {
    let folder = URL.temporaryDirectory.appending(
      path: "ArticleContentRuleListTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    let ruleList = try await compileCredentialRuleListInTestStore(folder: folder)
    #expect(ruleList != nil)
    #expect(!FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)))
  }

  @Test
  func dataStoreIsInMemoryAndRefusesCookies() async {
    let configuration = ArticleWebConfiguration.makeForTesting()
    let config = configuration.make()
    #expect(await configuration.prepare() == .credentialRuleList)
    #expect(config.websiteDataStore === configuration.dataStore)
    #expect(config.userContentController === configuration.userContentController)
    #expect(config.websiteDataStore.isPersistent == false)
    #expect(config.defaultWebpagePreferences.allowsContentJavaScript == false)
    #expect(await config.websiteDataStore.httpCookieStore.cookiePolicy == .disallow)
  }

  /// The rendered article loads its images and nothing else: the iframe becomes
  /// a link, and every other remote subresource is blocked.
  @Test
  func renderedArticleLoadsOnlyImages() async throws {
    let harness = Harness()
    let body = """
      <p>Text</p>
      <img src="feeder-fixture://images.example/allowed.png" alt="">
      <picture><source srcset="feeder-fixture://images.example/source.png"><img src="feeder-fixture://images.example/fallback.png" alt=""></picture>
      <img src="feeder-blocked://images.example/blocked-scheme.png" alt="">
      <iframe src="feeder-fixture://embed.example/frame.html"></iframe>
      <video src="feeder-fixture://media.example/video.mp4" poster="feeder-fixture://media.example/poster.png"></video>
      <audio src="feeder-fixture://media.example/audio.mp3"></audio>
      <object data="feeder-fixture://embed.example/object.html"></object>
      <embed src="feeder-fixture://embed.example/embed.html">
      <link rel="stylesheet" href="feeder-fixture://styles.example/sheet.css">
      <link rel="prefetch" href="feeder-fixture://styles.example/prefetch.html">
      """
    try await harness.loadAndFinish(render(body, policy: ArticleWebPolicyFixture.testPolicy))
    let handler = harness.handler
    try await waitUntil("the allowed images load") {
      await MainActor.run { handler.paths().contains("/allowed.png") }
    }
    let paths = handler.paths()
    #expect(paths.contains("/allowed.png"))
    #expect(paths.contains("/source.png") || paths.contains("/fallback.png"))
    let forbidden: Set<String> = [
      "/blocked-scheme.png", "/frame.html", "/video.mp4", "/audio.mp3", "/object.html",
      "/embed.html", "/sheet.css", "/prefetch.html",
    ]
    #expect(paths.isDisjoint(with: forbidden), "Sent: \(paths.intersection(forbidden))")
  }

  /// The production policy allows https images only, so an image of another
  /// scheme is never requested.
  @Test
  func productionPolicyBlocksOtherImageSchemes() async throws {
    let harness = Harness()
    let body = #"<img src="feeder-fixture://images.example/allowed.png" alt="">"#
    try await harness.loadAndFinish(render(body))
    #expect(harness.handler.requestedURLs.isEmpty)
  }

  /// The CSP does not check the user and the password of a URL, so the
  /// credential rule list must block such an image in every image element.
  /// WebKit drops an empty user and password from the URL, so such a request
  /// carries no credential.
  @Test
  func imageURLWithCredentialsSendsNoRequest() async throws {
    let harness = Harness()
    try await harness.loadAndFinish(
      render(ArticleWebPolicyFixture.credentialImagesBody, policy: ArticleWebPolicyFixture.testPolicy))
    try await expectOnlyImagesWithoutCredentials(harness.handler)
  }

  /// A web view can exist before the rule list is in its user content
  /// controller. The coordinator submits the load only after the preparation
  /// ends, and the rule list then applies to the web view. The compile starts
  /// after the load call, so a submission ahead of the preparation shows in
  /// the web view before the gate opens.
  @Test
  func ruleListAddedAfterTheWebViewExistsBlocksCredentialImages() async throws {
    let gate = AsyncGate()
    let compile = CompileStart()
    let configuration = ArticleWebConfiguration {
      compile.hasStarted = true
      await gate.wait()
      return try await compileCredentialRuleListInTestStore()
    }
    let harness = Harness(configuration: configuration)
    let finishedBefore = harness.delegate.finishedLoads
    harness.coordinator.load(
      render(ArticleWebPolicyFixture.credentialImagesBody, policy: ArticleWebPolicyFixture.testPolicy),
      baseURL: ArticleWebPolicyFixture.baseURL)
    try await waitUntil("the rule list compile starts") { await MainActor.run { compile.hasStarted } }
    #expect(configuration.preparedImageRule == nil)
    #expect(harness.webView.submittedImageRules.isEmpty)
    gate.open()
    try await harness.waitForFinish(after: finishedBefore)
    #expect(harness.webView.submittedImageRules == [.credentialRuleList])
    try await expectOnlyImagesWithoutCredentials(harness.handler)
  }

  /// Without the rule list, the article text shows and no remote image loads,
  /// also an image that the CSP allows. This holds for the first article and
  /// for a later one.
  @Test(arguments: [true, false])
  func missingRuleListLoadsTextWithNoRemoteImage(compileThrows: Bool) async throws {
    let configuration = ArticleWebConfiguration {
      if compileThrows { throw CocoaError(.featureUnsupported) }
      return nil
    }
    let harness = Harness(configuration: configuration)
    let first = ArticleWebPolicyFixture.credentialImagesBody
    try await harness.loadAndFinish(render(first, policy: ArticleWebPolicyFixture.testPolicy))
    #expect(configuration.preparedImageRule == .noRemoteImages)
    #expect(try await harness.bodyText()?.contains("Credential images") == true)
    let later = #"<p>Later article</p><img src="feeder-fixture://images.example/later.png" alt="">"#
    try await harness.loadAndFinish(render(later, policy: ArticleWebPolicyFixture.testPolicy))
    #expect(try await harness.bodyText()?.contains("Later article") == true)
    #expect(harness.handler.requestedURLs.isEmpty, "Sent: \(harness.handler.requestedURLs)")
  }

  private func expectOnlyImagesWithoutCredentials(_ handler: RecordingSchemeHandler) async throws {
    try await waitUntil("the control images load") {
      await MainActor.run { handler.paths().isSuperset(of: ArticleWebPolicyFixture.controlImagePaths) }
    }
    let paths = handler.paths()
    let sentWithCredentials = paths.intersection(ArticleWebPolicyFixture.credentialImagePaths)
    #expect(sentWithCredentials.isEmpty, "Sent: \(sentWithCredentials)")
    let emptyUserInfo = handler.requestedURLs.filter { ArticleWebPolicyFixture.emptyUserInfoPaths.contains($0.path) }
    #expect(emptyUserInfo.allSatisfy { !$0.absoluteString.contains("@") }, "Sent: \(emptyUserInfo)")
  }

  /// Raw HTML bypasses the renderer, so these frames, styles, and refreshes
  /// reach WebKit. The CSP and the navigation policy must still block them.
  @Test
  func rawFramesStylesAndRefreshAreBlocked() async throws {
    let harness = Harness()
    let html = """
      <!DOCTYPE html><html><head>
      <meta http-equiv="Content-Security-Policy" content="\(ArticleWebPolicyFixture.testPolicy)">
      <meta http-equiv="refresh" content="0;url=feeder-fixture://site.example/refreshed.html">
      <link rel="stylesheet" href="feeder-fixture://styles.example/raw-sheet.css">
      <style>@import url("feeder-fixture://styles.example/import.css");</style>
      </head><body>
      <img src="feeder-fixture://images.example/raw-allowed.png" alt="">
      <iframe src="feeder-fixture://embed.example/raw-frame.html"></iframe>
      </body></html>
      """
    try await harness.loadAndFinish(html)
    let delegate = harness.delegate
    try await waitUntil("the meta refresh is decided") {
      await MainActor.run {
        delegate.decisions.contains { $0.url?.path == "/refreshed.html" }
      }
    }
    let refresh = delegate.decisions.first { $0.url?.path == "/refreshed.html" }
    #expect(refresh?.policy == .cancel)
    let paths = harness.handler.paths()
    #expect(paths.contains("/raw-allowed.png"))
    let forbidden: Set<String> = ["/refreshed.html", "/raw-sheet.css", "/import.css", "/raw-frame.html"]
    #expect(paths.isDisjoint(with: forbidden), "Sent: \(paths.intersection(forbidden))")
    #expect(harness.webView.url == ArticleWebPolicyFixture.baseURL)
  }
}

// MARK: - Load queue

/// A load that waits for the preparation replaces the previous waiting load
/// and would hide an overlap, so each test prepares its configuration first.
@MainActor
@Suite(.serialized)
struct ArticleWebLoadQueueTests {
  private static func url(_ name: String) throws -> URL {
    try #require(URL(string: "feeder-fixture://site.example/\(name)"))
  }

  private func allowedURLs(_ delegate: RecordingNavigationDelegate) -> [URL?] {
    delegate.decisions.filter { $0.policy == .allow }.map(\.url)
  }

  /// Loads that start before WebKit decides the previous load end on the
  /// newest article, on a new web view with a cold web content process.
  @Test
  func overlappingLoadsShowTheNewestArticle() async throws {
    let harness = Harness()
    await harness.configuration.prepare()
    let urls = try ["a", "b", "c"].map(Self.url)
    for (index, url) in urls.enumerated() {
      harness.coordinator.load(render("<p>Article \(index)</p>"), baseURL: url)
    }
    let delegate = harness.delegate
    let webView = harness.webView
    let newest = urls[2]
    try await waitUntil("the newest article finishes") {
      await MainActor.run { delegate.finishedLoads > 0 && webView.url == newest && !webView.isLoading }
    }
    #expect(webView.url == newest)
    #expect(try await harness.bodyText()?.contains("Article 2") == true)
    #expect(allowedURLs(delegate) == [newest])
    #expect(!delegate.decisions.contains { $0.url == urls[1] })
  }

  /// A load after a finished load gets its own decision.
  @Test
  func eachProgrammaticLoadIsAllowed() async throws {
    let harness = Harness()
    await harness.configuration.prepare()
    let urls = try ["one", "two"].map(Self.url)
    try await harness.loadAndFinish(render("<p>One</p>"), baseURL: urls[0])
    try await harness.loadAndFinish(render("<p>Two</p>"), baseURL: urls[1])
    #expect(allowedURLs(harness.delegate) == urls)
    #expect(try await harness.bodyText()?.contains("Two") == true)
  }

  /// A terminated web content process after a finished load starts no load.
  /// The next article load then gets the only new decision.
  @Test
  func terminationAfterAFinishedLoadStartsNoLoad() async throws {
    let harness = Harness()
    await harness.configuration.prepare()
    let urls = try ["first", "next"].map(Self.url)
    try await harness.loadAndFinish(render("<p>First</p>"), baseURL: urls[0])
    harness.coordinator.webViewWebContentProcessDidTerminate(harness.webView)
    harness.coordinator.webViewWebContentProcessDidTerminate(harness.webView)
    try await harness.loadAndFinish(render("<p>Next</p>"), baseURL: urls[1])
    #expect(harness.delegate.decisions.map(\.url) == urls)
    #expect(allowedURLs(harness.delegate) == urls)
  }

  /// A terminated web content process before the decision of a load starts the
  /// waiting load. The first load runs with no delegate, so the coordinator
  /// still waits for its decision when the second load queues.
  @Test
  func terminationBeforeTheDecisionStartsTheWaitingLoad() async throws {
    let harness = Harness(attachesDelegate: false)
    await harness.configuration.prepare()
    let urls = try ["terminated", "waiting"].map(Self.url)
    let webView = harness.webView
    harness.coordinator.load(render("<p>Terminated</p>"), baseURL: urls[0])
    let first = urls[0]
    try await waitUntil("the first load ends without a decision") {
      await MainActor.run { webView.url == first && !webView.isLoading }
    }
    harness.coordinator.load(render("<p>Waiting</p>"), baseURL: urls[1])
    harness.attachDelegate()
    harness.coordinator.webViewWebContentProcessDidTerminate(webView)
    let delegate = harness.delegate
    let waiting = urls[1]
    try await waitUntil("the waiting load finishes") {
      await MainActor.run { delegate.finishedLoads > 0 && webView.url == waiting && !webView.isLoading }
    }
    #expect(delegate.decisions.map(\.url) == [waiting])
    #expect(allowedURLs(delegate) == [waiting])
    #expect(webView.url == waiting)
    #expect(try await harness.bodyText()?.contains("Waiting") == true)
  }
}
