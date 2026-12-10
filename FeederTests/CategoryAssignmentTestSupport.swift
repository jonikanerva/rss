import Foundation
import SwiftData
import Testing

@testable import Feeder

// MARK: - Fake cloud engine

/// A cloud engine in memory with the queue behaviour of `CKSyncEngine`: a send
/// asks `records(for:)` at send time and drops each sent change from the
/// queue, also a failed save. A fetch delivers the events of `nextFetch`.
@MainActor
final class FakeCategoryAssignmentCloudEngine: CategoryAssignmentCloudEngine {
  let initialState: Data?
  weak var handler: (any CategoryAssignmentCloudEventHandler)?
  var status = CategoryAssignmentAccountStatus.available
  /// The events of the next fetch.
  var nextFetch: [CategoryAssignmentCloudEvent] = []
  /// While true, a fetch waits until `cancelOperations()` or the test clears it.
  var holdsFetch = false
  /// The failure of the next send for a record save, by entry ID.
  var saveFailures: [Int: CategoryAssignmentRecordSaveFailure] = [:]
  var deleteFailures: [Int: CategoryAssignmentDeleteFailure] = [:]

  private(set) var pendingChanges: [CategoryAssignmentPendingChange] = []
  private(set) var fetchCount = 0
  private(set) var sendCount = 0
  private(set) var cancelCount = 0
  /// Fetches and sends that started while an event was delivered.
  private(set) var callsDuringEvent = 0
  private(set) var sentRecords: [CategoryAssignmentCloudRecord] = []
  private var isDelivering = false

  init(initialState: Data?) {
    self.initialState = initialState
  }

  func add(_ changes: [CategoryAssignmentPendingChange]) {
    for change in changes where !pendingChanges.contains(change) { pendingChanges.append(change) }
  }

  func remove(_ changes: [CategoryAssignmentPendingChange]) {
    pendingChanges.removeAll { changes.contains($0) }
  }

  func accountStatus() async -> CategoryAssignmentAccountStatus { status }

  func fetchChanges() async throws {
    if isDelivering { callsDuringEvent += 1 }
    fetchCount += 1
    let cancelsAtStart = cancelCount
    while holdsFetch, cancelCount == cancelsAtStart { try await Task.sleep(for: .milliseconds(5)) }
    guard cancelCount == cancelsAtStart else { throw CancellationError() }
    let events = nextFetch
    nextFetch = []
    for event in events { await deliver(event) }
  }

  func sendChanges() async throws {
    if isDelivering { callsDuringEvent += 1 }
    sendCount += 1
    var savedZones: [String] = []
    var deletedZones: [String] = []
    var saves: [CategoryAssignmentRecordID] = []
    var deletes: [CategoryAssignmentRecordID] = []
    for change in pendingChanges {
      switch change {
      case .saveZone(let generation): savedZones.append(CategoryAssignmentCloudMapping.zoneName(generation: generation))
      case .deleteZone(let generation): deletedZones.append(CategoryAssignmentCloudMapping.zoneName(generation: generation))
      case .saveRecord(let id): saves.append(id)
      case .deleteRecord(let id): deletes.append(id)
      }
    }
    pendingChanges.removeAll {
      if case .saveZone = $0 { return true }
      if case .deleteZone = $0 { return true }
      return false
    }
    if !savedZones.isEmpty || !deletedZones.isEmpty {
      await deliver(.sentZones(saved: savedZones, deleted: deletedZones, failedDeletes: []))
    }
    guard !saves.isEmpty || !deletes.isEmpty else { return }
    let records = await handler?.records(for: saves) ?? []
    remove(saves.map { .saveRecord($0) } + deletes.map { .deleteRecord($0) })
    sentRecords += records
    var saved: [CategoryAssignmentCloudRecordName] = []
    var failedSaves: [CategoryAssignmentFailedRecordSave] = []
    for record in records {
      let entryID = CategoryAssignmentCloudMapping.entryID(recordName: record.name.recordName) ?? 0
      if let failure = saveFailures.removeValue(forKey: entryID) {
        failedSaves.append(CategoryAssignmentFailedRecordSave(name: record.name, failure: failure))
      } else {
        saved.append(record.name)
      }
    }
    var deleted: [CategoryAssignmentCloudRecordName] = []
    var failedDeletes: [CategoryAssignmentFailedRecordDelete] = []
    for id in deletes {
      let name = CategoryAssignmentCloudMapping.cloudName(id)
      if let failure = deleteFailures.removeValue(forKey: id.entryID) {
        failedDeletes.append(CategoryAssignmentFailedRecordDelete(name: name, failure: failure))
      } else {
        deleted.append(name)
      }
    }
    await deliver(.sentRecords(saved: saved, failedSaves: failedSaves, deleted: deleted, failedDeletes: failedDeletes))
  }

  func cancelOperations() async {
    cancelCount += 1
  }

  /// Delivers `event` as the engine does: the next event waits for its end.
  func deliver(_ event: CategoryAssignmentCloudEvent) async {
    isDelivering = true
    await handler?.handle(event)
    isDelivering = false
  }
}

/// Builds the sync with fake engines and keeps each engine that it built.
@MainActor
final class FakeCloudEngineFactory {
  private(set) var engines: [FakeCategoryAssignmentCloudEngine] = []
  var status = CategoryAssignmentAccountStatus.available

  var latest: FakeCategoryAssignmentCloudEngine? { engines.last }

