import SwiftData

/// One screen of the iPhone reading stack: the article list of a sidebar
/// scope, or one article.
nonisolated enum ReadingRoute: Hashable {
  case scope(SidebarSelection)
  case article(PersistentIdentifier)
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

  /// The open article, or `nil` when no article is open.
  static func article(in path: [ReadingRoute]) -> PersistentIdentifier? {
    for route in path.reversed() {
      if case .article(let id) = route { return id }
    }
    return nil
  }

  /// The path without its article, so the article list of its scope shows.
  static func closingArticle(_ path: [ReadingRoute]) -> [ReadingRoute] {
    path.filter {
      if case .article = $0 { return false }
      return true
    }
  }

  /// The path without its article when a purge deleted that article, so no
  /// screen reads its model. Otherwise the path stays.
  static func closingArticle(_ path: [ReadingRoute], deleted: Set<PersistentIdentifier>) -> [ReadingRoute] {
    guard let article = article(in: path), deleted.contains(article) else { return path }
    return closingArticle(path)
  }
}
