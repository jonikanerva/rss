import Foundation
import SwiftData
import Testing

@testable import Feeder

/// `TaxonomyEditor` holds the folder and category writes of the taxonomy
/// screens of both apps. The tests run the real writer on an in-memory store
/// and wait for the operation to call back, so no test sleeps for a fixed time.
@MainActor
@Suite("Taxonomy editor")
struct TaxonomyEditorTests {
  /// Records the callbacks of the editor, in order.
  @MainActor
  private final class Recorder {
    var calls: [String] = []
  }

  private struct CategoryRow: Equatable {
    let label: String
    let displayName: String
    let description: String
    let folderLabel: String?
    let sortOrder: Int
  }

  private func makeEditor() async throws -> (TaxonomyEditor, DataWriter) {
    let writer = try await DataWriterTestSupport.makeWriter()
    return (TaxonomyEditor(writer: writer, operation: TaxonomyOperation()), writer)
  }

  /// An engine with a blocked stop and no running drain. A restart clears the
  /// stop and starts the loop. Every seeded article is older than the article
  /// cutoff, so the first batch sends no request, and each later loop wait
  /// blocks.
  private func makeBlockedEngine() -> ClassificationEngine {
    let clock = ClassificationSleepRecorder()
    let engine = ClassificationEngine(
      providerFactoryOverride: { FakeClassificationProvider() }, sleep: { try await clock.sleep($0) })
    engine.applyPreviewState(lastAbort: .invalidCategories, provider: .vercel)
    return engine
  }

  /// A restart clears the stop and starts the loop.
  private func restartState(of engine: ClassificationEngine) -> String {
    engine.lastAbort == nil && engine.isContinuousLoopActive ? "restarted" : "not restarted"
  }

  private func waitForCall(_ call: String, in recorder: Recorder) async throws {
    try await waitUntil(call) { await recorder.calls.contains(call) }
  }

  private func waitForSettled(_ editor: TaxonomyEditor) async throws {
    try await waitUntil("operation settles") { await !editor.operation.isRunning }
  }

  private func categories(_ writer: DataWriter) async throws -> [CategoryRow] {
    try await writer.testCategoryRows().map {
      CategoryRow(
        label: $0.label, displayName: $0.displayName, description: $0.description, folderLabel: $0.folderLabel,
        sortOrder: $0.sortOrder)
    }
  }

  // MARK: - Names and order

  @Test(arguments: [("", false), ("  \t ", false), ("News", true), ("  World News ", true)])
  func validNameNeedsACharacterOtherThanSpace(name: String, isValid: Bool) {
    #expect(TaxonomyEditor.isValidName(name) == isValid)
  }

  @Test
  func appendedSortOrderCountsThePeersOfTheTarget() {
    let categories = [
      Category(label: "apple", displayName: "Apple", categoryDescription: "", sortOrder: 0, folderLabel: "tech"),
      Category(label: "ai", displayName: "AI", categoryDescription: "", sortOrder: 1, folderLabel: "tech"),
      Category(label: "world", displayName: "World", categoryDescription: "", sortOrder: 0),
    ]
    #expect(TaxonomyEditor.appendedSortOrder(inFolder: "tech", among: categories) == 2)
    #expect(TaxonomyEditor.appendedSortOrder(inFolder: nil, among: categories) == 1)
    #expect(TaxonomyEditor.appendedSortOrder(inFolder: "empty", among: categories) == 0)
  }

  @Test
  func reassignTargetsExcludeTheRemovedCategoryAndKeepTheFallback() {
    let categories = [
      Category(label: "apple", displayName: "Apple", categoryDescription: "", sortOrder: 0),
      Category(label: "ai", displayName: "AI", categoryDescription: "", sortOrder: 1),
      Category(label: uncategorizedLabel, displayName: "Uncategorized", categoryDescription: "", isSystem: true),
    ]
    let targets = TaxonomyEditor.reassignTargets(removing: "apple", from: categories).map(\.label)
    #expect(targets == ["ai", uncategorizedLabel])
  }

