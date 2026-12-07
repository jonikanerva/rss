import SwiftData

/// One screen of the iPhone reading stack: the article list of a sidebar
/// scope, or one article. An article carries the row that opened it, so the
/// push and the article header read no store.
nonisolated enum ReadingRoute: Hashable {
  case scope(SidebarSelection)
  case article(EntryRowDTO)
}

/// The navigation path of the iPhone reading stack. System Back and the edge
/// swipe pop one route at a time: popping the article keeps the scope, and
/// popping the scope clears it.
nonisolated enum ReadingPath {
  /// The scope of the open article list, or `nil` on the scope list.
  static func scope(in path: [ReadingRoute]) -> SidebarSelection? {
    for route in path {
      if case .scope(let selection) = route { return selection }
    }
    return nil
  }

  /// The row of the open article, or `nil` when no article is open.
  static func articleRow(in path: [ReadingRoute]) -> EntryRowDTO? {
    for route in path.reversed() {
      if case .article(let row) = route { return row }
    }
    return nil
  }

  /// The open article, or `nil` when no article is open.
  static func article(in path: [ReadingRoute]) -> PersistentIdentifier? {
    articleRow(in: path)?.persistentID
  }

  /// The path without its article, so the article list of its scope shows.
  static func closingArticle(_ path: [ReadingRoute]) -> [ReadingRoute] {
    path.filter {
      if case .article = $0 { return false }
      return true
    }
  }

  /// The path without its article when a purge deleted that article, so no
  /// screen shows it. Otherwise the path stays.
  static func closingArticle(_ path: [ReadingRoute], deleted: Set<PersistentIdentifier>) -> [ReadingRoute] {
    guard let article = article(in: path), deleted.contains(article) else { return path }
    return closingArticle(path)
  }
}

/// The read state of the open article. The row of the route is a snapshot of
/// the tap, so the sidebar snapshot gives the stored state once it exists.
nonisolated enum OpenArticleReadState {
  /// The stored state that the reader toolbar shows under the read overlays.
  /// An overlay ID leaves only when the snapshot shows its new state, so the
  /// toolbar keeps that state.
  static func storeIsRead(of row: EntryRowDTO, snapshot: UnreadCountsSnapshot, hasSnapshot: Bool) -> Bool {
    hasSnapshot ? !snapshot.unreadFeedbinEntryIDs.contains(row.feedbinEntryID) : row.isRead
  }

  /// The stored state for the read intent of the open. The article is unread
  /// when the row or the snapshot shows it unread: a new row can show before
  /// the snapshot holds it.
  static func opensAsRead(_ row: EntryRowDTO, snapshot: UnreadCountsSnapshot) -> Bool {
    row.isRead && !snapshot.unreadFeedbinEntryIDs.contains(row.feedbinEntryID)
  }
}
