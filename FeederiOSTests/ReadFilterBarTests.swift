import Foundation
import Testing

@testable import Feeder

/// Pins the rules of the iPhone bottom bar and its Read/Unread filter: which
/// scope rows show in each mode, the badge of each row, the empty state, when
/// Mark All as Read is enabled, which actions of the article bar apply, and
/// the symbols of the read state.
@MainActor
@Suite("iPhone read filter bar")
struct ReadFilterBarTests {
  /// Apple has unread articles and AI has none. The Technology folder holds
  /// both. The Media folder and World News have no unread article.
  private static let counts = SidebarBadgeCounts(
    snapshot: UnreadCountsSnapshot(
      categoryCounts: ["apple": 2], folderCounts: ["technology": 2], unreadFeedbinEntryIDs: [1, 2, 3],
      unreadIDByCategory: ["apple": [1, 2]], unreadIDByFolder: ["technology": [1, 2]], totalUnread: 3),
    pendingReadIDs: [])

  private static func rowFilter(
    _ filter: ArticleFilter, counts: SidebarBadgeCounts = counts, hasCounts: Bool = true
  ) -> ScopeRowFilter {
    ScopeRowFilter(filter: filter, counts: counts, hasCounts: hasCounts)
  }

  private static let nothingUnread = SidebarBadgeCounts(snapshot: .empty, pendingReadIDs: [])

  // MARK: - Unread mode

  @Test
  func unreadModeHidesAFolderWithNoUnreadArticle() {
    #expect(Self.rowFilter(.unread).showsFolder("media") == false)
  }

  /// The folder count counts each unread article of the categories in the
  /// folder, because `DataWriter` moves `primaryFolder` with its category.
  @Test
  func unreadModeShowsAFolderWhoseCategoriesHaveUnreadArticles() {
    #expect(Self.rowFilter(.unread).showsFolder("technology"))
  }

  @Test
  func unreadModeShowsOnlyCategoriesWithUnreadArticles() {
    let filter = Self.rowFilter(.unread)
    #expect(filter.showsCategory("apple"))
    #expect(filter.showsCategory("ai") == false)
    #expect(filter.showsCategory("world") == false)
  }

  @Test
  func unreadModeShowsTheUnreadCountOfEachShownRow() {
    let filter = Self.rowFilter(.unread)
    #expect(filter.allArticlesBadge == 3)
    #expect(filter.folderBadge("technology") == 2)
    #expect(filter.categoryBadge("apple") == 2)
  }

  /// An article that the user opened leaves the count at once, so its
  /// category hides before the store write lands.
  @Test
  func unreadModeHidesACategoryWhoseLastUnreadArticleIsPendingRead() {
    let counts = SidebarBadgeCounts(
      snapshot: UnreadCountsSnapshot(
        categoryCounts: ["apple": 1], folderCounts: ["technology": 1], unreadFeedbinEntryIDs: [1],
        unreadIDByCategory: ["apple": [1]], unreadIDByFolder: ["technology": [1]], totalUnread: 1),
      pendingReadIDs: [1])
    let filter = Self.rowFilter(.unread, counts: counts)
    #expect(filter.showsCategory("apple") == false)
    #expect(filter.showsFolder("technology") == false)
    #expect(filter.showsNothingUnread)
  }

  // MARK: - Read mode

  @Test
  func readModeShowsEveryFolderAndCategory() {
    let filter = Self.rowFilter(.read)
    #expect(filter.showsFolder("media"))
    #expect(filter.showsFolder("technology"))
    #expect(filter.showsCategory("ai"))
    #expect(filter.showsCategory("world"))
  }

  @Test
  func readModeShowsNoBadge() {
    let filter = Self.rowFilter(.read)
    #expect(filter.allArticlesBadge == 0)
    #expect(filter.folderBadge("technology") == 0)
    #expect(filter.categoryBadge("apple") == 0)
  }

  // MARK: - Empty state

  @Test
  func unreadModeWithNothingUnreadShowsTheEmptyState() {
    #expect(Self.rowFilter(.unread, counts: Self.nothingUnread).showsNothingUnread)
  }

  @Test
  func emptyStateWaitsForTheFirstSnapshot() {
    #expect(Self.rowFilter(.unread, counts: Self.nothingUnread, hasCounts: false).showsNothingUnread == false)
  }

  // MARK: - No snapshot

  /// A failed or pending snapshot must not hide a scope that has unread
  /// articles, so Unread mode then hides nothing and claims no count.
  @Test
  func unreadModeWithoutASnapshotHidesNoRowAndShowsNoBadge() {
    let filter = Self.rowFilter(.unread, counts: Self.nothingUnread, hasCounts: false)
    #expect(filter.showsFolder("media"))
    #expect(filter.showsCategory("ai"))
    #expect(filter.allArticlesBadge == 0)
    #expect(Self.rowFilter(.unread, hasCounts: false).categoryBadge("apple") == 0)
  }

  /// The first snapshot after a failed one applies the Unread rule.
  @Test
  func unreadModeAppliesTheRuleOnceASnapshotArrives() {
    #expect(Self.rowFilter(.unread, hasCounts: false).showsFolder("media"))
    #expect(Self.rowFilter(.unread, hasCounts: true).showsFolder("media") == false)
  }

  @Test
  func emptyStateNeverShowsInReadModeOrWithUnreadArticles() {
    #expect(Self.rowFilter(.read, counts: Self.nothingUnread).showsNothingUnread == false)
    #expect(Self.rowFilter(.unread).showsNothingUnread == false)
  }

