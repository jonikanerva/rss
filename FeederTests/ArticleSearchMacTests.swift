import Testing

@testable import Feeder

/// The Mac search bar state. `ArticleSearchState` lives in the AppKit search
/// field file, so these tests run on the Mac only.
extension ArticleSearchTests {
  /// Mark All as Read reads `typedTerm`, so a write that starts inside the
  /// typing pause follows the field, not the term of the shown rows.
  @MainActor
  @Test("The typed term leads the committed term until the typing pause ends")
  func typedTermLeadsCommittedTerm() {
    let state = ArticleSearchState()
    state.text = "swift"
    #expect(state.typedTerm?.text == "swift")
    #expect(state.term == nil)
    state.commitTypedTerm()
    #expect(state.term?.text == "swift")
    state.text = "  "
    state.commitTypedTerm()
    #expect(state.term == nil)
  }

  /// Escape closes the bar: the list must leave the search at once, with no
  /// typing pause.
  @MainActor
  @Test("Opening asks for focus, and closing clears the term at once")
  func openAndClose() {
    let state = ArticleSearchState()
    state.open()
    #expect(state.isPresented)
    #expect(state.focusRequest == 1)
    state.text = "swift"
    state.commitTypedTerm()
    state.close()
    #expect(!state.isPresented)
    #expect(state.text.isEmpty)
    #expect(state.term == nil)
  }

  /// The magnifier button and Command-F toggle: a second press clears and
  /// hides the bar, a third opens it empty and asks for focus again.
  @MainActor
  @Test("The toggle closes an open bar and reopens it empty")
  func toggleClosesAndReopensEmpty() {
    let state = ArticleSearchState()
    state.toggle()
    state.text = "swift"
    state.commitTypedTerm()
    state.toggle()
    #expect(!state.isPresented)
    #expect(state.term == nil)
    state.toggle()
    #expect(state.isPresented)
    #expect(state.text.isEmpty)
    #expect(state.focusRequest == 2)
  }
}
