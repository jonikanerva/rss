import Foundation
import OSLog
import SwiftData

// MARK: - DTOs

/// A change of the store that the queue of the cloud engine must follow.
nonisolated enum CategoryAssignmentQueueChange: Sendable, Equatable {
  /// A shareable classification result waits for its upload.
  case recorded(CategoryAssignmentRecordID)
  /// Reclassify All emptied the stored assignments and raised the generation.
  case wiped(from: Int, to: Int)
  /// The purge marked these records for their delete in iCloud.
  case expired([CategoryAssignmentRecordID])
}

/// What `DataWriter` gets from `CategoryAssignmentSync`. A classification
/// result becomes a stored assignment only while `recordsResults` is true.
nonisolated struct CategoryAssignmentLink: Sendable {
  let recordsResults: Bool
  let queueChanged: @MainActor @Sendable (CategoryAssignmentQueueChange) async -> Void
}

/// The store state that the queue of the cloud engine follows.
nonisolated struct CategoryAssignmentQueueState: Sendable, Equatable {
  let engineState: Data?
  let generation: Int
  let zonesToDelete: [Int]
  let currentZoneConfirmed: Bool
  /// The entry IDs of the stored assignments that wait for their upload.
  let pendingUploads: [Int]
  /// The entry IDs of the stored assignments that wait for their delete.
  let pendingDeletes: [Int]

  /// The changes that the queue must hold.
  var changes: [CategoryAssignmentPendingChange] {
    zonesToDelete.map { .deleteZone(generation: $0) }
      + (currentZoneConfirmed ? [] : [.saveZone(generation: generation)])
      + pendingUploads.map { .saveRecord(CategoryAssignmentRecordID(generation: generation, entryID: $0)) }
      + pendingDeletes.map { .deleteRecord(CategoryAssignmentRecordID(generation: generation, entryID: $0)) }
  }
}

/// The result of an apply of fetched or sent changes.
nonisolated struct CategoryAssignmentApplyOutcome: Sendable, Equatable {
  /// The current generation after the apply.
  let generation: Int
  /// The generation before a move, or nil when the generation stayed.
  let movedFrom: Int?
  /// The count of entries whose category changed.
  let appliedEntryCount: Int
  /// Pending uploads that a value of iCloud replaced.
  let supersededUploads: [CategoryAssignmentRecordID]
}

/// The result of an apply of fetched zone changes.
nonisolated struct CategoryAssignmentZoneOutcome: Sendable, Equatable {
  let generation: Int
  let movedFrom: Int?
  /// Lower zones that now wait for their delete.
  let addedZoneDeletes: [Int]
}

// MARK: - Operations

/// The writes of the category assignment sync (`STACK.md § 5 → Category
/// assignment sync`). Each operation runs every fetch before its first
/// mutation and saves once through `commit()`. A stored assignment of the
/// current generation is a row of `CategoryAssignmentRecord`; a move to
/// another generation deletes every row.
extension DataWriter {
  private static let assignmentLogger = Logger(subsystem: "com.calmdonut.feeder", category: "CategoryAssignments")

  // MARK: Reads

