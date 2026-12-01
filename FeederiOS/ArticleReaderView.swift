import SwiftData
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

/// One article on the iPhone. Each new article opens in the web reader. The
/// toolbar switches the reader, toggles the read state, and opens the article
/// in the default browser.
struct ArticleReaderView: View {
  let entry: Entry
  let isRead: Bool
  let onToggleRead: () -> Void
  @State
  private var mode: ArticleReaderMode
  private let rendersWebArticle: Bool
  @Environment(\.openURL)
  private var openURL

  /// `mode` seeds the previews of the native reader. `rendersWebArticle` false
  /// keeps the web reader at its spinner, for its preview.
  init(
    entry: Entry, isRead: Bool, onToggleRead: @escaping () -> Void, mode: ArticleReaderMode = .web,
    rendersWebArticle: Bool = true
  ) {
    self.entry = entry
    self.isRead = isRead
    self.onToggleRead = onToggleRead
    self.rendersWebArticle = rendersWebArticle
    _mode = State(initialValue: mode)
  }

  var body: some View {
    Group {
      switch mode {
      case .web:
        ArticleWebReaderContainer(entry: entry, rendersArticle: rendersWebArticle)
      case .native:
        ArticleNativeReader(entry: entry)
      }
    }
    .navigationBarTitleDisplayMode(.inline)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Article: \(entry.title ?? "Untitled")")
    .toolbar {
      ToolbarItemGroup(placement: .bottomBar) {
        Button {
          mode = mode == .web ? .native : .web
        } label: {
          Label(
            mode == .web ? "Reader Mode" : "Web Mode",
            systemImage: mode == .web ? "doc.plaintext" : "doc.richtext")
        }
        Spacer()
        Button(action: onToggleRead) {
          if isRead {
            Label("Mark as Unread", systemImage: "envelope.badge")
          } else {
            Label("Mark as Read", systemImage: "envelope.open")
          }
        }
        Spacer()
        Button("Open in Browser", systemImage: "safari") {
          if let url = browserURL(forEntryLink: entry.url) { openURL(url) }
        }
        .disabled(browserURL(forEntryLink: entry.url) == nil)
      }
    }
  }
}

// MARK: - Web reader

/// Renders the article HTML off the main actor and hosts the web view. The
/// previous article stays visible while a new one renders. A new Dynamic Type
/// size renders the HTML again at the new scale.
private struct ArticleWebReaderContainer: View {
  let entry: Entry
  let rendersArticle: Bool
  @Environment(\.dynamicTypeSize)
  private var dynamicTypeSize
  @State
  private var renderedHTML: String?

  nonisolated static let articleTemplate: String = loadStaticResource("article-template", ext: "html")
  /// The shared stylesheet pads the body for the Mac detail pane. The iPhone
  /// uses the standard 16-point margins of the system.
  nonisolated static let articleCSS: String =
    loadStaticResource("article-style", ext: "css") + "\nbody { padding: 16px 16px 32px; }\n"

