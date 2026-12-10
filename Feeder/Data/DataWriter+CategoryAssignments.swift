import Foundation
import OSLog
import SwiftData

// MARK: - DTOs

/// A change of the store that the queue of the cloud engine follows.
nonisolated enum CategoryAssignmentQueueChange: Sendable, Equatable {
  /// A shareable classification result of this entry waits for its upload.
  case recorded(Int)
  /// The purge marked the records of these entries for their delete.
  case expired([Int])
}

/// What `DataWriter` gets from `CategoryAssignmentSync`. A classification
/// result becomes a copy row only while `recordsResults` is true.
nonisolated struct CategoryAssignmentLink: Sendable {
  let recordsResults: Bool
  let queueChanged: @MainActor @Sendable (CategoryAssignmentQueueChange) async -> Void
}

/// The copy rows that wait for iCloud.
nonisolated struct CategoryAssignmentQueueState: Sendable, Equatable {
  /// The entry IDs of the rows that wait for their upload.
  let pendingUploads: [Int]
  /// The entry IDs of the rows that wait for their delete.
  let pendingDeletes: [Int]

  /// The changes that the queue must hold. Saves are in it only when
  /// `includesSaves` is true.
  func changes(includesSaves: Bool) -> [CategoryAssignmentPendingChange] {
    let saves: [CategoryAssignmentPendingChange] =
      includesSaves && !pendingUploads.isEmpty ? [.saveZone] + pendingUploads.map { .saveRecord($0) } : []
    return saves + pendingDeletes.map { .deleteRecord($0) }
  }
}

// MARK: - Operations

/// The store operations of the category assignment sync. Each operation runs
/// every fetch before its first mutation and saves once through `commit()`.
extension DataWriter {
  private static let assignmentLogger = Logger(subsystem: "com.calmdonut.feeder", category: "CategoryAssignments")

  // MARK: Reads

  func categoryAssignmentEngineState() throws -> Data? {
    dispatchPrecondition(condition: .notOnQueue(.main))
    return try cloudSyncStateRow()?.engineState
  }

