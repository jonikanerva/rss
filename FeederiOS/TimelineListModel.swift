import Foundation
import OSLog
import Observation
import SwiftData

private let logger = Logger(subsystem: "com.calmdonut.feeder", category: "TimelineListModel")

/// The inputs whose change means that the iPhone shows another article list.
nonisolated struct TimelineQuery: Equatable, Sendable {
  let scope: EntryScope
  let showRead: Bool
  let cutoffDate: Date
  /// Changes after the data of a previous account is deleted, so the list
  /// loads again.
  let accountDataVersion: Int
  /// Narrows the list and never changes its order.
  let search: ArticleSearchTerm?
}

/// Owns the loaded window of the iPhone article list: a prefix of the
/// canonical order in keyset pages, so nothing is reordered or hidden
/// (`VISION.md → Core Principles`). A fetch result whose window changed during
/// the fetch does not apply.
@MainActor
@Observable
final class TimelineListModel {
  static let pageSize = 100
  /// The append trigger row sits this many rows before the end of the window,
  /// so the next page usually lands before the user reaches the bottom.
  static let appendTriggerMargin = 20
  static let searchTypingPause: Duration = .milliseconds(200)

  private(set) var sections: [EntryListSection] = []
  private(set) var phase: FetchPhase = .pending
  private(set) var hasMore = false
  /// The unread rows of the window, one side of the read-overlay prune of
  /// `TimelineState`.
  private(set) var renderedUnreadIDs: Set<Int> = []
  /// Changes when new feeds arrive while no warm runs and no warm is owed.
  /// The list then runs `warmFavicons(into:)`. A change cancels the previous
  /// warm, so it must not change while an owed warm has not started.
  private(set) var faviconWarmVersion = 0
  /// The row whose appearance asks for the next page. `nil` when no page is
  /// left.
  private(set) var appendTriggerID: PersistentIdentifier?
  /// Stays in the window whatever the filter says, so the open article keeps
  /// its row. A change takes effect at the next fetch.
  var pinnedFeedbinEntryID: Int?
  /// The text of the search field. It lives here and not in the view, so it
  /// stays while an article covers the list.
  var searchText = ""
  /// The term of the shown list: `searchText` after the typing pause. The
  /// caller puts it in the `TimelineQuery`. It is never logged.
  private(set) var searchTerm: ArticleSearchTerm?

  @ObservationIgnored
  private let reader: DataReader
  @ObservationIgnored
  private var allEntryIDs: [PersistentIdentifier] = []
  @ObservationIgnored
  private var query: TimelineQuery?
  /// Bumps at each `show`, so a fetch of an older window does not apply.
  @ObservationIgnored
  private var generation = 0
  /// The newest refresh version that a fetch covers.
  @ObservationIgnored
  private var consumedRefreshVersion = 0
  /// The newest refresh version that the owner asked for.
  @ObservationIgnored
  private var requestedRefreshVersion = 0
  @ObservationIgnored
  private var appendTask: Task<Void, Never>?
  @ObservationIgnored
  private var appendTaskID: UUID?
  /// The feeds handed to the favicon warm: loaded, in a warm, or pending in
  /// `unwarmedFeedIDs`. A result that changes the rows hands over only its
  /// feeds outside this set.
  @ObservationIgnored
  private var handedOverFeedIDs: Set<Int> = []
  /// Feeds that wait for a warm; `warmFavicons(into:)` states when they load.
  @ObservationIgnored
  private(set) var unwarmedFeedIDs: Set<Int> = []
  @ObservationIgnored
  private var faviconWarmPhase = FaviconWarmPhase.idle

  init(reader: DataReader) {
    self.reader = reader
  }

  // MARK: - Window

  /// Replace the window with the first page of `query`. A refresh that the
  /// owner asked for during the fetch runs after it. The list shows again when
  /// the user goes back from an article; a resolved window of the same query
  /// then stays, with its appended pages, and only an owed refresh runs.
  func show(_ query: TimelineQuery, refreshVersion: Int) async {
    if query == self.query, phase == .resolved {
      await refresh(version: refreshVersion)
      return
    }
    generation &+= 1
    let generation = generation
    appendTask?.cancel()
    appendTask = nil
    appendTaskID = nil
    self.query = query
    phase = .pending
    sections = []
    allEntryIDs = []
    renderedUnreadIDs = []
    handedOverFeedIDs = []
    unwarmedFeedIDs = []
    hasMore = false
    appendTriggerID = nil
    consumedRefreshVersion = refreshVersion
    requestedRefreshVersion = refreshVersion
    guard let result = await fetch(query, window: .firstPage(limit: Self.pageSize)) else {
      guard !Task.isCancelled, generation == self.generation else { return }
      phase = .failed
      return
    }
    guard generation == self.generation else { return }
    apply(result)
    phase = .resolved
    if requestedRefreshVersion != consumedRefreshVersion {
      await runRefresh()
    }
  }

  /// Read the window again after a committed write. A version that a fetch
  /// already covers is skipped. During the first page the refresh waits for
  /// `show(_:refreshVersion:)`, which runs it after the page.
  func refresh(version: Int) async {
    requestedRefreshVersion = version
    guard phase != .pending, version != consumedRefreshVersion else { return }
    await runRefresh()
  }

