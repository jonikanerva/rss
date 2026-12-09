import Foundation
import SwiftData
import Testing

@testable import Feeder

/// Pins the store side of the taxonomy sync: which writes reach iCloud, the
/// in-memory guards against a read that runs during an edit, and the
/// one-commit apply of a received value (`STACK.md § 5 → Taxonomy sync`).
@Suite("DataWriter taxonomy sync", .serialized)
struct DataWriterTaxonomySyncTests {
  private typealias Fixtures = TaxonomySyncFixtures

  /// The values that the writer hands to the sync, in order.
  @MainActor
  private final class EditRecorder {
    private(set) var values: [TaxonomyValue] = []
    private(set) var sequences: [Int] = []
    func record(_ value: TaxonomyValue, _ sequence: Int) {
      values.append(value)
      sequences.append(sequence)
    }
  }

  private func makeWriter() async throws -> DataWriter {
    let writer = try await DataWriterTestSupport.makeWriter()
    _ = try await writer.bootstrap()
    try await writer.syncFeeds([try FeedbinFixtures.subscription(id: 1, feedId: 100)])
    return writer
  }

  /// A writer with the default taxonomy, one feed, and a recording edit link.
  private func makeLinkedWriter(recorder: EditRecorder) async throws -> DataWriter {
    let writer = try await makeWriter()
    await writer.attachTaxonomyEditLink(TaxonomyEditLink(editCommitted: { await recorder.record($0, $1) }))
    return writer
  }

  private func classifiedEntry(_ id: Int, as label: String, in writer: DataWriter) async throws {
    _ = try await writer.persistEntries([try FeedbinFixtures.entry(id: id, title: "Entry \(id)")], unreadIDs: [id])
    try await writer.applyClassification(entryID: id, result: ClassificationResult(entryID: id, categoryLabel: label))
  }

  // MARK: - User edits

  @Test("Each committed user edit hands the new taxonomy to the sync once, in order")
  func userEditsAreHandedOver() async throws {
    let recorder = await EditRecorder()
    let writer = try await makeLinkedWriter(recorder: recorder)

    try await writer.addFolder(label: "f1", displayName: "F1", sortOrder: 9)
    try await writer.updateFolderFields(label: "f1", displayName: "F1 renamed")
    try await writer.reorderFolders(orderedLabels: ["f1"])
    try await writer.addCategory(label: "c1", displayName: "C1", description: "d", sortOrder: 0, folderLabel: nil)
    try await writer.updateCategoryFields(label: "c1", displayName: "C1 renamed", description: "d2")
    try await writer.moveCategoryToFolder(label: "c1", folderLabel: "f1", sortOrder: 3)
    try await writer.reorderCategories(inFolder: "f1", orderedLabels: ["c1"])
    try await writer.addCategory(label: "c2", displayName: "C2", description: "d", sortOrder: 1, folderLabel: nil)
    _ = try await writer.removeCategoryAndReassignArticles("c2", to: uncategorizedLabel)
    try await writer.deleteCategory(label: "c1")
    try await writer.deleteFolder(label: "f1")

    #expect(await recorder.sequences == Array(1...11))
    #expect(await recorder.values.last == (try await writer.taxonomySnapshot().value))
  }

  @Test("A save or a reorder that changes no synced field hands nothing to the sync")
  func unchangedEditsAreNotHandedOver() async throws {
    let recorder = await EditRecorder()
    let writer = try await makeLinkedWriter(recorder: recorder)
    let value = try await writer.taxonomySnapshot().value
    let category = try #require(value.categories.first { $0.label == "apple" })
    let folder = try #require(value.folders.first { $0.label == "alist_1310" })
    let folderOrder = value.folders.sorted { $0.sortOrder < $1.sortOrder }.map(\.label)
    let categoryOrder = value.categories.filter { $0.folderLabel == "alist_1310" }.sorted { $0.sortOrder < $1.sortOrder }
      .map(\.label)

    try await writer.updateCategoryFields(
      label: category.label, displayName: category.displayName, description: category.description)
    try await writer.updateFolderFields(label: folder.label, displayName: folder.displayName)
    try await writer.reorderFolders(orderedLabels: folderOrder)
    try await writer.reorderCategories(inFolder: "alist_1310", orderedLabels: categoryOrder)
    try await writer.moveCategoryToFolder(label: category.label, folderLabel: "alist_1310", sortOrder: category.sortOrder)

    #expect(await recorder.values.isEmpty)
    try await writer.updateCategoryFields(label: category.label, displayName: category.displayName, description: "new")
    #expect(await recorder.values.count == 1)
  }

