import os
import os.signpost

// MARK: - Shared OSSignposter

/// Shared `OSSignposter` for every `PerformanceSignpostName` signpost. The
/// category is `.pointsOfInterest`, so Instruments surfaces the signposts with
/// no extra configuration, and the subsystem matches the rest of the app
/// (`STACK.md § 8`).
///
/// `OSSignposter` does no work when no profiler is attached, so the calls need
/// no `#if DEBUG` gating. `nonisolated`, because the render path crosses
/// MainActor and a detached task.
nonisolated let perfSignposter = OSSignposter(
  subsystem: "com.calmdonut.feeder",
  category: .pointsOfInterest
)

// MARK: - Signpost names

/// Add or remove a name only together with its row in
/// `STACK.md § 4 → Signposts`. `nonisolated`, because callers cross MainActor
/// and nonisolated actor contexts interchangeably.
nonisolated enum PerformanceSignpostName {
  /// Sidebar selection commit → the article list's task fires. Measures the
  /// SwiftUI commit cost of a sidebar move.
  static let sidebarClick: StaticString = "sidebar-click"
  /// Article-row selection commit → the detail pane's task fires. Measures the
  /// SwiftUI commit cost of a row selection.
  static let articleClick: StaticString = "article-click"
  /// Render task start → the `renderedHTML` write, just before the web view
  /// loads it. Measures the off-MainActor render alone, without the
  /// click-to-task latency.
  static let detailRender: StaticString = "detail-render"

  // MARK: - Read-starvation instrumentation
  //
  // Four intervals that attribute one question: does a dense sync-page write
  // burst saturate the shared SwiftData coordinator and starve the article-list
  // read? The signposts do not change production behaviour.

  /// How long the article-list read takes on the reader actor. Windowed
  /// against `writePersistPage`, it separates the under-burst read cost from
  /// the at-rest baseline.
  static let readFetchSections: StaticString = "read-fetch-sections"
  /// The read of one article for the iPhone reader on the reader actor.
  static let readArticleContent: StaticString = "read-article-content"
  /// End of the navigation debounce → sections replaced: how long the article
  /// list shows its blank window, and how much of that overlaps an active
  /// persist.
  static let structuralReload: StaticString = "structural-reload"
  /// One sync-page network GET. The GET of a page starts only after the
  /// persist of the page before it.
  static let netFetchPage: StaticString = "net-fetch-page"
  /// One sync-page persist. Windowed against `readFetchSections`, it shows
  /// whether a persist delays the article-list read.
  static let writePersistPage: StaticString = "write-persist-page"

  // MARK: - Structural-reload sub-cost split
  //
  // Finer signposts that split the non-fetch portion of `structuralReload`
  // across the individual MainActor operations.

  /// The row structural-equality walk on MainActor, which compares each row
  /// field by field.
  static let reloadDiff: StaticString = "reload-diff"
  /// The state assignment that marks the view dirty. The `List` render and
  /// layout that follow are the `structuralReload` residual once the named
  /// sub-intervals are subtracted.
  static let reloadStateAssign: StaticString = "reload-state-assign"
  /// The scroll-anchor capture and compensation (`STACK.md § 4 → Signposts`).
  static let scrollAnchor: StaticString = "scroll-anchor"
  /// The viewport read that picks the row Tab selects in the article list.
  static let tabSelect: StaticString = "tab-select"
  /// Preference change → the next `ContentView` render pass. Isolates the
  /// whole-split-view re-evaluation one reload triggers.
  static let contentViewReeval: StaticString = "contentview-reeval"
  /// One row-body evaluation. Counting the events inside a `structuralReload`
  /// window shows whether the `List` rebuilds every row or only the visible
  /// ones.
  static let rowBodyBuild: StaticString = "row-body-build"
  /// The delete of the previous account's feeds and entries on the writer
  /// actor when the Feedbin account changes.
  static let accountReset: StaticString = "account-reset"
  /// The store write of a Mark as Unread on the writer actor.
  static let markUnread: StaticString = "mark-unread"
  /// One read-state routine: the push, the unread-IDs request, and the store
  /// write on the writer actor.
  static let readStateRefresh: StaticString = "read-state-refresh"
  /// The `UserDefaults` write of one accepted read or unread intent on the
  /// main actor.
  static let readIntentQueue: StaticString = "read-intent-queue"
  /// One write of downloaded feed icons on the writer actor.
  static let feedIconWrite: StaticString = "feed-icon-write"
  /// The reload of the missing favicons of one favicon cache.
  static let faviconReload: StaticString = "favicon-reload"
  /// The first load of new favicons into one favicon cache.
  static let faviconLoad: StaticString = "favicon-load"
  /// A read of the local taxonomy on the writer actor: before a read of
  /// iCloud, and before and after a user edit of the taxonomy.
  static let taxonomySnapshot: StaticString = "taxonomy-snapshot"
  /// The apply of a taxonomy value from iCloud on the writer actor.
  static let taxonomyApply: StaticString = "taxonomy-apply"
  /// The apply of fetched category assignment records on the writer actor.
  static let categoryAssignmentApply: StaticString = "category-assignment-apply"
  /// A read of the copy rows that wait for iCloud, on the writer actor.
  static let categoryAssignmentQueue: StaticString = "category-assignment-queue"
  /// A store write of the category assignment sync on the writer actor.
  static let categoryAssignmentWrite: StaticString = "category-assignment-write"
}