  var body: some View {
    Group {
      if let renderedHTML {
        ArticleWebReader(entry: entry, renderedHTML: renderedHTML)
      } else {
        ProgressView()
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .task(id: "\(entry.feedbinEntryID)|\(dynamicTypeSize)") {
      guard rendersArticle else { return }
      let html = await renderHTML(scaleFactor: articleWebScale(for: dynamicTypeSize))
      guard !Task.isCancelled else { return }
      renderedHTML = html
    }
  }

  /// Reads the main-actor values of `entry` here, and renders the plain values
  /// in a detached task.
  private func renderHTML(scaleFactor: CGFloat) async -> String {
    let signpost = perfSignposter.beginInterval(PerformanceSignpostName.detailRender)
    defer { perfSignposter.endInterval(PerformanceSignpostName.detailRender, signpost) }
    let body = entry.feedHTML
    let title = entry.title
    let author = entry.author
    let publishedAt = entry.publishedAt
    let displayDomain = entry.displayDomain
    let faviconBase64 = entry.feed?.faviconData?.base64EncodedString()
    let feedTitleInitial = entry.feed?.title.first
    let template = Self.articleTemplate
    let css = Self.articleCSS
    return await Task.detached(priority: .userInitiated) {
      renderArticleHTML(
        feedHTMLBody: body, title: title, author: author, publishedAt: publishedAt,
        displayDomain: displayDomain, faviconBase64: faviconBase64, feedTitleInitial: feedTitleInitial,
        scaleFactor: scaleFactor, template: template, css: css)
    }.value
  }
}

/// The article web view of the iPhone. `ArticleWebCoordinator` and
/// `ArticleWebConfiguration` hold the policy that the Mac reader also uses.
struct ArticleWebReader: UIViewRepresentable {
  let entry: Entry
  let renderedHTML: String

  /// The link preview stays off: a long press would show the link
  /// destination, and `STACK.md § 8 → Article resources` opens a link only in
  /// the default browser.
  static func makeWebView(coordinator: ArticleWebCoordinator) -> WKWebView {
    let webView = WKWebView(frame: .zero, configuration: ArticleWebConfiguration.make())
    webView.allowsLinkPreview = false
    webView.navigationDelegate = coordinator
    coordinator.webView = webView
    return webView
  }

  func makeCoordinator() -> ArticleWebCoordinator {
    ArticleWebCoordinator(openLink: { UIApplication.shared.open($0) })
  }

  func makeUIView(context: Context) -> WKWebView {
    Self.makeWebView(coordinator: context.coordinator)
  }

  func updateUIView(_ webView: WKWebView, context: Context) {
    // Hashing the HTML keeps the guard cheap: comparing the strings would
    // allocate on every update.
    let htmlHash = renderedHTML.hashValue
    guard
      context.coordinator.currentEntryID != entry.feedbinEntryID
        || context.coordinator.currentHTMLHash != htmlHash
    else { return }
    context.coordinator.currentEntryID = entry.feedbinEntryID
    context.coordinator.currentHTMLHash = htmlHash
    context.coordinator.load(renderedHTML, baseURL: URL(string: entry.url))
  }
}

// MARK: - Native reader

/// The stored article blocks in native views. The text follows Dynamic Type.
private struct ArticleNativeReader: View {
  let entry: Entry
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
    .task(id: entry.articleBlocksData) {
      blocks = decodeBlocks(
        data: entry.articleBlocksData, fallbackPlainText: entry.plainText, fallbackURL: entry.url)
    }
  }

  private var header: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(DetailDateFormatting.formatDate(entry.publishedAt))
        .font(.subheadline)
        .foregroundStyle(.secondary)
      Text(entry.title ?? "Untitled")
        .font(.title.bold())
        .accessibilityAddTraits(.isHeader)
      if let author = entry.author, !author.isEmpty {
        Text(author)
          .font(.subheadline)
          .foregroundStyle(.secondary)
      }
      if let domain = entry.displayDomain, !domain.isEmpty {
        Text(domain.lowercased())
          .font(.subheadline)
          .foregroundStyle(.secondary)
      }
    }
  }
}

// MARK: - Previews

@MainActor
private func readerPreview(
  content: String, isRead: Bool = false, mode: ArticleReaderMode = .web, rendersWebArticle: Bool = true
) -> some View {
  let container = PreviewSupport.makeContainer()
  let feed = Feed(
    feedbinSubscriptionID: 1, feedbinFeedID: 1, title: "The Verge", feedURL: "https://theverge.com/rss",
    siteURL: "https://theverge.com", createdAt: .now)
  container.mainContext.insert(feed)
  let entry = Entry(
    feedbinEntryID: 1, title: "Apple unveils a new chip with record performance", author: "Tom Warren",
    url: "https://example.com/1", content: content, summary: nil, extractedContentURL: nil,
    publishedAt: .now.addingTimeInterval(-3600), createdAt: .now)
  entry.feed = feed
  entry.displayDomain = "theverge.com"
  entry.plainText = "Apple today announced a new chip."
  container.mainContext.insert(entry)
  return NavigationStack {
    ArticleReaderView(
      entry: entry, isRead: isRead, onToggleRead: {}, mode: mode, rendersWebArticle: rendersWebArticle)
  }
  .modelContainer(container)
}

/// Inline HTML only: a preview must not load a remote resource.
private let readerPreviewHTML = """
  <p>Apple today announced a new chip. The \
  <a href="https://example.com/chip">announcement</a> lists the new GPU cores.</p>
  <blockquote><p>It is the fastest chip that we have ever made.</p></blockquote>
  """

#Preview("Reader - Web") {
  readerPreview(content: readerPreviewHTML)
}

#Preview("Reader - Web, Rendering") {
  readerPreview(content: readerPreviewHTML, rendersWebArticle: false)
}

#Preview("Reader - Web, Read, Largest Text") {
  readerPreview(content: readerPreviewHTML, isRead: true)
    .dynamicTypeSize(.accessibility5)
}

#Preview("Reader - Native") {
  readerPreview(content: readerPreviewHTML, mode: .native)
}

#Preview("Reader - Native, Largest Text") {
  readerPreview(content: readerPreviewHTML, mode: .native)
    .dynamicTypeSize(.accessibility5)
}
