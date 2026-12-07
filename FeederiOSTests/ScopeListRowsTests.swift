import Foundation
import Testing

@testable import Feeder

/// Pins the rows of the iPhone scope list: which category rows a folder
/// shows, the caret column and the text inset of each row level, and the
/// VoiceOver text of the caret and the folder name.
@Suite("iPhone scope list rows")
struct ScopeListRowsTests {
  private static let apple = ScopeCategory(label: "apple", displayName: "Apple")
  private static let ai = ScopeCategory(label: "ai", displayName: "AI")
  private static let technology = ScopeFolderGroup(
    label: "technology", displayName: "Technology", categories: [apple, ai])

  // MARK: - Category rows

  /// The folder row opens the folder timeline, so no extra row stands for the
  /// whole folder: only the categories follow it.
  @Test
  func expandedFolderShowsItsCategoriesInOrder() {
    #expect(Self.technology.visibleCategories(isExpanded: true) == [Self.apple, Self.ai])
  }

  @Test
  func collapsedFolderShowsNoCategoryRow() {
    #expect(Self.technology.visibleCategories(isExpanded: false).isEmpty)
  }

  // MARK: - Caret column and text inset

  @Test(arguments: [CGFloat(0), 20, 24, 43.9])
  func caretColumnNeverGoesBelowTheTouchTarget(scaled: CGFloat) {
    #expect(ScopeRowLayout.caretColumnWidth(scaled: scaled) == 44)
  }

  @Test(arguments: [CGFloat(44), 60, 75])
  func caretColumnGrowsWithTheScaledWidth(scaled: CGFloat) {
    #expect(ScopeRowLayout.caretColumnWidth(scaled: scaled) == scaled)
  }

  @Test
  func folderChildTextStartsAtTheCaretColumnWidth() {
    #expect(ScopeRowLayout.textInset(for: .folderChild, caretColumnWidth: 60) == 60)
  }

  @Test
  func topLevelRowTextHasNoInset() {
    #expect(ScopeRowLayout.textInset(for: .topLevel, caretColumnWidth: 60) == 0)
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
