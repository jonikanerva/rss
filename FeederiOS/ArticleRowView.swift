import SwiftData
import SwiftUI
import UIKit

/// One iPhone article row, rendered from its `EntryRowDTO` snapshot and the
/// pre-decoded favicon, with no store access. It has no fixed height: it grows
/// with Dynamic Type. The favicon box scales with the title style up to a
/// limit, so it stays beside the first title line and leaves the title its
/// width at the accessibility sizes.
struct ArticleRowView: View {
  let row: EntryRowDTO
  let faviconImage: PlatformImage?
  @Environment(\.pendingReadIDs)
  private var pendingReadIDs
  @Environment(\.pendingUnreadIDs)
  private var pendingUnreadIDs
  @ScaledMetric(relativeTo: .headline)
  private var faviconSize: CGFloat = 24
  @ScaledMetric(relativeTo: .headline)
  private var faviconTopPadding: CGFloat = 2

  private var isRead: Bool {
    effectiveIsRead(
      feedbinEntryID: row.feedbinEntryID, storeIsRead: row.isRead,
      pendingRead: pendingReadIDs, pendingUnread: pendingUnreadIDs)
  }

  private var faviconSide: CGFloat { min(faviconSize, ArticleRowLayout.faviconMaxSize) }

  var body: some View {
    HStack(alignment: .top, spacing: ArticleRowLayout.faviconSpacing) {
      // The favicon is decorative: the row label names the article.
      FaviconView(
        image: faviconImage, fallbackLetter: row.feedInitial,
        fallbackFont: .system(size: faviconSide / 2, weight: .bold)
      )
      .frame(width: faviconSide, height: faviconSide)
      .padding(.top, faviconTopPadding)
      .accessibilityHidden(true)

      VStack(alignment: .leading, spacing: ArticleRowLayout.lineSpacing) {
        HStack(alignment: .firstTextBaseline, spacing: ArticleRowLayout.titleTimeSpacing) {
          Text(row.title ?? "Untitled")
            .font(.headline)
            .fontWeight(isRead ? .regular : .semibold)
            .foregroundStyle(isRead ? .tertiary : .primary)
            .lineLimit(3)
          Spacer(minLength: 0)
          Text(row.formattedPublishedTime)
            .font(.footnote)
            .foregroundStyle(.tertiary)
        }
        if let domain = row.displayDomain, !domain.isEmpty {
          Text(domain.lowercased())
            .font(.footnote)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }
        if !row.excerpt.isEmpty {
          Text(row.excerpt)
            .font(.subheadline)
            .foregroundStyle(.tertiary)
            .lineLimit(3)
        }
      }
    }
    .padding(.vertical, ArticleRowLayout.verticalPadding)
    .accessibilityElement(children: .combine)
    .accessibilityLabel(isRead ? (row.title ?? "Untitled") : "Unread, \(row.title ?? "Untitled")")
  }
}

/// The spacing of the iPhone article row, in points. The vertical padding adds
/// to the system row insets of the `List`.
private enum ArticleRowLayout {
  static let faviconMaxSize: CGFloat = 40
  static let faviconSpacing: CGFloat = 12
  static let lineSpacing: CGFloat = 6
  static let titleTimeSpacing: CGFloat = 8
  static let verticalPadding: CGFloat = 8
}

/// The SF Symbols of the read state. An unread article shows the outline
/// checkmark, which also marks it read, and a read article shows the filled
/// checkmark, which marks it unread. Mark All as Read uses the outline
/// checkmark too, so one symbol means "make read".
enum ReadStateSymbol {
  static let markRead = "checkmark.circle"
  static let markUnread = "checkmark.circle.fill"
}

/// The label of the action that toggles the read state of one article.
struct ToggleReadLabel: View {
  let isRead: Bool

  var body: some View {
    if isRead {
      Label("Mark as Unread", systemImage: ReadStateSymbol.markUnread)
    } else {
      Label("Mark as Read", systemImage: ReadStateSymbol.markRead)
    }
  }
}

/// The link of an article that Open in Browser opens and Share shares: only
/// an http or https link, as for a link inside the article (`STACK.md § 8`).
nonisolated func browserURL(forEntryLink storedLink: String) -> URL? {
  entryLinkURL(from: storedLink).flatMap { ArticleResourcePolicy.allowsLinkOpen($0) ? $0 : nil }
}

/// Shares the link of an article with the system share sheet. Without a link
/// that `browserURL(forEntryLink:)` accepts, the action shows disabled. The
/// preview carries the title, so the share sheet does not fetch the link
/// metadata from the article site.
struct ShareArticleLink: View {
  let link: URL?
  let title: String?

  var body: some View {
    if let link {
      ShareLink(item: link, preview: SharePreview(title ?? "Untitled")) {
        label
      }
    } else {
      Button {
      } label: {
        label
      }
      .disabled(true)
    }
  }

  private var label: some View {
    Label("Share", systemImage: "square.and.arrow.up")
  }
}

/// The tappable row: it opens the article, and its leading swipe and its
/// context menu toggle the read state. The context menu also shares the
/// article link.
struct ArticleRowLink: View {
  let row: EntryRowDTO
  let faviconImage: PlatformImage?
  let onToggleRead: (EntryRowDTO) -> Void
  @Environment(\.pendingReadIDs)
  private var pendingReadIDs
  @Environment(\.pendingUnreadIDs)
  private var pendingUnreadIDs

