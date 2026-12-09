import SwiftUI
import UIKit
import WebKit
import os.signpost

/// The two article readers of the iPhone, as on the Mac.
enum ArticleReaderMode {
  /// The article HTML in a web view under `ArticleResourcePolicy`.
  case web
  /// The stored article blocks in native text views.
  case native
}

/// The scale of the web reader text for a Dynamic Type size. The stylesheet
/// sets 16 px for a scale of 1; the scale makes the text as large as the body
/// text style at that size.
nonisolated func articleWebScale(for size: DynamicTypeSize) -> CGFloat {
  let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size))
  return UIFontMetrics(forTextStyle: .body).scaledValue(for: 17, compatibleWith: traits) / 16
}

/// One article on the iPhone. The screen shows the title of the row that
/// opened it at once, and loads the stored article off the main actor. Each
/// new article opens in the web reader. The bottom bar switches the reader,
/// toggles the read state, shares the article link, and opens the article in
/// the default browser. The bar shows in every load phase.
struct ArticleReaderView: View {
  let row: EntryRowDTO
  let isRead: Bool
  let onToggleRead: () -> Void
  /// A change means that a committed write can have changed the stored
  /// article, so the article loads again.
  let refreshVersion: Int
  @State
  private var content: ArticleContentModel
  @State
  private var mode: ArticleReaderMode
  private let rendersWebArticle: Bool

  /// `mode` seeds the previews of the native reader. `rendersWebArticle` false
  /// keeps the web reader at its loading header, for its preview.
  init(
    row: EntryRowDTO, isRead: Bool, onToggleRead: @escaping () -> Void, refreshVersion: Int = 0,
    read: @escaping @Sendable (Int) async throws -> ArticleContentDTO?, mode: ArticleReaderMode = .web,
    rendersWebArticle: Bool = true
  ) {
    self.row = row
    self.isRead = isRead
    self.onToggleRead = onToggleRead
    self.refreshVersion = refreshVersion
    self.rendersWebArticle = rendersWebArticle
    _content = State(initialValue: ArticleContentModel(read: read))
    _mode = State(initialValue: mode)
  }

  var body: some View {
    Group {
      switch content.phase {
      case .loading:
        ArticleLoadingView(row: row, article: nil)
      case .loaded(let article):
        switch mode {
        case .web:
          ArticleWebReaderContainer(row: row, article: article, rendersArticle: rendersWebArticle)
        case .native:
          ArticleNativeReader(article: article)
        }
      case .unavailable:
        ArticleUnavailableView()
      case .failed:
        ContentUnavailableView(
          "Article Not Loaded", systemImage: "exclamationmark.triangle",
          description: Text("Go back and open the article again."))
      }
    }
    .navigationBarTitleDisplayMode(.inline)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Article: \(row.title ?? "Untitled")")
    // Back removes the view, and the removal cancels the read. The sync can
    // save the extracted article for this entry while it is open, so a list
    // refresh and a switch of the reader read the article again.
    .task(id: ArticleLoadKey(feedbinEntryID: row.feedbinEntryID, refreshVersion: refreshVersion, mode: mode)) {
      await content.load(feedbinEntryID: row.feedbinEntryID)
    }
    .articleReaderBar(
      actions: ArticleBarActions(phase: content.phase, storedLink: row.url), mode: mode, isRead: isRead,
      title: row.title, onSwitchReader: { mode = mode == .web ? .native : .web }, onToggleRead: onToggleRead)
  }
}

/// The article route of an entry that an account switch or the retention
/// purge deleted. It keeps the bar of the article view with every action
/// disabled, because the entry must not reach the read queues.
struct DeletedArticleScreen: View {
  let row: EntryRowDTO

  var body: some View {
    ArticleUnavailableView()
      .navigationBarTitleDisplayMode(.inline)
      .articleReaderBar(
        actions: ArticleBarActions(phase: nil, storedLink: row.url), mode: .web, isRead: row.isRead,
        title: row.title, onSwitchReader: {}, onToggleRead: {})
  }
}

// MARK: - Bottom bar

/// The actions of the article bar that apply. `phase` is `nil` for an entry
/// that the store deleted: no action applies then. An article that the store
/// does not hold keeps only the actions of its link. A failed read keeps the
/// read toggle, because the entry exists.
nonisolated struct ArticleBarActions: Equatable, Sendable {
  let canSwitchReader: Bool
  let canToggleRead: Bool
  /// The http or https link of the article, for Share and Open in Browser.
  let link: URL?

  init(phase: ArticleContentPhase?, storedLink: String) {
    switch phase {
    case .loading, .loaded:
      canSwitchReader = true
      canToggleRead = true
    case .failed:
      canSwitchReader = false
      canToggleRead = true
    case .unavailable, nil:
      canSwitchReader = false
      canToggleRead = false
    }
    link = phase == nil ? nil : browserURL(forEntryLink: storedLink)
  }
}