  /// A sleep that never ends before a cancel keeps every operation inside
  /// its limit.
  func makeSync(
    sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in try await Task.sleep(for: .seconds(3_600)) }
  ) -> CategoryAssignmentSync {
    CategoryAssignmentSync(
      makeEngine: { state, handler in
        let engine = FakeCategoryAssignmentCloudEngine(initialState: state)
        engine.handler = handler
        engine.status = self.status
        self.engines.append(engine)
        return engine
      }, sleep: sleep)
  }
}

// MARK: - Store fixtures

/// A test copy of one `CategoryAssignmentRecord` row.
struct AssignmentRowSnapshot: Sendable, Equatable {
  let entryID: Int
  let publishedAt: Date
  let label: String
  let needsUpload: Bool
  let labelPending: Bool
  let needsDelete: Bool
}

extension DataWriter {
  func testAssignmentRows() throws -> [AssignmentRowSnapshot] {
    try modelContext.fetch(FetchDescriptor<CategoryAssignmentRecord>(sortBy: [SortDescriptor(\.entryID)])).map {
      AssignmentRowSnapshot(
        entryID: $0.entryID, publishedAt: $0.publishedAt, label: $0.label, needsUpload: $0.needsUpload,
        labelPending: $0.labelPending, needsDelete: $0.needsDelete)
    }
  }

  func testInsertAssignment(
    entryID: Int, publishedAt: Date = CategoryAssignmentFixtures.recordDate, label: String,
    needsUpload: Bool = false, needsDelete: Bool = false
  ) throws {
    modelContext.insert(
      CategoryAssignmentRecord(
        entryID: entryID, publishedAt: publishedAt, label: label, needsUpload: needsUpload, labelPending: false,
        needsDelete: needsDelete))
    try modelContext.save()
  }

  func testEntryPublishedAt(_ id: Int) throws -> Date? {
    try modelContext.fetch(FetchDescriptor<Entry>(predicate: #Predicate<Entry> { $0.feedbinEntryID == id })).first?
      .publishedAt
  }
}

enum CategoryAssignmentFixtures {
  /// A `publishedAt` of a record that differs from the date of every entry.
  static let recordDate = Date(timeIntervalSince1970: 1_000_000_000)

  /// Pending entries `ids`, newest first, published within the last hour. An
  /// entry in `untitled` has no title and no content.
  static func entries(_ ids: [Int], untitled: Set<Int> = []) throws -> [FeedbinEntry] {
    let formatter = ISO8601DateFormatter()
    let now = Date()
    return try ids.enumerated().map { index, id in
      try FeedbinFixtures.entry(
        id: id, feedId: 100, title: untitled.contains(id) ? nil : "Article \(id)",
        content: untitled.contains(id) ? nil : "<p>Some article text</p>",
        published: formatter.string(from: now.addingTimeInterval(-60 * Double(index + 1))))
    }
  }

  /// A writer with the categories `tech` at the root, `world` in the folder
  /// `news`, the fallback, one feed, and the pending entries `ids`.
  static func makeWriter(entries ids: [Int] = []) async throws -> DataWriter {
    try await seed(try await DataWriterTestSupport.makeWriter(), entries: ids)
  }

  @discardableResult
  static func seed(_ writer: DataWriter, entries ids: [Int]) async throws -> DataWriter {
    try await writer.addFolder(label: "news", displayName: "News", sortOrder: 0)
    try await writer.addCategory(label: "tech", displayName: "Tech", description: "Technology", sortOrder: 0)
    try await writer.addCategory(
      label: "world", displayName: "World", description: "World news", sortOrder: 1, folderLabel: "news")
    try await writer.addCategory(
      label: uncategorizedLabel, displayName: "Uncategorized", description: "Fallback", sortOrder: 2)
    try await writer.syncFeeds([try FeedbinFixtures.subscription(id: 1, feedId: 100)])
    if !ids.isEmpty { _ = try await writer.persistEntries(try entries(ids), unreadIDs: Set(ids)) }
    return writer
  }

  static func record(
    _ entryID: Int, _ label: String?, generation: Int = 0, publishedAt: Date? = recordDate
  ) -> CategoryAssignmentCloudRecord {
    CategoryAssignmentCloudRecord(
      name: CategoryAssignmentCloudMapping.cloudName(CategoryAssignmentRecordID(generation: generation, entryID: entryID)),
      publishedAt: publishedAt, label: label)
  }

  static func value(_ entryID: Int, _ label: String, generation: Int = 0) -> (
    CategoryAssignmentRecordID, CategoryAssignmentValue
  ) {
    (
      CategoryAssignmentRecordID(generation: generation, entryID: entryID),
      CategoryAssignmentValue(entryID: entryID, publishedAt: recordDate, label: label)
    )
  }

  static func id(_ entryID: Int, generation: Int = 0) -> CategoryAssignmentRecordID {
    CategoryAssignmentRecordID(generation: generation, entryID: entryID)
  }

  /// A link that records results and drops each queue change.
  static let recordingLink = CategoryAssignmentLink(recordsResults: true) { _ in }
}

/// A test copy of the category of one entry, or nil for a pending entry.
func assignedCategory(_ id: Int, in writer: DataWriter) async throws -> String? {
  guard let entry = try await writer.fetchEntrySnapshot(feedbinEntryID: id), entry.isClassified else { return nil }
  return entry.primaryCategory
}
