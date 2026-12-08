import SwiftData
import SwiftUI

/// One row of the iPhone article list, rendered from its `EntryRowDTO`
/// snapshot with no store access. The text uses the system text styles, so it
/// follows Dynamic Type, and the row grows with its text. The read overlays of
/// the window dim a row that the user opened and undim a row that the user
/// marked unread before the store write lands.
struct ArticleRowView: View {
  let row: EntryRowDTO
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
    VStack(alignment: .leading, spacing: 4) {
      HStack(alignment: .firstTextBaseline) {
        Text(row.title ?? "Untitled")
          .font(.headline)
          .fontWeight(isRead ? .regular : .semibold)
          .foregroundStyle(isRead ? .secondary : .primary)
          .lineLimit(3)
        Spacer(minLength: 8)
        Text(row.formattedPublishedTime)
          .font(.footnote)
          .foregroundStyle(.secondary)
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
          .foregroundStyle(.secondary)
          .lineLimit(3)
      }
    }
    .padding(.vertical, 4)
    .accessibilityElement(children: .combine)
    .accessibilityLabel(isRead ? (row.title ?? "Untitled") : "Unread, \(row.title ?? "Untitled")")
  }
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
      ArticleRowView(row: row)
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

@MainActor
private func previewRows() -> [EntryRowDTO] {
  let ids = PreviewSupport.mintEntryIdentifiers(count: 3)
  let published = Date(timeIntervalSince1970: 1_789_560_000)
  return [
    EntryRowDTO(
      persistentID: ids[0], feedbinEntryID: 1, title: "Apple unveils a new chip with record performance",
      url: "https://example.com/1", formattedPublishedTime: "09.30", displayDomain: "theverge.com",
      excerpt: "The company says the chip is its fastest yet, and it ships in the Mac Studio later this year.",
      isRead: false, publishedAt: published, feedFeedbinID: 1, feedInitial: "T"),
    EntryRowDTO(
      persistentID: ids[1], feedbinEntryID: 2, title: "A read article keeps its place in the timeline",
      url: "https://example.com/2", formattedPublishedTime: "08.15", displayDomain: "example.com",
      excerpt: "Read rows show in a quieter style.", isRead: true, publishedAt: published, feedFeedbinID: 1,
      feedInitial: "E"),
    EntryRowDTO(
      persistentID: ids[2], feedbinEntryID: 3, title: nil, url: "", formattedPublishedTime: "07.00",
      displayDomain: nil, excerpt: "", isRead: false, publishedAt: published, feedFeedbinID: nil, feedInitial: "?"),
  ]
}

#Preview("Rows") {
  NavigationStack {
    List(previewRows()) { row in
      ArticleRowLink(row: row, onToggleRead: { _ in })
    }
    .listStyle(.plain)
  }
}

#Preview("Rows - Largest Text") {
  NavigationStack {
    List(previewRows()) { row in
      ArticleRowLink(row: row, onToggleRead: { _ in })
    }
    .listStyle(.plain)
  }
  .dynamicTypeSize(.accessibility5)
}