extension View {
  /// The bottom bar of the article view: the reader switch, the read toggle,
  /// Share, and Open in Browser. An action that does not apply shows disabled.
  fileprivate func articleReaderBar(
    actions: ArticleBarActions, mode: ArticleReaderMode, isRead: Bool, title: String?,
    onSwitchReader: @escaping () -> Void, onToggleRead: @escaping () -> Void
  ) -> some View {
    feederBottomBar {
      Button(action: onSwitchReader) {
        Label(
          mode == .web ? "Reader Mode" : "Web Mode",
          systemImage: mode == .web ? "doc.plaintext" : "doc.richtext")
      }
      .disabled(!actions.canSwitchReader)
    } center: {
      Button(action: onToggleRead) {
        ToggleReadLabel(isRead: isRead)
      }
      .disabled(!actions.canToggleRead)
    } trailing: {
      ShareArticleLink(link: actions.link, title: title)
      OpenInBrowserButton(link: actions.link)
    }
  }
}

/// Opens the article link in the default browser. It shows disabled without
/// a link.
private struct OpenInBrowserButton: View {
  let link: URL?
  @Environment(\.openURL)
  private var openURL

  var body: some View {
    Button("Open in Browser", systemImage: "safari") {
      if let link { openURL(link) }
    }
    .disabled(link == nil)
  }
}

/// The inputs whose change loads the open article again.
private struct ArticleLoadKey: Equatable {
  let feedbinEntryID: Int
  let refreshVersion: Int
  let mode: ArticleReaderMode
}

// MARK: - Loading header

/// The header of the web reader while the article loads. It uses the sizes,
/// the spacing, and the order of the header in `article-style.css` at the same
/// scale, so that the web reader replaces it at the same place. Before the
/// read, the date line and the byline keep their height and show no text, so
/// no text moves when the read fills them.
private struct ArticleLoadingView: View {
  let row: EntryRowDTO
  let article: ArticleContentDTO?
  @Environment(\.dynamicTypeSize)
  private var dynamicTypeSize

  var body: some View {
    // A CSS pixel of the web view is one point.
    let rootSize = 16 * articleWebScale(for: dynamicTypeSize)
    let captionSize = rootSize * 0.75
    let domainSize = rootSize * 0.875
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        // The stylesheet sets a line height of 1.65 on the body text.
        Text(article?.headerDate ?? "")
          .font(.system(size: captionSize, weight: .semibold))
          .foregroundStyle(.secondary)
          .frame(minHeight: captionSize * 1.65)
          .padding(.bottom, 8)
        Text(row.title ?? "Untitled")
          .font(.system(size: rootSize * 1.625, weight: .bold))
          .accessibilityAddTraits(.isHeader)
          .padding(.bottom, 12)
        // The byline keeps the empty author item of the HTML, so the domain
        // sits after two gaps also when the article names no author.
        HStack(spacing: 8) {
          Text(row.feedInitial)
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(.secondary)
            .frame(width: 20, height: 20)
            .background(.tertiary.opacity(0.3), in: .rect(cornerRadius: 4))
            .accessibilityHidden(true)
          Text(article?.author ?? "")
            .font(.system(size: captionSize, weight: .semibold))
            .foregroundStyle(.secondary)
          if let domain = article?.displayDomain {
            Text(domain.lowercased())
              .font(.system(size: domainSize, weight: .medium))
              .foregroundStyle(.secondary)
          }
        }
        .frame(minHeight: domainSize * 1.65)
        ProgressView()
          .frame(maxWidth: .infinity)
          .padding(.top, 24)
      }
      .padding(16)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }
}

// MARK: - Web reader

/// Renders the article HTML off the main actor and hosts the web view. The
/// loading header covers the web view until the load of the web view ends. A
/// new Dynamic Type size renders the HTML again at the new scale, and the
/// rendered article stays visible until then.
private struct ArticleWebReaderContainer: View {
  let row: EntryRowDTO
  let article: ArticleContentDTO
  let rendersArticle: Bool
  @Environment(\.dynamicTypeSize)
  private var dynamicTypeSize
  @State
  private var renderedHTML: String?
  @State
  private var hasLoadEnded = false