  // MARK: - Scope count

  @Test
  func unreadCountOfEachScopeComesFromTheBadgeCounts() {
    #expect(Self.counts.unreadCount(of: .allArticles) == 3)
    #expect(Self.counts.unreadCount(of: .folder("technology")) == 2)
    #expect(Self.counts.unreadCount(of: .category("apple")) == 2)
    #expect(Self.counts.unreadCount(of: .category("ai")) == 0)
    #expect(Self.counts.unreadCount(of: .folder("media")) == 0)
  }

  // MARK: - Mark All as Read

  /// With a snapshot, the scope count decides, whatever the list shows.
  @Test
  func markAllWithASnapshotFollowsTheScopeCountInUnreadModeOnly() {
    #expect(MarkAllReadAvailability.isEnabled(filter: .unread, scopeUnreadCount: 1, listHasUnreadRow: false))
    #expect(MarkAllReadAvailability.isEnabled(filter: .unread, scopeUnreadCount: 0, listHasUnreadRow: true) == false)
    #expect(MarkAllReadAvailability.isEnabled(filter: .read, scopeUnreadCount: 5, listHasUnreadRow: true) == false)
  }

  @Test
  func markAllWithoutASnapshotIsDisabledForAnEmptyResolvedList() {
    #expect(MarkAllReadAvailability.isEnabled(filter: .unread, scopeUnreadCount: nil, listHasUnreadRow: false) == false)
  }

  @Test
  func markAllWithoutASnapshotIsEnabledForAResolvedListWithAnUnreadRow() {
    #expect(MarkAllReadAvailability.isEnabled(filter: .unread, scopeUnreadCount: nil, listHasUnreadRow: true))
    #expect(MarkAllReadAvailability.isEnabled(filter: .read, scopeUnreadCount: nil, listHasUnreadRow: true) == false)
  }

  /// A list that is not resolved yet tells nothing, so the button waits.
  @Test
  func markAllWithoutASnapshotIsDisabledWhileTheListIsNotResolved() {
    #expect(MarkAllReadAvailability.isEnabled(filter: .unread, scopeUnreadCount: nil, listHasUnreadRow: nil) == false)
  }

  /// The scope count does not tell which unread articles match the term.
  @Test
  func markAllDuringASearchFollowsTheResolvedList() {
    #expect(
      MarkAllReadAvailability.isEnabled(
        filter: .unread, scopeUnreadCount: 5, listHasUnreadRow: false, isSearching: true) == false)
    #expect(
      MarkAllReadAvailability.isEnabled(filter: .unread, scopeUnreadCount: 0, listHasUnreadRow: true, isSearching: true))
    #expect(
      MarkAllReadAvailability.isEnabled(
        filter: .unread, scopeUnreadCount: 5, listHasUnreadRow: nil, isSearching: true) == false)
  }

  // MARK: - Article bar

  @Test
  func everyArticleActionAppliesWhileTheArticleLoadsOrShows() {
    for phase in [ArticleContentPhase.loading, .loaded(Self.article)] {
      let actions = ArticleBarActions(phase: phase, storedLink: "https://example.com/1")
      #expect(actions.canSwitchReader)
      #expect(actions.canToggleRead)
      #expect(actions.link == URL(string: "https://example.com/1"))
    }
  }

  @Test
  func aFailedReadKeepsTheReadToggleAndTheLink() {
    let actions = ArticleBarActions(phase: .failed, storedLink: "https://example.com/1")
    #expect(actions.canSwitchReader == false)
    #expect(actions.canToggleRead)
    #expect(actions.link != nil)
  }

  @Test
  func anArticleThatTheStoreDoesNotHoldKeepsOnlyItsLink() {
    let actions = ArticleBarActions(phase: .unavailable, storedLink: "https://example.com/1")
    #expect(actions.canSwitchReader == false)
    #expect(actions.canToggleRead == false)
    #expect(actions.link != nil)
  }

  @Test
  func aDeletedEntryHasNoAction() {
    let actions = ArticleBarActions(phase: nil, storedLink: "https://example.com/1")
    #expect(actions == ArticleBarActions(phase: .unavailable, storedLink: ""))
    #expect(actions.link == nil)
  }

  /// Share and Open in Browser apply only to an http or https link.
  @Test
  func onlyAWebLinkCanBeSharedOrOpened() {
    #expect(ArticleBarActions(phase: .loading, storedLink: "http://example.com/1").link != nil)
    #expect(ArticleBarActions(phase: .loading, storedLink: "mailto:news@example.com").link == nil)
    #expect(ArticleBarActions(phase: .loading, storedLink: "").link == nil)
  }

  private static let article = ArticleContentDTO(
    feedbinEntryID: 1, title: "Title", author: nil, url: "https://example.com/1",
    publishedAt: Date(timeIntervalSince1970: 1_789_560_000), headerDate: "", displayDomain: nil, feedHTML: "",
    faviconBase64: nil, feedTitleInitial: "T", articleBlocksData: nil, plainText: "")

  // MARK: - Symbols

  /// An unread article shows the outline checkmark and a read article the
  /// filled checkmark. Mark All as Read uses the outline checkmark too. The
  /// test checks the shared constants only: it does not see whether a button
  /// uses them.
  @Test
  func theReadStateUsesTheOutlineAndTheFilledCheckmark() {
    #expect(ReadStateSymbol.markRead == "checkmark.circle")
    #expect(ReadStateSymbol.markUnread == "checkmark.circle.fill")
  }
}
