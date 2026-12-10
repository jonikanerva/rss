import Foundation
import SwiftData
import Testing

@testable import Feeder

/// Pins the store rules of the category assignment sync on `DataWriter`
/// (`STACK.md § 5 → Category assignment sync`).
@Suite("DataWriter category assignments", .serialized)
struct DataWriterCategoryAssignmentTests {
  private typealias Fixtures = CategoryAssignmentFixtures

  private func linkedWriter(entries ids: [Int]) async throws -> DataWriter {
    let writer = try await Fixtures.makeWriter(entries: ids)
    await writer.attachCategoryAssignmentLink(Fixtures.recordingLink)
    return writer
  }

  private func timeline(_ reader: DataReader) async throws -> [Int] {
    try await reader.fetchEntrySections(
      scope: .all, showRead: false, cutoffDate: .distantPast, window: .firstPage(limit: 100)
    ).sections.flatMap(\.rows).map(\.feedbinEntryID)
  }

  private func shareable(_ id: Int, _ label: String) -> ClassificationResult {
    ClassificationResult(entryID: id, categoryLabel: label, isShareable: true)
  }

  // MARK: - Recording results

  @Test("Only a shareable result records a row that waits for its upload, and only while the link records")
  func onlyShareableResultsRecord() async throws {
    let writer = try await linkedWriter(entries: [1, 2, 3])

    try await writer.applyClassification(entryID: 1, result: shareable(1, "world"))
    try await writer.applyClassification(entryID: 2, result: ClassificationResult(entryID: 2, categoryLabel: "tech"))
    await writer.attachCategoryAssignmentLink(CategoryAssignmentLink(recordsResults: false) { _ in })
    try await writer.applyClassification(entryID: 3, result: shareable(3, "tech"))

    let rows = try await writer.testAssignmentRows()
    #expect(rows.map(\.entryID) == [1])
    #expect(rows.first?.label == "world")
    #expect(rows.first?.needsUpload == true)
    #expect(rows.first?.needsDelete == false)
    #expect(rows.first?.publishedAt == (try await writer.testEntryPublishedAt(1)))
    for id in 1...3 { #expect(try await assignedCategory(id, in: writer) != nil) }
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 1)?.primaryFolder == "news")
    #expect(try await writer.categoryAssignmentQueueState().pendingUploads == [1])
  }

  @Test("A stored row wins over a new result, and a new entry with a row is classified at insert")
  func storedRowWins() async throws {
    let writer = try await linkedWriter(entries: [1])
    try await writer.testInsertAssignment(entryID: 1, label: "world")
    try await writer.testInsertAssignment(entryID: 2, label: "tech")

    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    _ = try await writer.persistEntries(try Fixtures.entries([2]), unreadIDs: [2])

    #expect(try await assignedCategory(1, in: writer) == "world")
    #expect(try await assignedCategory(2, in: writer) == "tech")
    #expect(try await writer.testAssignmentRows().allSatisfy { !$0.needsUpload })
  }

  // MARK: - Fetched records

  @Test("A fetched record replaces the category of a classified entry and keeps its timeline position")
  func fetchedRecordReplacesLocalValue() async throws {
    let writer = try await linkedWriter(entries: [1, 2])
    let reader = await DataWriterTestSupport.makeReader(sharing: writer)
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    let publishedBefore = try await writer.testEntryPublishedAt(1)
    let orderBefore = try await timeline(reader)

    let outcome = try await writer.applyFetchedCategoryAssignments([Fixtures.value(1, "world")], deleted: [])

    #expect(try await assignedCategory(1, in: writer) == "world")
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 1)?.primaryFolder == "news")
    #expect(try await writer.testEntryPublishedAt(1) == publishedBefore)
    #expect(try await timeline(reader) == orderBefore)
    #expect(orderBefore == [1, 2])
    #expect(outcome.appliedEntryCount == 1)
    #expect(outcome.supersededUploads == [Fixtures.id(1)])
    let row = try #require(try await writer.testAssignmentRows().first)
    #expect(row.label == "world")
    #expect(row.needsUpload == false)
    #expect(row.publishedAt == Fixtures.recordDate)
  }

  @Test("A record with an unknown label applies as the fallback, and a taxonomy apply that adds the label applies it")
  func unknownLabelWaitsForTheTaxonomy() async throws {
    let writer = try await linkedWriter(entries: [1])

    _ = try await writer.applyFetchedCategoryAssignments([Fixtures.value(1, "remote_news")], deleted: [])

    #expect(try await assignedCategory(1, in: writer) == uncategorizedLabel)
    #expect(try await writer.testAssignmentRows().first?.labelPending == true)
    let baseline = try await writer.taxonomySnapshot().value
    _ = try await writer.applyTaxonomy(TaxonomySyncFixtures.remoteValue(), replacing: baseline)
    #expect(try await assignedCategory(1, in: writer) == "remote_news")
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 1)?.primaryFolder == "remote_folder")
    #expect(try await writer.testAssignmentRows().first?.labelPending == false)
  }

  @Test("A record of a lower generation changes nothing")
  func lowerGenerationRecordIsIgnored() async throws {
    let writer = try await linkedWriter(entries: [1])
    try await writer.resetClassification()

    let outcome = try await writer.applyFetchedCategoryAssignments([Fixtures.value(1, "tech", generation: 0)], deleted: [])

    #expect(outcome.generation == 1)
    #expect(try await assignedCategory(1, in: writer) == nil)
    #expect(try await writer.testAssignmentRows().isEmpty)
  }

  @Test("A record of a higher generation moves the store and keeps the category of every entry")
  func higherGenerationRecordMoves() async throws {
    let writer = try await linkedWriter(entries: [1, 2])
    try await writer.applyClassification(entryID: 2, result: shareable(2, "tech"))

    let outcome = try await writer.applyFetchedCategoryAssignments([Fixtures.value(1, "world", generation: 3)], deleted: [])

    #expect(outcome.movedFrom == 0)
    #expect(try await assignedCategory(1, in: writer) == "world")
    #expect(try await assignedCategory(2, in: writer) == "tech")
    #expect(try await writer.testAssignmentRows().map(\.entryID) == [1])
    let state = try await writer.categoryAssignmentQueueState()
    #expect(state.generation == 3)
    #expect(state.currentZoneConfirmed)
    #expect(state.pendingUploads.isEmpty)
  }

  @Test("A record of a higher generation for an entry with a row changes that row in place")
  func higherGenerationRecordReplacesExistingRow() async throws {
    let writer = try await linkedWriter(entries: [1, 2])
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    try await writer.applyClassification(entryID: 2, result: shareable(2, "tech"))

    let outcome = try await writer.applyFetchedCategoryAssignments([Fixtures.value(2, "world", generation: 1)], deleted: [])

    #expect(outcome.movedFrom == 0)
    #expect(outcome.supersededUploads.isEmpty)
    let rows = try await writer.testAssignmentRows()
    #expect(rows.map(\.entryID) == [2])
    #expect(rows.first?.label == "world")
    #expect(rows.first?.needsUpload == false)
    #expect(try await assignedCategory(2, in: writer) == "world")
    #expect(try await assignedCategory(1, in: writer) == "tech")
  }

  // MARK: - Sent changes

  @Test("A conflict applies the value of iCloud: the first write wins")
  func conflictAppliesServerValue() async throws {
    let writer = try await linkedWriter(entries: [1, 2, 3])
    for id in 1...3 { try await writer.applyClassification(entryID: id, result: shareable(id, "tech")) }

    let outcome = try await writer.applySentCategoryAssignments(
      saved: [Fixtures.id(3)], conflicts: [(Fixtures.id(1), Fixtures.value(1, "world").1), (Fixtures.id(2), nil)],
      deleted: [])

    #expect(outcome.appliedEntryCount == 1)
    #expect(try await assignedCategory(1, in: writer) == "world")
    #expect(try await assignedCategory(2, in: writer) == "tech")
    let rows = try await writer.testAssignmentRows()
    #expect(rows.map(\.label) == ["world", "tech", "tech"])
    #expect(rows.allSatisfy { !$0.needsUpload })
    #expect(try await writer.categoryAssignmentQueueState().pendingUploads.isEmpty)
  }

  // MARK: - Reclassify All

  @Test("Reclassify All empties the rows, raises the generation, and queues the old zone delete in one commit")
  func resetWipesInOneCommit() async throws {
    let writer = try await linkedWriter(entries: [1, 2])
    try await writer.applyClassification(entryID: 1, result: shareable(1, "world"))
    try await writer.saveCategoryAssignmentEngineState(Data([1]))

    try await writer.resetClassification()

    #expect(try await writer.testAssignmentRows().isEmpty)
    let state = try await writer.categoryAssignmentQueueState()
    #expect(state.generation == 1)
    #expect(state.zonesToDelete == [0])
    #expect(!state.currentZoneConfirmed)
    #expect(state.engineState == Data([1]))
    #expect(state.changes == [.deleteZone(generation: 0), .saveZone(generation: 1)])
    let entry = try #require(try await writer.fetchEntrySnapshot(feedbinEntryID: 1))
    #expect(!entry.isClassified)
    #expect(entry.primaryCategory == "world")
  }

  @Test("A failed save of the wipe changes nothing, and a reopened store continues the wipe")
  func failedWipeChangesNothing() async throws {
    let store = try FailingWriteStore()
    defer { store.removeFolder() }
    let (writer, _) = try await store.makeWriterAndReader()
    try await Fixtures.seed(writer, entries: [1])
    await writer.attachCategoryAssignmentLink(Fixtures.recordingLink)
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    try store.installFailingTrigger("INSERT", on: "ZCLOUDSYNCSTATE")

    await #expect(throws: (any Error).self) { try await writer.resetClassification() }

    #expect(try await assignedCategory(1, in: writer) == "tech")
    #expect(try await writer.testAssignmentRows().count == 1)
    #expect(try await writer.categoryAssignmentQueueState().generation == 0)
    try store.dropFailingTrigger()
    try await writer.resetClassification()
    let (reopened, _) = try await store.makeWriterAndReader()
    #expect(try await reopened.categoryAssignmentQueueState().changes == [.deleteZone(generation: 0), .saveZone(generation: 1)])
    #expect(try await reopened.fetchUnclassifiedInputs(cutoffDate: .distantPast, limit: 10).map(\.entryID) == [1])
  }

  // MARK: - Zones

  @Test("A deleted current zone moves to the next generation and keeps the category of every entry")
  func deletedCurrentZoneMoves() async throws {
    let writer = try await linkedWriter(entries: [1])
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))

    let outcome = try await writer.applyFetchedCategoryAssignmentZones(existing: [], deleted: [0])

    #expect(outcome.generation == 1)
    #expect(outcome.movedFrom == 0)
    #expect(try await writer.testAssignmentRows().isEmpty)
    #expect(try await assignedCategory(1, in: writer) == "tech")
    #expect(try await writer.categoryAssignmentQueueState().changes == [.saveZone(generation: 1)])
  }

  @Test("A higher zone moves to it and queues the delete of each lower zone that exists")
  func higherZoneMoves() async throws {
    let writer = try await linkedWriter(entries: [])

    let outcome = try await writer.applyFetchedCategoryAssignmentZones(existing: [0, 2], deleted: [])

    #expect(outcome.generation == 2)
    #expect(outcome.addedZoneDeletes == [0])
    let state = try await writer.categoryAssignmentQueueState()
    #expect(state.currentZoneConfirmed)
    #expect(state.changes == [.deleteZone(generation: 0)])
  }

  // MARK: - Retention

  @Test("The purge marks old rows for their delete, and a marked row never applies to an entry")
  func purgeMarksRowsAndMarkedRowsNeverApply() async throws {
    let writer = try await linkedWriter(entries: [1, 2])
    let old = Date().addingTimeInterval(-40 * 86_400)
    try await writer.testInsertAssignment(entryID: 1, publishedAt: old, label: "world")
    try await writer.testInsertAssignment(entryID: 5, publishedAt: old, label: "world")
    try await writer.testInsertAssignment(entryID: 6, label: "tech", needsDelete: true)

    _ = try await writer.purgeEntriesOlderThan(30)
    try await writer.applyClassification(entryID: 2, result: shareable(2, "tech"))
    _ = try await writer.applyFetchedCategoryAssignments([Fixtures.value(5, "tech")], deleted: [])
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    _ = try await writer.persistEntries(try Fixtures.entries([5, 6]), unreadIDs: [5, 6])

    let rows = try await writer.testAssignmentRows()
    #expect(rows.map(\.entryID) == [1, 2, 5, 6])
    #expect(rows.map(\.needsDelete) == [true, false, true, true])
    #expect(rows.first { $0.entryID == 5 }?.label == "world")
    #expect(try await assignedCategory(1, in: writer) == "tech")
    #expect(try await assignedCategory(5, in: writer) == nil)
    #expect(try await assignedCategory(6, in: writer) == nil)
    let state = try await writer.categoryAssignmentQueueState()
    #expect(state.pendingDeletes == [1, 5, 6])
    #expect(state.pendingUploads == [2])
  }

  @Test("A confirmed delete removes only a marked row")
  func confirmedDeleteRemovesMarkedRow() async throws {
    let writer = try await linkedWriter(entries: [])
    try await writer.testInsertAssignment(entryID: 1, label: "tech", needsDelete: true)
    try await writer.testInsertAssignment(entryID: 2, label: "tech")

    _ = try await writer.applySentCategoryAssignments(saved: [], conflicts: [], deleted: [Fixtures.id(1), Fixtures.id(2)])

    #expect(try await writer.testAssignmentRows().map(\.entryID) == [2])
  }

  // MARK: - Account

  @Test("An account clear empties the rows and the engine state and keeps the category of every entry")
  func accountClearKeepsCategories() async throws {
    let writer = try await linkedWriter(entries: [1])
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    try await writer.saveCategoryAssignmentEngineState(Data([7]))
    #expect(try await writer.categoryAssignmentQueueState().engineState == Data([7]))

    try await writer.clearCategoryAssignments()

    #expect(try await writer.testAssignmentRows().isEmpty)
    #expect(try await writer.categoryAssignmentQueueState().engineState == nil)
    #expect(try await assignedCategory(1, in: writer) == "tech")
  }
}