  func categoryAssignmentQueueState() throws -> CategoryAssignmentQueueState {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let state = try cloudSyncStateRow()
    let rows = try modelContext.fetch(
      FetchDescriptor<CategoryAssignmentRecord>(
        predicate: #Predicate<CategoryAssignmentRecord> { $0.needsUpload || $0.needsDelete }))
    return CategoryAssignmentQueueState(
      engineState: state?.engineState,
      generation: state?.zoneGeneration ?? 0,
      zonesToDelete: state?.zonesToDelete ?? [],
      currentZoneConfirmed: state?.currentZoneConfirmed ?? false,
      pendingUploads: rows.filter { $0.needsUpload && !$0.needsDelete }.map(\.entryID).sorted(),
      pendingDeletes: rows.filter(\.needsDelete).map(\.entryID).sorted())
  }

  /// The values of the pending uploads in `ids`. An ID of another generation,
  /// or of a row that waits for no upload, has no value.
  func categoryAssignmentUploads(
    _ ids: [CategoryAssignmentRecordID]
  ) throws -> [CategoryAssignmentRecordID: CategoryAssignmentValue] {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let generation = try cloudSyncStateRow()?.zoneGeneration ?? 0
    let entryIDs = ids.filter { $0.generation == generation }.map(\.entryID)
    let rows = try modelContext.fetch(
      FetchDescriptor<CategoryAssignmentRecord>(
        predicate: #Predicate<CategoryAssignmentRecord> {
          entryIDs.contains($0.entryID) && $0.needsUpload && !$0.needsDelete
        }))
    return Dictionary(
      uniqueKeysWithValues: rows.map {
        (
          CategoryAssignmentRecordID(generation: generation, entryID: $0.entryID),
          CategoryAssignmentValue(entryID: $0.entryID, publishedAt: $0.publishedAt, label: $0.label)
        )
      })
  }

  // MARK: Engine state

  func saveCategoryAssignmentEngineState(_ data: Data?) throws {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let stored = try cloudSyncStateRow()
    let state = stored ?? insertCloudSyncState()
    state.engineState = data
    try commit()
  }

  // MARK: Fetched changes

  /// Moves to the generation of `CategoryAssignmentCloudMapping.targetGeneration`
  /// and queues the delete of each lower zone that still exists.
  func applyFetchedCategoryAssignmentZones(existing: [Int], deleted: [Int]) throws -> CategoryAssignmentZoneOutcome {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let stored = try cloudSyncStateRow()
    let current = stored?.zoneGeneration ?? 0
    let target = CategoryAssignmentCloudMapping.targetGeneration(current: current, existing: existing, deleted: deleted)
    let rows = target == current ? [] : try modelContext.fetch(FetchDescriptor<CategoryAssignmentRecord>())

    let state = stored ?? insertCloudSyncState()
    if target != current {
      for row in rows { modelContext.delete(row) }
      state.zoneGeneration = target
      state.currentZoneConfirmed = false
    }
    if existing.contains(target) { state.currentZoneConfirmed = true }
    let addedZoneDeletes = Set(existing.filter { $0 < target && !state.zonesToDelete.contains($0) }).sorted()
    state.zonesToDelete.append(contentsOf: addedZoneDeletes)
    state.zonesToDelete.removeAll { deleted.contains($0) }
    try commit()
    if target != current {
      Self.assignmentLogger.notice("Moved the category assignments to a new zone generation")
    }
    return CategoryAssignmentZoneOutcome(
      generation: target, movedFrom: target == current ? nil : current, addedZoneDeletes: addedZoneDeletes)
  }

  /// Applies fetched records in one commit. A record of a lower generation
  /// changes nothing. A record of a higher generation first moves the store
  /// to that generation. A fetched value replaces a local value, also a
  /// pending upload, and applies to an entry without a classification.
  func applyFetchedCategoryAssignments(
    _ values: [(CategoryAssignmentRecordID, CategoryAssignmentValue)], deleted: [CategoryAssignmentRecordID]
  ) throws -> CategoryAssignmentApplyOutcome {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let signpost = perfSignposter.beginInterval(PerformanceSignpostName.categoryAssignmentApply)
    defer { perfSignposter.endInterval(PerformanceSignpostName.categoryAssignmentApply, signpost) }
    let stored = try cloudSyncStateRow()
    let current = stored?.zoneGeneration ?? 0
    let target = max(current, values.map(\.0.generation).max() ?? current)
    var latest: [Int: CategoryAssignmentValue] = [:]
    for (id, value) in values where id.generation == target { latest[value.entryID] = value }
    let deletedIDs = deleted.filter { $0.generation == target }.map(\.entryID)
    let rows =
      target == current
      ? try assignmentRows(entryIDs: Array(latest.keys) + deletedIDs)
      : try modelContext.fetch(FetchDescriptor<CategoryAssignmentRecord>())
    let entries = try entriesByID(Array(latest.keys))
    let folders = latest.isEmpty ? [:] : try categoryFolders()

    var rowsByID = Dictionary(rows.map { ($0.entryID, $0) }, uniquingKeysWith: { first, _ in first })
    if target != current {
      // A row of a fetched entry changes in place: a delete and an insert of
      // one unique `entryID` in one save is not a supported SwiftData path.
      for row in rows where latest[row.entryID] == nil { modelContext.delete(row) }
      rowsByID = rowsByID.filter { latest[$0.key] != nil }
      for row in rowsByID.values {
        row.needsUpload = false
        row.needsDelete = false
      }
      let state = stored ?? insertCloudSyncState()
      state.zoneGeneration = target
      state.currentZoneConfirmed = true
    }
    var superseded: [CategoryAssignmentRecordID] = []
    var appliedEntryCount = 0
    for (entryID, value) in latest.sorted(by: { $0.key < $1.key }) {
      let row: CategoryAssignmentRecord
      if let existing = rowsByID[entryID] {
        if existing.needsDelete { continue }
        if existing.needsUpload { superseded.append(CategoryAssignmentRecordID(generation: target, entryID: entryID)) }
        row = existing
        row.label = value.label
        row.publishedAt = value.publishedAt
        row.needsUpload = false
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
      guard let row = rowsByID[entryID] else { continue }
      if row.needsUpload { superseded.append(CategoryAssignmentRecordID(generation: target, entryID: entryID)) }
      modelContext.delete(row)
    }
    try commit()
    return CategoryAssignmentApplyOutcome(
      generation: target, movedFrom: target == current ? nil : current, appliedEntryCount: appliedEntryCount,
      supersededUploads: superseded)
  }

  // MARK: Sent changes

  /// Applies the results of a send in one commit. A saved record waits for no
  /// upload. A conflict applies the value of iCloud: the first write wins. A
  /// conflict without a valid value of iCloud keeps the local value. A deleted
  /// record, also one that iCloud no longer holds, leaves the store. IDs of
  /// another generation change nothing.
  func applySentCategoryAssignments(
    saved: [CategoryAssignmentRecordID], conflicts: [(CategoryAssignmentRecordID, CategoryAssignmentValue?)],
    deleted: [CategoryAssignmentRecordID]
  ) throws -> CategoryAssignmentApplyOutcome {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let generation = try cloudSyncStateRow()?.zoneGeneration ?? 0
    let savedIDs = saved.filter { $0.generation == generation }.map(\.entryID)
    var serverValues: [Int: CategoryAssignmentValue?] = [:]
    for (id, value) in conflicts where id.generation == generation { serverValues[id.entryID] = .some(value) }
    let deletedIDs = deleted.filter { $0.generation == generation }.map(\.entryID)
    let rowsByID = Dictionary(
      try assignmentRows(entryIDs: savedIDs + Array(serverValues.keys) + deletedIDs).map { ($0.entryID, $0) },
      uniquingKeysWith: { first, _ in first })
    let serverEntryIDs = serverValues.compactMap { $0.value == nil ? nil : $0.key }
    let entries = try entriesByID(serverEntryIDs)
    let folders = serverEntryIDs.isEmpty ? [:] : try categoryFolders()

    var appliedEntryCount = 0
    for entryID in savedIDs { if let row = rowsByID[entryID] { row.needsUpload = false } }
    for (entryID, value) in serverValues {
      guard let row = rowsByID[entryID], !row.needsDelete else { continue }
      row.needsUpload = false
      guard let value else { continue }
      row.label = value.label
      row.publishedAt = value.publishedAt
      row.labelPending = folders[value.label] == nil
      if let entry = entries[entryID], Self.applyAssignmentIfChanged(value.label, to: entry, folders: folders) {
        appliedEntryCount += 1
      }
    }
    for entryID in deletedIDs {
      guard let row = rowsByID[entryID], row.needsDelete else { continue }
      modelContext.delete(row)
    }
    try commit()
    return CategoryAssignmentApplyOutcome(
      generation: generation, movedFrom: nil, appliedEntryCount: appliedEntryCount, supersededUploads: [])
  }

  /// A saved current zone needs no new save. A deleted zone, also one that
  /// iCloud no longer holds, leaves the delete queue.
  func applySentCategoryAssignmentZones(saved: [Int], deleted: [Int]) throws {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let stored = try cloudSyncStateRow()
    let state = stored ?? insertCloudSyncState()
    if saved.contains(state.zoneGeneration) { state.currentZoneConfirmed = true }
    state.zonesToDelete.removeAll { deleted.contains($0) }
    try commit()
  }

  /// After a save to a missing zone and a fetch that kept `generation`, the
  /// current zone needs a new save. Returns false when the generation moved.
  func reopenCurrentCategoryAssignmentZone(generation: Int) throws -> Bool {
    dispatchPrecondition(condition: .notOnQueue(.main))
    guard let state = try cloudSyncStateRow(), state.zoneGeneration == generation else { return generation == 0 }
    state.currentZoneConfirmed = false
    try commit()
    return true
  }

  // MARK: Account

  /// An iCloud sign-out or account switch empties the stored assignments and
  /// the engine state. Each entry keeps its category.
  func clearCategoryAssignments() throws {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let rows = try modelContext.fetch(FetchDescriptor<CategoryAssignmentRecord>())
    let stored = try cloudSyncStateRow()
    for row in rows { modelContext.delete(row) }
    let state = stored ?? insertCloudSyncState()
    state.engineState = nil
    state.currentZoneConfirmed = false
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

  /// The stored assignments of `entryIDs` that apply to an entry.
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

  /// The flagged assignments whose label `knownLabels` holds.
  func pendingLabelAssignmentRows(becomingKnownIn knownLabels: Set<String>) throws -> [CategoryAssignmentRecord] {
    try modelContext.fetch(
      FetchDescriptor<CategoryAssignmentRecord>(
        predicate: #Predicate<CategoryAssignmentRecord> { $0.labelPending && !$0.needsDelete })
    ).filter { knownLabels.contains($0.label) }
  }

  /// Every stored assignment of `entryIDs`, also one that waits for its delete.
  func assignmentRows(entryIDs: [Int]) throws -> [CategoryAssignmentRecord] {
    guard !entryIDs.isEmpty else { return [] }
    return try modelContext.fetch(
      FetchDescriptor<CategoryAssignmentRecord>(
        predicate: #Predicate<CategoryAssignmentRecord> { entryIDs.contains($0.entryID) }))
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

  /// Applies each flagged assignment whose label `folders` now holds.
  static func applyPendingLabels(
    _ rows: [CategoryAssignmentRecord], to entries: [Int: Entry], folders: [String: String]
  ) {
    for row in rows where folders[row.label] != nil {
      row.labelPending = false
      if let entry = entries[row.entryID] { applyAssignment(row.label, to: entry, folders: folders) }
    }
  }
}
