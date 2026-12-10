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

  private func shareable(_ id: Int, _ label: String) -> ClassificationResult { Fixtures.shareable(id, label) }

  // MARK: - Results

  @Test("Only a shareable result records a row that waits for its upload, and only while the link records")
  func onlyShareableResultsRecord() async throws {
    let writer = try await linkedWriter(entries: [1, 2, 3])

    try await writer.applyClassification(entryID: 1, result: shareable(1, "world"))
    try await writer.applyClassification(entryID: 2, result: ClassificationResult(entryID: 2, categoryLabel: "tech"))
    await writer.attachCategoryAssignmentLink(Fixtures.readingLink)
    try await writer.applyClassification(entryID: 3, result: shareable(3, "tech"))

    let rows = try await writer.testAssignmentRows()
    #expect(rows.map(\.entryID) == [1])
    #expect(rows.first?.label == "world")
    #expect(rows.first?.needsUpload == true)
    #expect(rows.first?.publishedAt == (try await writer.testEntryPublishedAt(1)))
    for id in 1...3 { #expect(try await assignedCategory(id, in: writer) != nil) }
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 1)?.primaryFolder == "news")
    #expect(try await writer.categoryAssignmentQueueState().pendingUploads == [1])
  }

  @Test("A result applies only to a pending entry, also to a pending entry that has a row")
  func resultAppliesOnlyToPendingEntry() async throws {
    let writer = try await linkedWriter(entries: [1, 2])
    try await writer.applyClassification(entryID: 1, result: shareable(1, "world"))
    try await writer.testInsertAssignment(entryID: 2, label: "world")

    let classifiedApplied = try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    let pendingApplied = try await writer.applyClassification(entryID: 2, result: shareable(2, "tech"))

    #expect(!classifiedApplied)
    #expect(pendingApplied)
    #expect(try await assignedCategory(1, in: writer) == "world")
    #expect(try await assignedCategory(2, in: writer) == "tech")
    let rows = try await writer.testAssignmentRows()
    #expect(rows.map(\.label) == ["world", "world"])
    #expect(rows.map(\.needsUpload) == [true, false])
  }

  @Test("Without a link no row applies at insert, the purge marks no row, and no result records")
  func noLinkReadsNoRows() async throws {
    let writer = try await Fixtures.makeWriter(entries: [])
    let old = Date().addingTimeInterval(-40 * 86_400)
    try await writer.testInsertAssignment(entryID: 1, label: "world")
    try await writer.testInsertAssignment(entryID: 7, publishedAt: old, label: "tech")

    _ = try await writer.persistEntries(try Fixtures.entries([1, 2]), unreadIDs: [1, 2])
    _ = try await writer.purgeEntriesOlderThan(30)
    try await writer.applyClassification(entryID: 2, result: shareable(2, "tech"))

    #expect(try await assignedCategory(1, in: writer) == nil)
    #expect(try await assignedCategory(2, in: writer) == "tech")
    #expect(try await writer.testAssignmentRows().map(\.needsDelete) == [false, false])
    await writer.attachCategoryAssignmentLink(Fixtures.readingLink)
    try await writer.testInsertAssignment(entryID: 4, label: "world")
    _ = try await writer.persistEntries(try Fixtures.entries([4]), unreadIDs: [4])
    _ = try await writer.purgeEntriesOlderThan(30)
    #expect(try await assignedCategory(4, in: writer) == "world")
    #expect(try await writer.testAssignmentRows().filter(\.needsDelete).map(\.entryID) == [1, 4, 7])
  }

  // MARK: - Reclassify All

  @Test("Reclassify All resets the entries, keeps every row and its label, and clears only the flags")
  func resetKeepsRows() async throws {
    let writer = try await linkedWriter(entries: [1, 2, 3])
    try await writer.applyClassification(entryID: 1, result: shareable(1, "world"))
    _ = try await writer.applyFetchedCategoryAssignments([Fixtures.value(2, "remote_news")], deleted: [])
    #expect(try await writer.testAssignmentRows().map(\.needsUpload) == [true, false])
    #expect(try await writer.testAssignmentRows().map(\.labelPending) == [false, true])

    try await writer.resetClassification()

    let rows = try await writer.testAssignmentRows()
    #expect(rows.map(\.entryID) == [1, 2])
    #expect(rows.map(\.label) == ["world", "remote_news"])
    #expect(rows.allSatisfy { !$0.needsUpload && !$0.labelPending })
    #expect(try await writer.fetchUnclassifiedInputs(cutoffDate: .distantPast, limit: 10).count == 3)
    #expect(try await writer.categoryAssignmentQueueState() == CategoryAssignmentQueueState(pendingUploads: [], pendingDeletes: []))
  }

  @Test("After Reclassify All a result applies to each entry, uploads nothing for a row, and records a first write without one")
  func resultsAfterReset() async throws {
    let writer = try await linkedWriter(entries: [1, 2])
    try await writer.applyClassification(entryID: 1, result: shareable(1, "world"))
    try await writer.resetClassification()

    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    try await writer.applyClassification(entryID: 2, result: shareable(2, "tech"))

    #expect(try await assignedCategory(1, in: writer) == "tech")
    #expect(try await assignedCategory(2, in: writer) == "tech")
    let rows = try await writer.testAssignmentRows()
    #expect(rows.map(\.label) == ["world", "tech"])
    #expect(rows.map(\.needsUpload) == [false, true])
    let entry = try #require(try await writer.fetchEntrySnapshot(feedbinEntryID: 1))
    #expect(entry.primaryFolder == "")
  }

  @Test("A second delivery of a record changes no Reclassify All result, and a different record replaces a pending upload")
  func secondDeliveryChangesNoEntry() async throws {
    let writer = try await linkedWriter(entries: [1, 2])
    _ = try await writer.applyFetchedCategoryAssignments([Fixtures.value(1, "world")], deleted: [])
    try await writer.resetClassification()
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    try await writer.applyClassification(entryID: 2, result: shareable(2, "tech"))

    let applied = try await writer.applyFetchedCategoryAssignments(
      [Fixtures.value(1, "world"), Fixtures.value(2, "world")], deleted: [])

    #expect(applied == 1)
    #expect(try await assignedCategory(1, in: writer) == "tech")
    #expect(try await assignedCategory(2, in: writer) == "world")
    let rows = try await writer.testAssignmentRows()
    #expect(rows.map(\.label) == ["world", "world"])
    #expect(rows.allSatisfy { !$0.needsUpload })
  }

  @Test("A failed save of Reclassify All changes nothing")
  func failedResetChangesNothing() async throws {
    let store = try FailingWriteStore()
    defer { store.removeFolder() }
    let (writer, _) = try await store.makeWriterAndReader()
    try await Fixtures.seed(writer, entries: [1])
    await writer.attachCategoryAssignmentLink(Fixtures.recordingLink)
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    try store.installFailingTrigger("UPDATE", on: "ZCATEGORYASSIGNMENTRECORD")

    await #expect(throws: (any Error).self) { try await writer.resetClassification() }

    #expect(try await assignedCategory(1, in: writer) == "tech")
    #expect(try await writer.testAssignmentRows().map(\.needsUpload) == [true])
  }

  @Test("A reopened store during Reclassify All continues from the store and applies no old value")
  func restartContinuesReclassification() async throws {
    let store = try FailingWriteStore()
    defer { store.removeFolder() }
    let (writer, _) = try await store.makeWriterAndReader()
    try await Fixtures.seed(writer, entries: [1, 2])
    await writer.attachCategoryAssignmentLink(Fixtures.recordingLink)
    _ = try await writer.applyFetchedCategoryAssignments([Fixtures.value(1, "world"), Fixtures.value(2, "world")], deleted: [])
    try await writer.resetClassification()
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))

    let (reopened, _) = try await store.makeWriterAndReader()
    await reopened.attachCategoryAssignmentLink(Fixtures.recordingLink)
    _ = try await reopened.persistEntries(try Fixtures.entries([1, 2]), unreadIDs: [1, 2])
    let taxonomy = try await reopened.taxonomySnapshot().value
    _ = try await reopened.applyTaxonomy(taxonomy, replacing: taxonomy)

    #expect(try await assignedCategory(1, in: reopened) == "tech")
    #expect(try await assignedCategory(2, in: reopened) == nil)
    try await reopened.applyClassification(entryID: 2, result: shareable(2, "tech"))
    #expect(try await assignedCategory(2, in: reopened) == "tech")
    #expect(try await reopened.categoryAssignmentQueueState().pendingUploads.isEmpty)
  }

  // MARK: - Fetched records

  @Test("A fetched record replaces the category of a classified entry and keeps its timeline position")
  func fetchedRecordReplacesLocalValue() async throws {
    let writer = try await linkedWriter(entries: [1, 2])
    let reader = await DataWriterTestSupport.makeReader(sharing: writer)
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    let publishedBefore = try await writer.testEntryPublishedAt(1)
    let orderBefore = try await timeline(reader)

    let applied = try await writer.applyFetchedCategoryAssignments([Fixtures.value(1, "world")], deleted: [])

    #expect(applied == 1)
    #expect(try await assignedCategory(1, in: writer) == "world")
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 1)?.primaryFolder == "news")
    #expect(try await writer.testEntryPublishedAt(1) == publishedBefore)
    #expect(try await timeline(reader) == orderBefore)
    #expect(orderBefore == [1, 2])
    let row = try #require(try await writer.testAssignmentRows().first)
    #expect(row.label == "world")
    #expect(!row.needsUpload)
    #expect(row.publishedAt == Fixtures.recordDate)
  }

  @Test("A record in both lists of one event is deleted, with and without a row")
  func recordInBothListsIsDeleted() async throws {
    let writer = try await linkedWriter(entries: [1, 2])
    try await writer.testInsertAssignment(entryID: 1, label: "tech")

    let applied = try await writer.applyFetchedCategoryAssignments(
      [Fixtures.value(1, "world"), Fixtures.value(2, "world")], deleted: [1, 2])

    #expect(applied == 0)
    #expect(try await writer.testAssignmentRows().isEmpty)
    #expect(try await assignedCategory(2, in: writer) == nil)
  }

  @Test("A record with an unknown label applies as the fallback, and a received taxonomy that adds the label applies it")
  func unknownLabelWaitsForReceivedTaxonomy() async throws {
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

  @Test("A local add of the label applies a flagged row at once, and an unrelated received edit applies no other label")
  func localAddAppliesFlaggedRow() async throws {
    let writer = try await linkedWriter(entries: [1, 2])
    _ = try await writer.applyFetchedCategoryAssignments(
      [Fixtures.value(1, "science"), Fixtures.value(2, "sports")], deleted: [])

    try await writer.addCategory(label: "science", displayName: "Science", description: "Science", sortOrder: 3)
    #expect(try await assignedCategory(1, in: writer) == "science")
    let baseline = try await writer.taxonomySnapshot().value
    let renamed = TaxonomyValue(
      folders: baseline.folders.map { TaxonomyValue.Folder(label: $0.label, displayName: "Renamed", sortOrder: $0.sortOrder) },
      categories: baseline.categories, fallback: baseline.fallback)
    _ = try await writer.applyTaxonomy(renamed, replacing: baseline)

    #expect(try await assignedCategory(2, in: writer) == uncategorizedLabel)
    #expect(try await writer.testAssignmentRows().map(\.labelPending) == [false, true])
  }

  // MARK: - Sent changes

  @Test("A conflict applies a valid value of iCloud, and a conflict without one deletes the row and keeps the category")
  func conflicts() async throws {
    let writer = try await linkedWriter(entries: [1, 2, 3])
    for id in 1...3 { try await writer.applyClassification(entryID: id, result: shareable(id, "tech")) }

    let applied = try await writer.applySentCategoryAssignments(
      saved: [3], conflicts: [(1, Fixtures.value(1, "world")), (2, nil)], deleted: [])

    #expect(applied == 1)
    #expect(try await assignedCategory(1, in: writer) == "world")
    #expect(try await assignedCategory(2, in: writer) == "tech")
    let rows = try await writer.testAssignmentRows()
    #expect(rows.map(\.entryID) == [1, 3])
    #expect(rows.allSatisfy { !$0.needsUpload })
    #expect(try await writer.categoryAssignmentQueueState().pendingUploads.isEmpty)
    _ = try await writer.applyFetchedCategoryAssignments([Fixtures.value(2, "world")], deleted: [])
    #expect(try await assignedCategory(2, in: writer) == "world")
  }

  @Test("A confirmed delete removes only a marked row")
  func confirmedDeleteRemovesMarkedRow() async throws {
    let writer = try await linkedWriter(entries: [])
    try await writer.testInsertAssignment(entryID: 1, label: "tech", needsDelete: true)
    try await writer.testInsertAssignment(entryID: 2, label: "tech")

    _ = try await writer.applySentCategoryAssignments(saved: [], conflicts: [], deleted: [1, 2])

    #expect(try await writer.testAssignmentRows().map(\.entryID) == [2])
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
    #expect(state.changes(includesSaves: false) == [.deleteRecord(1), .deleteRecord(5), .deleteRecord(6)])
    #expect(
      state.changes(includesSaves: true) == [.saveZone, .saveRecord(2), .deleteRecord(1), .deleteRecord(5), .deleteRecord(6)])
  }

  // MARK: - Zone and account

  @Test("A deleted zone deletes every row and keeps the category of every entry")
  func zoneDeletionDeletesRows() async throws {
    let writer = try await linkedWriter(entries: [1])
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    try await writer.saveCategoryAssignmentEngineState(Data([3]))

    try await writer.deleteCategoryAssignmentRows()

    #expect(try await writer.testAssignmentRows().isEmpty)
    #expect(try await assignedCategory(1, in: writer) == "tech")
    #expect(try await writer.categoryAssignmentEngineState() == Data([3]))
  }

  @Test("An account clear deletes the rows and the CloudSyncState row and keeps the category of every entry")
  func accountClearKeepsCategories() async throws {
    let writer = try await linkedWriter(entries: [1])
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    try await writer.saveCategoryAssignmentEngineState(Data([7]))
    #expect(try await writer.categoryAssignmentEngineState() == Data([7]))

    try await writer.clearCategoryAssignments()

    #expect(try await writer.testAssignmentRows().isEmpty)
    #expect(try await writer.testCloudSyncStateCount() == 0)
    #expect(try await writer.categoryAssignmentEngineState() == nil)
    #expect(try await assignedCategory(1, in: writer) == "tech")
  }
}