  @Test
  func reassignMessageCountsTheArticles() {
    #expect(
      TaxonomyEditor.reassignMessage(sourceDisplayName: "Apple", articleCount: 1).hasPrefix(
        "All 1 article will be moved"))
    #expect(
      TaxonomyEditor.reassignMessage(sourceDisplayName: "Apple", articleCount: 12).hasPrefix(
        "All 12 articles will be moved"))
  }

  // MARK: - Categories

  @Test
  func createTrimsTheEntriesAndAppendsTheCategory() async throws {
    let (editor, writer) = try await makeEditor()
    let recorder = Recorder()
    let engine = makeBlockedEngine()
    defer { engine.stopContinuousClassification() }

    editor.createCategory(
      name: "  World News\t", description: " Policy news. ", folderLabel: nil, sortOrder: 3, restarting: engine,
      onSuccess: { recorder.calls.append("done, \(restartState(of: engine))") })
    try await waitForCall("done, restarted", in: recorder)

    let created = try #require(try await categories(writer).first)
    #expect(created.displayName == "World News")
    #expect(created.description == "Policy news.")
    #expect(created.label.hasPrefix("world_news_"))
    #expect(created.folderLabel == nil)
    #expect(created.sortOrder == 3)
    #expect(recorder.calls == ["done, restarted"])
  }

  @Test
  func updateWithANewFolderMovesTheCategoryAfterItsPeers() async throws {
    let (editor, writer) = try await makeEditor()
    try await writer.addFolder(label: "tech", displayName: "Tech", sortOrder: 0)
    try await writer.addCategory(label: "apple", displayName: "Apple", description: "Old", sortOrder: 0)
    let recorder = Recorder()
    let engine = makeBlockedEngine()
    defer { engine.stopContinuousClassification() }

    editor.updateCategory(
      label: "apple", name: " Apple Inc ", description: "New", currentFolderLabel: nil, folderLabel: "tech",
      sortOrder: 4, restarting: engine, onSuccess: { recorder.calls.append("done, \(restartState(of: engine))") })
    try await waitForCall("done, restarted", in: recorder)

    #expect(
      try await categories(writer) == [
        CategoryRow(label: "apple", displayName: "Apple Inc", description: "New", folderLabel: "tech", sortOrder: 4)
      ])
  }

  @Test
  func updateInTheSameFolderKeepsTheSortOrder() async throws {
    let (editor, writer) = try await makeEditor()
    try await writer.addCategory(label: "apple", displayName: "Apple", description: "Old", sortOrder: 2)
    let recorder = Recorder()

    let engine = makeBlockedEngine()
    defer { engine.stopContinuousClassification() }

    editor.updateCategory(
      label: "apple", name: "Apple", description: "New", currentFolderLabel: nil, folderLabel: nil, sortOrder: 9,
      restarting: engine, onSuccess: { recorder.calls.append("done") })
    try await waitForCall("done", in: recorder)

    #expect(try await categories(writer).first?.sortOrder == 2)
  }

  @Test
  func removalOfACategoryWithNoArticlesDeletesItAtOnce() async throws {
    let (editor, writer) = try await makeEditor()
    try await writer.addCategory(label: "apple", displayName: "Apple", description: "", sortOrder: 0)
    let recorder = Recorder()
    let engine = makeBlockedEngine()
    defer { engine.stopContinuousClassification() }

    editor.beginCategoryRemoval(
      label: "apple", restarting: engine, onRemoved: { recorder.calls.append("removed, \(restartState(of: engine))") },
      onArticlesFound: { recorder.calls.append("found \($0)") })
    try await waitForCall("removed, restarted", in: recorder)

    #expect(try await categories(writer).isEmpty)
    #expect(recorder.calls == ["removed, restarted"])
  }

  @Test
  func removalOfACategoryWithArticlesAsksForATargetAndDeletesNothing() async throws {
    let (editor, writer) = try await makeEditor()
    try await writer.addCategory(label: "apple", displayName: "Apple", description: "", sortOrder: 0)
    try await writer.seedClassifiedEntries(ids: [1, 2], category: "apple")
    let recorder = Recorder()
    let engine = makeBlockedEngine()

    editor.beginCategoryRemoval(
      label: "apple", restarting: engine, onRemoved: { recorder.calls.append("removed") },
      onArticlesFound: { recorder.calls.append("found \($0)") })
    try await waitForCall("found 2", in: recorder)
    try await waitForSettled(editor)

    #expect(try await categories(writer).map(\.label) == ["apple"])
    #expect(recorder.calls == ["found 2"])
    #expect(restartState(of: engine) == "not restarted")
  }

  @Test
  func reassignToAMissingTargetShowsTheTypedFailure() async throws {
    let (editor, writer) = try await makeEditor()
    try await writer.addCategory(label: "apple", displayName: "Apple", description: "", sortOrder: 0)
    let recorder = Recorder()
    let engine = makeBlockedEngine()

    editor.removeCategory(
      label: "apple", movingArticlesTo: "missing", restarting: engine, onFailure: { recorder.calls.append("failure") },
      onSuccess: { recorder.calls.append("done") })
    try await waitForCall("failure", in: recorder)
    #expect(restartState(of: engine) == "not restarted")

    #expect(
      editor.operation.failure
        == TaxonomyEditFailure(
          title: "Couldn't remove category", message: CategoryReassignError.targetMissing.localizedDescription))
    #expect(try await categories(writer).map(\.label) == ["apple"])
    #expect(recorder.calls == ["failure"])
  }

  @Test
  func reassignAndRemoveRestartsTheDrainBeforeTheCallback() async throws {
    let (editor, writer) = try await makeEditor()
    try await writer.addCategory(label: "apple", displayName: "Apple", description: "", sortOrder: 0)
    try await writer.addCategory(label: "ai", displayName: "AI", description: "", sortOrder: 1)
    try await writer.seedClassifiedEntries(ids: [1], category: "apple")
    let recorder = Recorder()
    let engine = makeBlockedEngine()
    defer { engine.stopContinuousClassification() }

    editor.removeCategory(
      label: "apple", movingArticlesTo: "ai", restarting: engine, onFailure: { recorder.calls.append("failure") },
      onSuccess: { recorder.calls.append("done, \(restartState(of: engine))") })
    try await waitForCall("done, restarted", in: recorder)

    #expect(try await categories(writer).map(\.label) == ["ai"])
  }

  @Test
  func reorderAndMoveWriteTheNewOrder() async throws {
    let (editor, writer) = try await makeEditor()
    try await writer.addFolder(label: "tech", displayName: "Tech", sortOrder: 0)
    for (index, label) in ["a", "b", "c"].enumerated() {
      try await writer.addCategory(label: label, displayName: label, description: "", sortOrder: index)
    }

    editor.reorderCategories(["a", "b", "c"], inFolder: nil, source: [2], destination: 0)
    try await waitForSettled(editor)
    #expect(try await categories(writer).sorted { $0.sortOrder < $1.sortOrder }.map(\.label) == ["c", "a", "b"])

    editor.moveCategory(label: "a", toFolder: "tech", sortOrder: 0)
    try await waitForSettled(editor)
    #expect(try await categories(writer).first { $0.label == "a" }?.folderLabel == "tech")
  }

  // MARK: - Folders

  @Test
  func folderCreateRenameReorderAndRemove() async throws {
    let (editor, writer) = try await makeEditor()
    let recorder = Recorder()

    editor.createFolder(name: " Tech ", sortOrder: 0, onSuccess: { recorder.calls.append("created") })
    try await waitForCall("created", in: recorder)
    let tech = try #require(try await writer.testFolderRows().first)
    #expect(tech.displayName == "Tech")
    #expect(tech.label.hasPrefix("tech_"))

    try await writer.addFolder(label: "games", displayName: "Games", sortOrder: 1)
    editor.reorderFolders([tech.label, "games"], source: [1], destination: 0)
    try await waitForSettled(editor)
    #expect(try await writer.testFolderRows().map(\.label) == ["games", tech.label])

    editor.renameFolder(label: "games", name: "  Gaming", onSuccess: { recorder.calls.append("renamed") })
    try await waitForCall("renamed", in: recorder)
    #expect(try await writer.testFolderRows().first?.displayName == "Gaming")

    try await writer.addCategory(label: "ps5", displayName: "PS5", description: "", sortOrder: 0, folderLabel: "games")
    editor.removeFolder(label: "games", onSuccess: { recorder.calls.append("removed") })
    try await waitForCall("removed", in: recorder)
    #expect(try await writer.testFolderRows().map(\.label) == [tech.label])
    #expect(try await categories(writer).first?.folderLabel == nil)
  }
}