  func categoryAssignmentQueueState() throws -> CategoryAssignmentQueueState {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let signpost = perfSignposter.beginInterval(PerformanceSignpostName.categoryAssignmentQueue)
    defer { perfSignposter.endInterval(PerformanceSignpostName.categoryAssignmentQueue, signpost) }
    let rows = try modelContext.fetch(
      FetchDescriptor<CategoryAssignmentRecord>(
        predicate: #Predicate<CategoryAssignmentRecord> { $0.needsUpload || $0.needsDelete }))
    return CategoryAssignmentQueueState(
      pendingUploads: rows.filter { $0.needsUpload && !$0.needsDelete }.map(\.entryID).sorted(),
      pendingDeletes: rows.filter(\.needsDelete).map(\.entryID).sorted())
  }

  /// The values of the rows of `entryIDs` that wait for their upload.
  func categoryAssignmentUploads(_ entryIDs: [Int]) throws -> [Int: CategoryAssignmentValue] {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let signpost = perfSignposter.beginInterval(PerformanceSignpostName.categoryAssignmentQueue)
    defer { perfSignposter.endInterval(PerformanceSignpostName.categoryAssignmentQueue, signpost) }
    guard !entryIDs.isEmpty else { return [:] }
    let rows = try modelContext.fetch(
      FetchDescriptor<CategoryAssignmentRecord>(
        predicate: #Predicate<CategoryAssignmentRecord> {
          entryIDs.contains($0.entryID) && $0.needsUpload && !$0.needsDelete
        }))
    return Dictionary(
      rows.map { ($0.entryID, CategoryAssignmentValue(entryID: $0.entryID, publishedAt: $0.publishedAt, label: $0.label)) },
      uniquingKeysWith: { first, _ in first })
  }

  // MARK: Engine state

  func saveCategoryAssignmentEngineState(_ data: Data) throws {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let signpost = perfSignposter.beginInterval(PerformanceSignpostName.categoryAssignmentWrite)
    defer { perfSignposter.endInterval(PerformanceSignpostName.categoryAssignmentWrite, signpost) }
    let stored = try cloudSyncStateRow()
    let state = stored ?? insertCloudSyncState()
    state.engineState = data
    try commit()
  }

  // MARK: Fetched changes

  /// Applies fetched records and record deletions in one commit. Returns the
  /// count of entries whose category changed.
  func applyFetchedCategoryAssignments(_ values: [CategoryAssignmentValue], deleted: [Int]) throws -> Int {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let signpost = perfSignposter.beginInterval(PerformanceSignpostName.categoryAssignmentApply)
    defer { perfSignposter.endInterval(PerformanceSignpostName.categoryAssignmentApply, signpost) }
    let deletedIDs = Set(deleted)
    var latest: [Int: CategoryAssignmentValue] = [:]
    for value in values where !deletedIDs.contains(value.entryID) { latest[value.entryID] = value }
    let rowsByID = try assignmentRowsByID(Array(latest.keys) + Array(deletedIDs))
    let entries = try entriesByID(Array(latest.keys))
    let folders = latest.isEmpty ? [:] : try categoryFolders()

    var appliedEntryCount = 0
    for (entryID, value) in latest.sorted(by: { $0.key < $1.key }) {
      let row: CategoryAssignmentRecord
      if let existing = rowsByID[entryID] {
        if existing.needsDelete { continue }
        existing.needsUpload = false
        // A record never changes, so a record equal to its row is a second
        // delivery and changes no entry.
        if existing.label == value.label, existing.publishedAt == value.publishedAt { continue }
        row = existing
        row.label = value.label
        row.publishedAt = value.publishedAt
      } else {
        row = CategoryAssignmentRecord(entryID: entryID, publishedAt: value.publishedAt, label: value.label)
        modelContext.insert(row)
      }
      row.labelPending = folders[value.label] == nil
      if let entry = entries[entryID], Self.applyAssignmentIfChanged(value.label, to: entry, folders: folders) {
        appliedEntryCount += 1
      }
    }
    for entryID in deletedIDs {
      if let row = rowsByID[entryID] { modelContext.delete(row) }
    }
    try commit()
    return appliedEntryCount
  }

  /// iCloud deleted the zone: every copy row leaves the store, and each
  /// entry keeps its category.
  func deleteCategoryAssignmentRows() throws {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let signpost = perfSignposter.beginInterval(PerformanceSignpostName.categoryAssignmentWrite)
    defer { perfSignposter.endInterval(PerformanceSignpostName.categoryAssignmentWrite, signpost) }
    let rows = try modelContext.fetch(FetchDescriptor<CategoryAssignmentRecord>())
    for row in rows { modelContext.delete(row) }
    try commit()
  }

  // MARK: Sent changes

  /// Applies the results of a send in one commit. Each conflict carries the
  /// valid value of iCloud, or nil. Returns the count of entries whose
  /// category changed.
  func applySentCategoryAssignments(
    saved: [Int], conflicts: [(entryID: Int, server: CategoryAssignmentValue?)], deleted: [Int]
  ) throws -> Int {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let signpost = perfSignposter.beginInterval(PerformanceSignpostName.categoryAssignmentWrite)
    defer { perfSignposter.endInterval(PerformanceSignpostName.categoryAssignmentWrite, signpost) }
    let rowsByID = try assignmentRowsByID(saved + conflicts.map(\.entryID) + deleted)
    let serverEntryIDs = conflicts.compactMap { $0.server == nil ? nil : $0.entryID }
    let entries = try entriesByID(serverEntryIDs)
    let folders = serverEntryIDs.isEmpty ? [:] : try categoryFolders()

    var appliedEntryCount = 0
    for entryID in saved { rowsByID[entryID]?.needsUpload = false }
    for (entryID, server) in conflicts {
      guard let row = rowsByID[entryID], !row.needsDelete else { continue }
      guard let server else {
        modelContext.delete(row)
        continue
      }
      row.needsUpload = false
      row.label = server.label
      row.publishedAt = server.publishedAt
      row.labelPending = folders[server.label] == nil
      if let entry = entries[entryID], Self.applyAssignmentIfChanged(server.label, to: entry, folders: folders) {
        appliedEntryCount += 1
      }
    }
    for entryID in deleted {
      guard let row = rowsByID[entryID], row.needsDelete else { continue }
      modelContext.delete(row)
    }
    try commit()
    return appliedEntryCount
  }

  // MARK: Account

  /// An iCloud sign-out or account switch deletes every copy row and the
  /// `CloudSyncState` row. Each entry keeps its category.
  func clearCategoryAssignments() throws {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let signpost = perfSignposter.beginInterval(PerformanceSignpostName.categoryAssignmentWrite)
    defer { perfSignposter.endInterval(PerformanceSignpostName.categoryAssignmentWrite, signpost) }
    let rows = try modelContext.fetch(FetchDescriptor<CategoryAssignmentRecord>())
    let states = try modelContext.fetch(FetchDescriptor<CloudSyncState>())
    for row in rows { modelContext.delete(row) }
    for state in states { modelContext.delete(state) }
    try commit()
  }

  // MARK: Helpers

  /// The store holds at most one row (`FeederSchemaV5.CloudSyncState`).
  func cloudSyncStateRow() throws -> CloudSyncState? {
    try modelContext.fetch(FetchDescriptor<CloudSyncState>()).first
  }

  /// Call only after `cloudSyncStateRow()` returned nil in the same operation.
  func insertCloudSyncState() -> CloudSyncState {
    let state = CloudSyncState()
    modelContext.insert(state)
    return state
  }

  /// The folder label of each category label, "" for a category at the root.
  func categoryFolders() throws -> [String: String] {
    Dictionary(
      try modelContext.fetch(FetchDescriptor<Category>()).map { ($0.label, $0.folderLabel ?? "") },
      uniquingKeysWith: { first, _ in first })
  }

  /// The copy rows of `entryIDs` that apply to an entry.
  func liveAssignmentRows(entryIDs: [Int]) throws -> [Int: CategoryAssignmentRecord] {
    guard !entryIDs.isEmpty else { return [:] }
    let rows = try modelContext.fetch(
      FetchDescriptor<CategoryAssignmentRecord>(
        predicate: #Predicate<CategoryAssignmentRecord> { entryIDs.contains($0.entryID) && !$0.needsDelete }))
    return Dictionary(rows.map { ($0.entryID, $0) }, uniquingKeysWith: { first, _ in first })
  }

  func entriesByID(_ ids: [Int]) throws -> [Int: Entry] {
    guard !ids.isEmpty else { return [:] }
    let entries = try modelContext.fetch(
      FetchDescriptor<Entry>(predicate: #Predicate<Entry> { ids.contains($0.feedbinEntryID) }))
    return Dictionary(entries.map { ($0.feedbinEntryID, $0) }, uniquingKeysWith: { first, _ in first })
  }

  /// The flagged copy rows whose label `knownLabels` holds.
  func pendingLabelAssignmentRows(knownLabels: Set<String>) throws -> [CategoryAssignmentRecord] {
    try modelContext.fetch(
      FetchDescriptor<CategoryAssignmentRecord>(
        predicate: #Predicate<CategoryAssignmentRecord> { $0.labelPending && !$0.needsDelete })
    ).filter { knownLabels.contains($0.label) }
  }

  /// Every copy row of `entryIDs`, also one that waits for its delete.
  func assignmentRowsByID(_ entryIDs: [Int]) throws -> [Int: CategoryAssignmentRecord] {
    guard !entryIDs.isEmpty else { return [:] }
    let rows = try modelContext.fetch(
      FetchDescriptor<CategoryAssignmentRecord>(
        predicate: #Predicate<CategoryAssignmentRecord> { entryIDs.contains($0.entryID) }))
    return Dictionary(rows.map { ($0.entryID, $0) }, uniquingKeysWith: { first, _ in first })
  }

  /// Gives `entry` the category `label`, or the fallback when `folders` holds
  /// no such category. Returns false for the fallback. The timeline position
  /// does not change: no date field changes.
  @discardableResult
  static func applyAssignment(_ label: String, to entry: Entry, folders: [String: String]) -> Bool {
    let isKnown = folders[label] != nil
    let category = isKnown ? label : uncategorizedLabel
    entry.isClassified = true
    entry.primaryCategory = category
    entry.primaryFolder = folders[category] ?? ""
    return isKnown
  }

  /// `applyAssignment`, and whether the category or the classified state of
  /// `entry` changed.
  static func applyAssignmentIfChanged(_ label: String, to entry: Entry, folders: [String: String]) -> Bool {
    let before = (entry.isClassified, entry.primaryCategory, entry.primaryFolder)
    applyAssignment(label, to: entry, folders: folders)
    return before != (entry.isClassified, entry.primaryCategory, entry.primaryFolder)
  }

  /// Applies each flagged row whose label `folders` holds.
  static func applyPendingLabels(
    _ rows: [CategoryAssignmentRecord], to entries: [Int: Entry], folders: [String: String]
  ) {
    for row in rows where folders[row.label] != nil {
      row.labelPending = false
      if let entry = entries[row.entryID] { applyAssignment(row.label, to: entry, folders: folders) }
    }
  }

  /// A local taxonomy edit that committed applies each flagged row whose label
  /// now exists, in a second commit. A failure keeps the flags for the next
  /// taxonomy commit.
  func applyPendingLabelsAfterTaxonomyCommit() {
    do {
      let folders = try categoryFolders()
      let rows = try pendingLabelAssignmentRows(knownLabels: Set(folders.keys))
      guard !rows.isEmpty else { return }
      let entries = try entriesByID(rows.map(\.entryID))
      Self.applyPendingLabels(rows, to: entries, folders: folders)
      try commit()
    } catch {
      Self.assignmentLogger.error("The apply of flagged category assignments after a taxonomy edit failed")
    }
  }
}
