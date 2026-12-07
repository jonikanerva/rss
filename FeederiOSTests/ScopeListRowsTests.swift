import Foundation
import Testing

@testable import Feeder

/// Pins the rows of the iPhone scope list: which rows a folder section shows,
/// the caret column that sets the category indent, and the VoiceOver text of
/// the caret and the folder name.
@Suite("iPhone scope list rows")
struct ScopeListRowsTests {
  private static let apple = ScopeCategory(label: "apple", displayName: "Apple")
  private static let ai = ScopeCategory(label: "ai", displayName: "AI")
  private static let technology = ScopeFolderGroup(
    label: "technology", displayName: "Technology", categories: [apple, ai])

  // MARK: - Rows

  /// The folder row opens the folder timeline, so no extra row stands for the
  /// whole folder.
  @Test
  func expandedFolderShowsTheFolderRowAndThenItsCategoriesInOrder() {
    let rows = ScopeFolderRow.rows(of: Self.technology, isExpanded: true)

    #expect(rows == [.folder(Self.technology, isExpanded: true), .category(Self.apple), .category(Self.ai)])
  }

  @Test
  func collapsedFolderShowsOnlyTheFolderRow() {
    let rows = ScopeFolderRow.rows(of: Self.technology, isExpanded: false)

    #expect(rows == [.folder(Self.technology, isExpanded: false)])
  }

  @Test
  func rowIdentityIgnoresTheExpansionState() {
    let expanded = ScopeFolderRow.folder(Self.technology, isExpanded: true)
    let collapsed = ScopeFolderRow.folder(Self.technology, isExpanded: false)

    #expect(expanded.id == collapsed.id)
  }

  @Test
  func folderAndCategoryWithTheSameLabelHaveDistinctRowIDs() {
    let folder = ScopeFolderGroup(
      label: "media", displayName: "Media", categories: [ScopeCategory(label: "media", displayName: "Media")])
    let ids = ScopeFolderRow.rows(of: folder, isExpanded: true).map(\.id)

    #expect(Set(ids).count == ids.count)
  }

  // MARK: - Caret column

  @Test(arguments: [CGFloat(0), 20, 24, 43.9])
  func caretColumnNeverGoesBelowTheTouchTarget(scaled: CGFloat) {
    #expect(ScopeRowLayout.caretColumnWidth(scaled: scaled) == 44)
  }

  @Test(arguments: [CGFloat(44), 60, 75])
  func caretColumnGrowsWithTheScaledWidth(scaled: CGFloat) {
    #expect(ScopeRowLayout.caretColumnWidth(scaled: scaled) == scaled)
  }

  // MARK: - VoiceOver text

  @Test
  func caretLabelNamesTheFolderCategories() {
    #expect(ScopeRowAccessibility.caretLabel(folderName: "Technology") == "Technology categories")
  }

  @Test
  func caretValueNamesTheExpansionState() {
    #expect(ScopeRowAccessibility.caretValue(isExpanded: true) == "Expanded")
    #expect(ScopeRowAccessibility.caretValue(isExpanded: false) == "Collapsed")
  }

  @Test
  func unreadValueCountsUnreadArticlesAndIsEmptyAtZero() {
    #expect(ScopeRowAccessibility.unreadValue(3) == "3 unread")
    #expect(ScopeRowAccessibility.unreadValue(0) == "")
  }
}
