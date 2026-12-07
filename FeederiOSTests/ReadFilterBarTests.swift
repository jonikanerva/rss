import Foundation
import Testing

@testable import Feeder

/// Pins the rules of the iPhone bottom bar and its Read/Unread filter: the
/// folders and categories that the scope list receives, which scope rows show
/// in each mode, the badge of each row, the empty state, when Mark All as Read
/// is enabled, and the symbols of the read-state actions.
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

  @Test
  func markAllIsEnabledOnlyInUnreadModeWithAnUnreadArticle() {
    #expect(MarkAllReadAvailability.isEnabled(filter: .unread, scopeUnreadCount: 1))
    #expect(MarkAllReadAvailability.isEnabled(filter: .unread, scopeUnreadCount: 0) == false)
    #expect(MarkAllReadAvailability.isEnabled(filter: .read, scopeUnreadCount: 5) == false)
  }

  /// Without a snapshot the count is unknown, so the button stays usable in
  /// Unread mode.
  @Test
  func markAllWithoutASnapshotIsEnabledOnlyInUnreadMode() {
    #expect(MarkAllReadAvailability.isEnabled(filter: .unread, scopeUnreadCount: nil))
    #expect(MarkAllReadAvailability.isEnabled(filter: .read, scopeUnreadCount: nil) == false)
  }

  // MARK: - Taxonomy

  /// Technology holds Apple and AI, Media holds no category, and World News
  /// is outside a folder. The arrays are in their sort order, as the queries
  /// return them.
  private static func taxonomy(technologyName: String = "Technology") -> ScopeTaxonomy {
    ScopeTaxonomy(
      folders: [
        Folder(label: "technology", displayName: technologyName, sortOrder: 0),
        Folder(label: "media", displayName: "Media", sortOrder: 1),
      ],
      categories: [
        Feeder.Category(
          label: "apple", displayName: "Apple", categoryDescription: "", sortOrder: 0, folderLabel: "technology"),
        Feeder.Category(label: "world", displayName: "World News", categoryDescription: "", sortOrder: 1),
        Feeder.Category(
          label: "ai", displayName: "AI", categoryDescription: "", sortOrder: 2, folderLabel: "technology"),
      ])
  }

  /// A folder with no category shows in neither mode, as in the Mac sidebar.
  @Test
  func scopeListReceivesEachFolderThatHoldsACategoryWithItsCategoriesInOrder() {
    #expect(
      Self.taxonomy().folderGroups == [
        ScopeFolderGroup(
          label: "technology", displayName: "Technology",
          categories: [
            ScopeCategory(label: "apple", displayName: "Apple"), ScopeCategory(label: "ai", displayName: "AI"),
          ])
      ])
  }

  @Test
  func scopeListReceivesTheCategoriesOutsideAFolder() {
    #expect(Self.taxonomy().rootCategories == [ScopeCategory(label: "world", displayName: "World News")])
  }

  @Test
  func articleListTitleNamesTheScope() {
    let taxonomy = Self.taxonomy()
    #expect(taxonomy.title(of: .allArticles) == "All Articles")
    #expect(taxonomy.title(of: .folder("technology")) == "Technology")
    #expect(taxonomy.title(of: .category("ai")) == "AI")
    #expect(taxonomy.title(of: .category("gone")) == "Articles")
  }

  /// A move of a category changes this list, and the reading stack then
  /// refreshes the folder timelines.
  @Test
  func categoryFolderLabelsFollowTheCategoryOrder() {
    #expect(Self.taxonomy().categoryFolderLabels == ["technology", nil, "technology"])
  }

  @Test
  func aRenamedFolderGivesANewTaxonomy() {
    #expect(Self.taxonomy(technologyName: "Tech") != Self.taxonomy())
  }

  // MARK: - Symbols

  /// Mark All as Read in the article list uses the same symbol. The test
  /// checks the shared constants only: it does not see whether a button uses
  /// them.
  @Test
  func markReadUsesTheCheckmarkAndMarkUnreadKeepsTheEnvelope() {
    #expect(ReadStateSymbol.markRead == "checkmark.circle")
    #expect(ReadStateSymbol.markUnread == "envelope.badge")
  }
}