  /// The bundle files load at the first render, inside the detached task.
  nonisolated static let articleTemplate: String = loadStaticResource("article-template", ext: "html")
  /// The shared stylesheet pads the body for the Mac detail pane. The iPhone
  /// uses the standard 16-point margins of the system.
  nonisolated static let articleCSS: String =
    loadStaticResource("article-style", ext: "css") + "\nbody { padding: 16px 16px 32px; }\n"

  var body: some View {
    ZStack {
      if let renderedHTML {
        ArticleWebReader(
          feedbinEntryID: article.feedbinEntryID, baseURL: article.url, renderedHTML: renderedHTML,
          onLoadEnded: { hasLoadEnded = true }
        )
        .accessibilityHidden(!hasLoadEnded)
      }
      if !hasLoadEnded {
        ArticleLoadingView(row: row, article: article)
          .background(.background)
      }
    }
    .task(id: "\(article.feedbinEntryID)|\(dynamicTypeSize)") {
      guard rendersArticle else { return }
      let html = await Self.renderHTML(article, scaleFactor: articleWebScale(for: dynamicTypeSize))
      guard !Task.isCancelled else { return }
      renderedHTML = html
    }
  }

  private static func renderHTML(_ article: ArticleContentDTO, scaleFactor: CGFloat) async -> String {
    let signpost = perfSignposter.beginInterval(PerformanceSignpostName.detailRender)
    defer { perfSignposter.endInterval(PerformanceSignpostName.detailRender, signpost) }
    return await Task.detached(priority: .userInitiated) {
      renderArticleHTML(
        feedHTMLBody: article.feedHTML, title: article.title, author: article.author,
        publishedAt: article.publishedAt, displayDomain: article.displayDomain,
        faviconBase64: article.faviconBase64, feedTitleInitial: article.feedTitleInitial,
        scaleFactor: scaleFactor, template: articleTemplate, css: articleCSS)
    }.value
  }
}

/// The article web view of the iPhone. `ArticleWebCoordinator` and
/// `ArticleWebConfiguration` hold the policy that the Mac reader also uses.
struct ArticleWebReader: UIViewRepresentable {
  let feedbinEntryID: Int
  /// The stored link of the article. It can be empty or fail to parse.
  let baseURL: String
  let renderedHTML: String
  var onLoadEnded: (() -> Void)?
  @Environment(ArticleWebConfiguration.self)
  private var webConfiguration

  /// The link preview stays off: a long press would show the link
  /// destination, and `STACK.md § 8 → Article resources` opens a link only in
  /// the default browser.
  static func makeWebView(coordinator: ArticleWebCoordinator) -> WKWebView {
    let webView = WKWebView(frame: .zero, configuration: coordinator.configuration.make())
    webView.allowsLinkPreview = false
    webView.navigationDelegate = coordinator
    coordinator.webView = webView
    return webView
  }

  func makeCoordinator() -> ArticleWebCoordinator {
    ArticleWebCoordinator(openLink: { UIApplication.shared.open($0) }, configuration: webConfiguration)
  }

  func makeUIView(context: Context) -> WKWebView {
    Self.makeWebView(coordinator: context.coordinator)
  }

  func updateUIView(_ webView: WKWebView, context: Context) {
    context.coordinator.onLoadEnded = onLoadEnded
    // Hashing the HTML keeps the guard cheap: comparing the strings would
    // allocate on every update.
    let htmlHash = renderedHTML.hashValue
    guard
      context.coordinator.currentEntryID != feedbinEntryID
        || context.coordinator.currentHTMLHash != htmlHash
    else { return }
    context.coordinator.currentEntryID = feedbinEntryID
    context.coordinator.currentHTMLHash = htmlHash
    context.coordinator.load(renderedHTML, baseURL: URL(string: baseURL))
  }
}

// MARK: - Native reader