  @Test("A create or a move into a folder that the store does not hold fails and changes nothing")
  func missingFolderRefusesEdit() async throws {
    let recorder = await EditRecorder()
    let writer = try await makeLinkedWriter(recorder: recorder)
    let seed = try await writer.taxonomySnapshot().value
    _ = try await writer.applyTaxonomy(Fixtures.remoteValue(), replacing: seed)
    let before = try await writer.taxonomySnapshot().value

    await #expect(throws: TaxonomyEditError.folderMissing) {
      try await writer.addCategory(
        label: "mine", displayName: "Mine", description: "", sortOrder: 0, folderLabel: "technology")
    }
    await #expect(throws: TaxonomyEditError.folderMissing) {
      try await writer.moveCategoryToFolder(label: "remote_root", folderLabel: "technology", sortOrder: 0)
    }

    #expect(try await writer.taxonomySnapshot().value == before)
    #expect(before.violation == nil)
    #expect(await recorder.values.isEmpty)
  }

  @Test("The bootstrap seed, a classification, and a received value hand nothing to the sync")
  func otherWritesAreNotHandedOver() async throws {
    let recorder = await EditRecorder()
    let writer = try await DataWriterTestSupport.makeWriter()
    await writer.attachTaxonomyEditLink(TaxonomyEditLink(editCommitted: { await recorder.record($0, $1) }))
    #expect(try await writer.bootstrap().action == .seeded)
    try await writer.syncFeeds([try FeedbinFixtures.subscription(id: 1, feedId: 100)])
    try await classifiedEntry(1, as: "apple", in: writer)
    let seed = try await writer.taxonomySnapshot().value

    #expect(try await writer.applyTaxonomy(Fixtures.remoteValue(), replacing: seed) != .unchanged)
    #expect(await recorder.values.isEmpty)
  }

  // MARK: - Read during an edit

  @Test("While the sync writes an edit, the snapshot reports the write in flight")
  func snapshotReportsWriteInFlight() async throws {
    @MainActor
    final class Seen { var inFlight: [Bool] = [] }
    let seen = await Seen()
    let writer = try await makeWriter()
    await writer.attachTaxonomyEditLink(
      TaxonomyEditLink(editCommitted: { _, _ in
        let snapshot = try? await writer.taxonomySnapshot()
        seen.inFlight.append(snapshot?.isEditWriteInFlight ?? false)
      }))

    #expect(try await !writer.taxonomySnapshot().isEditWriteInFlight)
    try await writer.addFolder(label: "mine", displayName: "Mine", sortOrder: 9)

    #expect(await seen.inFlight == [true])
    #expect(try await !writer.taxonomySnapshot().isEditWriteInFlight)
  }

  @Test("An apply refuses when an edit committed after the caller read the local taxonomy")
  func applyRefusesAfterLocalEdit() async throws {
    let recorder = await EditRecorder()
    let writer = try await makeLinkedWriter(recorder: recorder)
    let baseline = try await writer.taxonomySnapshot().value
    try await writer.addFolder(label: "mine", displayName: "Mine", sortOrder: 9)
    let edited = try await writer.taxonomySnapshot()

    let outcome = try await writer.applyTaxonomy(Fixtures.remoteValue(), replacing: baseline)

    #expect(outcome == .localChanged)
    #expect(try await writer.taxonomySnapshot() == edited)
    #expect(edited.value.folders.contains { $0.label == "mine" })
  }

  // MARK: - Apply

  @Test("A received value replaces the folders and the categories with all their fields")
  func applyReplacesTaxonomy() async throws {
    let writer = try await makeWriter()
    let value = TaxonomyValue(
      folders: [TaxonomyValue.Folder(label: "remote_folder", displayName: "Remote Folder", sortOrder: 3)],
      categories: [Fixtures.category("remote_news", name: "Remote News", folder: "remote_folder", keywords: ["k1"])],
      fallback: TaxonomyValue.Fallback(description: "Remote fallback", keywords: ["k2"]))

    let seed = try await writer.taxonomySnapshot().value
    let outcome = try await writer.applyTaxonomy(value, replacing: seed)

    #expect(outcome == .applied(categoriesChanged: true))
    #expect(try await writer.taxonomySnapshot().value == value)
    let definitions = try await writer.fetchCategoryDefinitions()
    #expect(definitions.first { $0.label == "remote_news" }?.keywords == ["k1"])
    #expect(definitions.contains { $0.label == uncategorizedLabel })
  }

  @Test("An equal value changes nothing")
  func equalValueIsUnchanged() async throws {
    let writer = try await makeWriter()
    let current = try await writer.taxonomySnapshot().value
    #expect(try await writer.applyTaxonomy(current, replacing: current) == .unchanged)
  }

  @Test("A folder-only change does not count as a category change")
  func folderOnlyChange() async throws {
    let writer = try await makeWriter()
    let current = try await writer.taxonomySnapshot().value
    let renamed = TaxonomyValue(
      folders: current.folders.map { TaxonomyValue.Folder(label: $0.label, displayName: "Renamed", sortOrder: $0.sortOrder) },
      categories: current.categories, fallback: current.fallback)

    #expect(try await writer.applyTaxonomy(renamed, replacing: current) == .applied(categoriesChanged: false))
  }

  @Test("A removed category sends its articles to the fallback and keeps their classified state")
  func removedCategoryArticlesGoToFallback() async throws {
    let writer = try await makeWriter()
    try await classifiedEntry(1, as: "apple", in: writer)
    _ = try await writer.persistEntries([try FeedbinFixtures.entry(id: 2)], unreadIDs: [2])
    let current = try await writer.taxonomySnapshot().value
    let withoutNews = TaxonomyValue(
      folders: current.folders, categories: current.categories.filter { $0.label != "apple" },
      fallback: current.fallback)

    _ = try await writer.applyTaxonomy(withoutNews, replacing: current)

    let moved = try #require(try await writer.fetchEntrySnapshot(feedbinEntryID: 1))
    #expect(moved.primaryCategory == uncategorizedLabel)
    #expect(moved.primaryFolder == "")
    #expect(moved.isClassified)
    let pending = try #require(try await writer.fetchEntrySnapshot(feedbinEntryID: 2))
    #expect(!pending.isClassified)
    #expect(try await writer.fetchCategoryDefinitions().contains { $0.label == "apple" } == false)
  }

  @Test("A moved category and a removed folder give their articles the new folder")
  func movedCategoryAndRemovedFolder() async throws {
    let writer = try await makeWriter()
    try await classifiedEntry(1, as: "apple", in: writer)
    let before = try #require(try await writer.fetchEntrySnapshot(feedbinEntryID: 1))
    #expect(!before.primaryFolder.isEmpty)
    let current = try await writer.taxonomySnapshot().value
    let rootOnly = TaxonomyValue(
      folders: [],
      categories: current.categories.map {
        TaxonomyValue.Category(
          label: $0.label, displayName: $0.displayName, description: $0.description, keywords: $0.keywords,
          sortOrder: $0.sortOrder, folderLabel: nil)
      },
      fallback: current.fallback)

    _ = try await writer.applyTaxonomy(rootOnly, replacing: current)

    let after = try #require(try await writer.fetchEntrySnapshot(feedbinEntryID: 1))
    #expect(after.primaryCategory == "apple")
    #expect(after.primaryFolder == "")
    #expect(try await writer.taxonomySnapshot().value.folders.isEmpty)
  }
}
