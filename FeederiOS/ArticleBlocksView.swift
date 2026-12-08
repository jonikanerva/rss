import SwiftUI
import UIKit

/// The native reader body of the iPhone: the stored article blocks in system
/// text styles, so the text follows Dynamic Type. A link opens only under the
/// link rule of `ArticleResourcePolicy`, and an image loads only through
/// `ArticleImageSession` (`STACK.md § 8`).
struct ArticleBlocksView: View {
  let blocks: [ArticleBlock]

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
        blockView(block)
      }
    }
    .environment(
      \.openURL,
      OpenURLAction { url in
        ArticleResourcePolicy.allowsLinkOpen(url) ? .systemAction : .discarded
      })
  }

  @ViewBuilder
  private func blockView(_ block: ArticleBlock) -> some View {
    switch block {
    case .paragraph(let text):
      Text(inline(text))
        .font(.body)
    case .heading(let level, let text):
      Text(inline(text))
        .font(headingFont(level))
        .accessibilityAddTraits(.isHeader)
        .padding(.top, level <= 2 ? 8 : 4)
    case .image(let url, let alt):
      if ArticleResourcePolicy.imageURL(url) != nil {
        ArticleBlockImage(source: url, alt: alt)
      }
    case .codeBlock(let code):
      Text(code.trimmingCharacters(in: .whitespacesAndNewlines))
        .font(.body.monospaced())
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
    case .list(let ordered, let items):
      VStack(alignment: .leading, spacing: 6) {
        ForEach(Array(items.enumerated()), id: \.offset) { index, item in
          HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(ordered ? "\(index + 1)." : "•")
              .foregroundStyle(.secondary)
              .accessibilityHidden(!ordered)
            Text(inline(item))
          }
          .font(.body)
        }
      }
    case .blockquote(let text):
      Text(inline(text))
        .font(.body)
        .foregroundStyle(.secondary)
        .padding(.leading, 12)
        .overlay(alignment: .leading) {
          RoundedRectangle(cornerRadius: 1)
            .fill(Color.secondary.opacity(0.3))
            .frame(width: 3)
        }
    case .divider:
      Divider()
        .padding(.vertical, 4)
    }
  }

  private func headingFont(_ level: Int) -> Font {
    switch level {
    case 1: .title.bold()
    case 2: .title2.bold()
    case 3: .title3.bold()
    default: .headline
    }
  }

  /// The blocks hold inline Markdown. Text that does not parse shows as plain
  /// text.
  private func inline(_ markdown: String) -> AttributedString {
    (try? AttributedString(markdown: markdown)) ?? AttributedString(markdown)
  }
}

/// One article image. `AsyncImage` cannot take a session, and the shared
/// session stores cookies and a disk cache.
private struct ArticleBlockImage: View {
  let source: String
  let alt: String
  @State
  private var phase: Phase = .loading

  private enum Phase {
    case loading
    case loaded(UIImage)
    case failed
  }

  var body: some View {
    Group {
      switch phase {
      case .loaded(let image):
        Image(uiImage: image)
          .resizable()
          .aspectRatio(contentMode: .fit)
          .clipShape(RoundedRectangle(cornerRadius: 6))
          .accessibilityLabel(alt)
          // An empty alt text marks a decorative image, as in HTML.
          .accessibilityHidden(alt.isEmpty)
      case .failed:
        EmptyView()
      case .loading:
        RoundedRectangle(cornerRadius: 6)
          .fill(Color.secondary.opacity(0.08))
          .frame(height: 200)
          .overlay { ProgressView() }
          .accessibilityHidden(true)
      }
    }
    .task(id: source) {
      phase = .loading
      let data = await ArticleImageSession.reader.imageData(from: source)
      guard !Task.isCancelled else { return }
      phase = data.flatMap(UIImage.init(data:)).map(Phase.loaded) ?? .failed
    }
  }
}

// MARK: - Previews

// No image block: a preview must not load a remote resource.
#Preview("Article Blocks") {
  ScrollView {
    ArticleBlocksView(blocks: [
      .heading(level: 1, text: "Sample Article Title"),
      .paragraph(text: "This is a paragraph with **bold**, *italic*, and a [link](https://example.com)."),
      .heading(level: 2, text: "A Subheading"),
      .list(ordered: false, items: ["First item", "Second item with **bold**"]),
      .blockquote(text: "This is a blockquote with *emphasis*."),
      .codeBlock(code: "let x = 42"),
      .divider,
      .list(ordered: true, items: ["Step one", "Step two"]),
    ])
    .padding()
  }
}

#Preview("Article Blocks - Largest Text") {
  ScrollView {
    ArticleBlocksView(blocks: [
      .heading(level: 1, text: "Sample Article Title"),
      .paragraph(text: "This is a paragraph with **bold** and a [link](https://example.com)."),
    ])
    .padding()
  }
  .dynamicTypeSize(.accessibility5)
}