  private func runRefresh() async {
    guard let query else { return }
    let generation = generation
    while !Task.isCancelled, generation == self.generation {
      let version = requestedRefreshVersion
      guard let cursor = entryListCursor(of: sections) else {
        await reloadFirstPage(query, generation: generation, version: version)
        return
      }
      let window = EntryListWindow.atOrAbove(cursor)
      guard let result = await fetch(query, window: window) else { return }
      guard generation == self.generation else { return }
      switch windowRefreshDecision(
        fetchStart: cursor, current: entryListCursor(of: sections), window: window, result: result)
      {
      case .retry:
        continue
      case .firstPage:
        await reloadFirstPage(query, generation: generation, version: version)
        return
      case .apply:
        apply(result)
        phase = .resolved
        consumedRefreshVersion = version
        guard requestedRefreshVersion != version else { return }
      }
    }
  }

  /// Every loaded row left the filter, or no row was loaded. The rows below
  /// the window show instead of a false "No Articles".
  private func reloadFirstPage(_ query: TimelineQuery, generation: Int, version: Int) async {
    guard let result = await fetch(query, window: .firstPage(limit: Self.pageSize)) else { return }
    guard generation == self.generation else { return }
    apply(result)
    phase = .resolved
    consumedRefreshVersion = version
  }

  /// The trigger row appeared. One append runs at a time.
  func requestAppend() {
    guard hasMore, appendTask == nil else { return }
    let id = UUID()
    appendTaskID = id
    appendTask = Task {
      await appendNextPage()
      if appendTaskID == id {
        appendTask = nil
        appendTaskID = nil
      }
    }
  }

  /// Load one page below the window. The page applies only while the window
  /// still ends at the row that the page starts after.
  func appendNextPage() async {
    guard let query, let cursor = entryListCursor(of: sections) else { return }
    let generation = generation
    guard let page = await fetch(query, window: .after(cursor, limit: Self.pageSize)) else { return }
    guard generation == self.generation,
      appendPageApplies(fetchStart: cursor, current: entryListCursor(of: sections))
    else { return }
    let current = EntryListFetchResult(
      sections: sections, allEntryIDs: allEntryIDs, distinctFeedIDs: [],
      renderedUnreadFeedbinEntryIDs: renderedUnreadIDs, hasMore: hasMore)
    apply(current.appending(page))
  }

  // MARK: - Search

  /// Commits `searchText` after the typing pause. A cleared field commits at
  /// once. A cancel during the pause commits nothing.
  func commitSearchTextAfterPause() async {
    if ArticleSearchTerm(searchText) != nil {
      try? await Task.sleep(for: Self.searchTypingPause)
      guard !Task.isCancelled else { return }
    }
    commitSearchText()
  }

  func commitSearchText() {
    let typed = ArticleSearchTerm(searchText)
    if typed != searchTerm { searchTerm = typed }
  }

  // MARK: - Favicons

  /// Load the favicons of the pending feeds, one warm at a time: feeds that
  /// arrive during a warm join its next round. Feeds that a failed or
  /// cancelled warm did not load stay pending, so the next run loads them:
  /// the list runs the warm again when it appears again.
  func warmFavicons(into faviconStore: FaviconStore) async {
    guard faviconWarmPhase != .running else { return }
    faviconWarmPhase = .running
    defer { faviconWarmPhase = .idle }
    while !unwarmedFeedIDs.isEmpty {
      let feedIDs = unwarmedFeedIDs
      unwarmedFeedIDs = []
      let isLoaded = await faviconStore.ensureLoaded(feedIDs: feedIDs) { [reader] ids in
        try await reader.fetchFaviconData(feedbinFeedIDs: ids)
      }
      guard isLoaded else {
        unwarmedFeedIDs.formUnion(feedIDs)
        return
      }
    }
  }

  // MARK: - Fetch and apply

  /// `nil` on a failed or cancelled fetch. A failure is logged once here.
  private func fetch(_ query: TimelineQuery, window: EntryListWindow) async -> EntryListFetchResult? {
    do {
      return try await reader.fetchEntrySections(
        scope: query.scope, showRead: query.showRead, cutoffDate: query.cutoffDate, search: query.search,
        pinnedFeedbinEntryID: pinnedFeedbinEntryID, window: window)
    } catch is CancellationError {
      return nil
    } catch {
      logger.error("Article-list fetch failed for \(query.scope.logDescription, privacy: .private)")
      return nil
    }
  }

  private func apply(_ result: EntryListFetchResult) {
    if result.sections != sections {
      sections = result.sections
      let newFeedIDs = result.distinctFeedIDs.subtracting(handedOverFeedIDs)
      if !newFeedIDs.isEmpty {
        if faviconWarmPhase == .idle {
          faviconWarmPhase = .scheduled
          faviconWarmVersion &+= 1
        }
        handedOverFeedIDs.formUnion(newFeedIDs)
        unwarmedFeedIDs.formUnion(newFeedIDs)
      }
    }
    allEntryIDs = result.allEntryIDs
    if result.renderedUnreadFeedbinEntryIDs != renderedUnreadIDs {
      renderedUnreadIDs = result.renderedUnreadFeedbinEntryIDs
    }
    hasMore = result.hasMore
    let triggerID = appendTriggerIndex(fetchedCount: result.allEntryIDs.count, margin: Self.appendTriggerMargin)
      .flatMap { result.hasMore ? result.allEntryIDs[$0] : nil }
    if triggerID != appendTriggerID { appendTriggerID = triggerID }
  }
}

/// `scheduled`: the warm version changed, and its warm has not started yet.
private enum FaviconWarmPhase {
  case idle, scheduled, running
}