/// The stored article blocks in native views. The text follows Dynamic Type.
private struct ArticleNativeReader: View {
  let article: ArticleContentDTO
  @State
  private var blocks: [ArticleBlock] = []

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        header
        Divider()
        ArticleBlocksView(blocks: blocks)
          .textSelection(.enabled)
      }
      .padding()
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    // The extracted article replaces the blocks of the same entry.
    .task(id: article.articleBlocksData) {
      blocks = decodeBlocks(
        data: article.articleBlocksData, fallbackPlainText: article.plainText, fallbackURL: article.url)
    }
  }

  private var header: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(article.headerDate)
        .font(.subheadline)
        .foregroundStyle(.secondary)
      Text(article.title ?? "Untitled")
        .font(.title.bold())
        .accessibilityAddTraits(.isHeader)
      if let author = article.author, !author.isEmpty {
        Text(author)
          .font(.subheadline)
          .foregroundStyle(.secondary)
      }
      if let domain = article.displayDomain, !domain.isEmpty {
        Text(domain.lowercased())
          .font(.subheadline)
          .foregroundStyle(.secondary)
      }
    }
  }
}

// MARK: - Previews

/// A row and its stored article, with no store. `link` is the stored link of
/// the row.
@MainActor
private func previewArticle(
  content: String, link: String = "https://example.com/1"
) -> (EntryRowDTO, ArticleContentDTO) {
  let published = Date(timeIntervalSince1970: 1_789_560_000)
  let row = EntryRowDTO(
    persistentID: PreviewSupport.mintEntryIdentifiers(count: 1)[0], feedbinEntryID: 1,
    title: "Apple unveils a new chip with record performance", url: link,
    formattedPublishedTime: "09.30", displayDomain: "theverge.com", excerpt: "Apple today announced a new chip.",
    isRead: false, publishedAt: published, feedFeedbinID: 1, feedInitial: "T")
  let article = ArticleContentDTO(
    feedbinEntryID: 1, title: row.title, author: "Tom Warren", url: row.url, publishedAt: published,
    headerDate: DetailDateFormatting.formatDate(published), displayDomain: "theverge.com", feedHTML: content, faviconBase64: nil,
    feedTitleInitial: "T",
    articleBlocksData: nil, plainText: "Apple today announced a new chip.")
  return (row, article)
}

/// `read` gives the load phase that the preview shows.
@MainActor
private func readerPreview(
  isRead: Bool = false, mode: ArticleReaderMode = .web, rendersWebArticle: Bool = true,
  link: String = "https://example.com/1",
  read: @escaping @Sendable (ArticleContentDTO) async throws -> ArticleContentDTO?
) -> some View {
  let (row, article) = previewArticle(content: readerPreviewHTML, link: link)
  return NavigationStack {
    ArticleReaderView(
      row: row, isRead: isRead, onToggleRead: {}, read: { _ in try await read(article) }, mode: mode,
      rendersWebArticle: rendersWebArticle)
  }
  .environment(ArticleWebConfiguration())
}

/// Inline HTML only: a preview must not load a remote resource.
private let readerPreviewHTML = """
  <p>Apple today announced a new chip. The \
  <a href="https://example.com/chip">announcement</a> lists the new GPU cores.</p>
  <blockquote><p>It is the fastest chip that we have ever made.</p></blockquote>
  """

private struct PreviewReadFailure: Error {}

#Preview("Reader - Loading") {
  readerPreview { _ in
    try await Task.sleep(for: .seconds(3600))
    return nil
  }
}

#Preview("Reader - Loading, Largest Text") {
  readerPreview { _ in
    try await Task.sleep(for: .seconds(3600))
    return nil
  }
  .dynamicTypeSize(.accessibility5)
}

#Preview("Reader - Web") {
  readerPreview { $0 }
}

#Preview("Reader - Web, Rendering") {
  readerPreview(rendersWebArticle: false) { $0 }
}

#Preview("Reader - Web, Read, Largest Text") {
  readerPreview(isRead: true) { $0 }
    .dynamicTypeSize(.accessibility5)
}

#Preview("Reader - Native") {
  readerPreview(mode: .native) { $0 }
}

#Preview("Reader - Native, Largest Text") {
  readerPreview(mode: .native) { $0 }
    .dynamicTypeSize(.accessibility5)
}

#Preview("Reader - Unavailable") {
  readerPreview { _ in nil }
}

#Preview("Reader - Failed") {
  readerPreview { _ in throw PreviewReadFailure() }
}

#Preview("Reader - No Web Link") {
  readerPreview(link: "mailto:news@example.com") { $0 }
}

#Preview("Reader - Native, Read") {
  readerPreview(isRead: true, mode: .native) { $0 }
}

#Preview("Reader - Failed, Largest Text") {
  readerPreview { _ in throw PreviewReadFailure() }
    .dynamicTypeSize(.accessibility5)
}

#Preview("Reader - Deleted Entry") {
  NavigationStack {
    DeletedArticleScreen(row: previewArticle(content: readerPreviewHTML).0)
  }
}