  private var isRead: Bool {
    effectiveIsRead(
      feedbinEntryID: row.feedbinEntryID, storeIsRead: row.isRead,
      pendingRead: pendingReadIDs, pendingUnread: pendingUnreadIDs)
  }

  var body: some View {
    NavigationLink(value: ReadingRoute.article(row)) {
      ArticleRowView(row: row, faviconImage: faviconImage)
    }
    .swipeActions(edge: .leading, allowsFullSwipe: true) {
      // Swipe actions apply the fill variant to every symbol, which would
      // show the read symbol for an unread article.
      toggleReadButton
        .environment(\.symbolVariants, .none)
        .tint(.blue)
    }
    .contextMenu {
      toggleReadButton
      ShareArticleLink(link: browserURL(forEntryLink: row.url), title: row.title)
      if let url = browserURL(forEntryLink: row.url) {
        Link(destination: url) {
          Label("Open in Browser", systemImage: "safari")
        }
      }
    }
  }

  private var toggleReadButton: some View {
    Button {
      onToggleRead(row)
    } label: {
      ToggleReadLabel(isRead: isRead)
    }
  }
}

// MARK: - Previews

/// A drawn stand-in favicon, so the previews cover the favicon-image state
/// next to the feed-initial fallback.
@MainActor
private func previewFavicon() -> UIImage {
  UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { context in
    UIColor.systemIndigo.setFill()
    context.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
    UIColor.white.setFill()
    context.fill(CGRect(x: 6, y: 6, width: 12, height: 12))
  }
}

private enum PreviewRow {
  case unread, read, noFavicon, longTitle, untitled
}

@MainActor
private func previewRow(_ kind: PreviewRow, id: PersistentIdentifier) -> EntryRowDTO {
  let published = Date(timeIntervalSince1970: 1_789_560_000)
  switch kind {
  case .unread:
    return EntryRowDTO(
      persistentID: id, feedbinEntryID: 1, title: "Apple unveils a new chip with record performance",
      url: "https://example.com/1", formattedPublishedTime: "09.30", displayDomain: "theverge.com",
      excerpt: "The company says the chip is its fastest yet, and it ships in the Mac Studio later this year.",
      isRead: false, publishedAt: published, feedFeedbinID: 1, feedInitial: "T")
  case .read:
    return EntryRowDTO(
      persistentID: id, feedbinEntryID: 2, title: "A read article keeps its place in the timeline",
      url: "https://example.com/2", formattedPublishedTime: "08.15", displayDomain: "example.com",
      excerpt: "Read rows show in a quieter style.", isRead: true, publishedAt: published, feedFeedbinID: 1,
      feedInitial: "E")
  case .noFavicon:
    return EntryRowDTO(
      persistentID: id, feedbinEntryID: 3, title: "A feed without a favicon shows its initial",
      url: "https://example.com/3", formattedPublishedTime: "07.45", displayDomain: "arstechnica.com",
      excerpt: "The initial sits in the same box as a favicon, so the text column does not move.",
      isRead: false, publishedAt: published, feedFeedbinID: 2, feedInitial: "A")
  case .longTitle:
    return EntryRowDTO(
      persistentID: id, feedbinEntryID: 4,
      title:
        "A very long article title that wraps onto a second line and a third line before it reaches the end of "
        + "the line limit of the row",
      url: "https://example.com/4", formattedPublishedTime: "07.10",
      displayDomain: "a-very-long-subdomain.of-an-example-publication.example.com",
      excerpt:
        "A long summary also stops at its line limit. The rest of the summary does not show in the list, and "
        + "the row ends after the third line of the summary, whatever the length of the text.",
      isRead: false, publishedAt: published, feedFeedbinID: 1, feedInitial: "T")
  case .untitled:
    return EntryRowDTO(
      persistentID: id, feedbinEntryID: 5, title: nil, url: "", formattedPublishedTime: "07.00",
      displayDomain: nil, excerpt: "", isRead: false, publishedAt: published, feedFeedbinID: nil, feedInitial: "?")
  }
}

/// Feed 1 has a favicon. Feed 2 and a row with no feed show the initial.
@MainActor
private func previewList(_ kinds: [PreviewRow]) -> some View {
  let ids = PreviewSupport.mintEntryIdentifiers(count: kinds.count)
  let favicon = previewFavicon()
  let rows = zip(kinds, ids).map { previewRow($0, id: $1) }
  return NavigationStack {
    List(rows) { row in
      ArticleRowLink(row: row, faviconImage: row.feedFeedbinID == 1 ? favicon : nil, onToggleRead: { _ in })
    }
    .listStyle(.plain)
  }
}

#Preview("Row - Unread") {
  previewList([.unread])
}

#Preview("Row - Read") {
  previewList([.read])
}

#Preview("Row - No Favicon") {
  previewList([.noFavicon, .untitled])
}

#Preview("Row - Long Title") {
  previewList([.longTitle])
}

#Preview("Rows") {
  previewList([.unread, .read, .noFavicon, .longTitle, .untitled])
}

#Preview("Rows - Largest Text") {
  previewList([.unread, .read, .noFavicon, .longTitle, .untitled])
    .dynamicTypeSize(.accessibility5)
}

#Preview("Rows - Dark") {
  previewList([.unread, .read, .noFavicon, .longTitle, .untitled])
    .preferredColorScheme(.dark)
}