// MARK: - Store reads (test-only)

extension DataWriter {
  fileprivate struct TestCategoryRow: Sendable {
    let label: String
    let displayName: String
    let description: String
    let folderLabel: String?
    let sortOrder: Int
  }

  fileprivate struct TestFolderRow: Sendable {
    let label: String
    let displayName: String
  }

  fileprivate func testCategoryRows() throws -> [TestCategoryRow] {
    try modelContext.fetch(FetchDescriptor<Feeder.Category>(sortBy: [SortDescriptor(\Feeder.Category.label)])).map {
      TestCategoryRow(
        label: $0.label, displayName: $0.displayName, description: $0.categoryDescription,
        folderLabel: $0.folderLabel, sortOrder: $0.sortOrder)
    }
  }

  /// In folder order.
  fileprivate func testFolderRows() throws -> [TestFolderRow] {
    try modelContext.fetch(FetchDescriptor<Folder>(sortBy: [SortDescriptor(\.sortOrder)])).map {
      TestFolderRow(label: $0.label, displayName: $0.displayName)
    }
  }

  /// Entries with `category` as their stored assignment.
  fileprivate func seedClassifiedEntries(ids: [Int], category: String) throws {
    for id in ids {
      let entry = Entry(
        feedbinEntryID: id, title: "Entry \(id)", author: nil, url: "https://example.com/\(id)", content: nil,
        summary: nil, extractedContentURL: nil, publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
        createdAt: Date(timeIntervalSince1970: 1_700_000_000))
      entry.primaryCategory = category
      modelContext.insert(entry)
    }
    try modelContext.save()
  }
}
