import Foundation
import SwiftData
import Testing
import os

@testable import Feeder

// MARK: - Fake cloud engine

/// A cloud engine in memory with the queue behaviour of `CKSyncEngine`: a send
/// asks `records(for:)` at send time and drops each sent change from the
/// queue, also a failed one. A fetch delivers the events of `nextFetch`.
@MainActor
final class FakeCategoryAssignmentCloudEngine: CategoryAssignmentCloudEngine {
  let initialState: Data?
  weak var handler: (any CategoryAssignmentCloudEventHandler)?
  var status = CategoryAssignmentAccountStatus.available
  /// While true, `accountStatus()` waits until the test clears it.
  var holdsStatus = false
  /// The events of the next fetch.
  var nextFetch: [CategoryAssignmentCloudEvent] = []
  /// While true, a fetch waits until the test clears it, a cancel of its
  /// task, or `cancelOperations()` unless `ignoresCancelOperations` is true.
  var holdsFetch = false
  var ignoresCancelOperations = false
  /// The next fetch throws after it delivers its events.
  var failsNextFetch = false
  /// The failure of the next send for a record save or delete, by entry ID.
  var saveFailures: [Int: CategoryAssignmentRecordSaveFailure] = [:]
  var deleteFailures: [Int: CategoryAssignmentDeleteFailure] = [:]

  private(set) var pendingChanges: [CategoryAssignmentPendingChange] = []
  private(set) var statusCount = 0
  private(set) var fetchCount = 0
  private(set) var fetchEndCount = 0
  private(set) var sendCount = 0
  private(set) var cancelCount = 0
  private(set) var zoneSaveCount = 0
  /// Fetches and sends that started while an event was delivered.
  private(set) var callsDuringEvent = 0
  private(set) var sentRecords: [CategoryAssignmentCloudRecord] = []
  private(set) var sentDeletes: [Int] = []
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

  func accountStatus() async -> CategoryAssignmentAccountStatus {
    statusCount += 1
    while holdsStatus { try? await Task.sleep(for: .milliseconds(5)) }
    return status
  }

  func fetchChanges() async throws {
    if isDelivering { callsDuringEvent += 1 }
    fetchCount += 1
    defer { fetchEndCount += 1 }
    let cancelsAtStart = cancelCount
    while holdsFetch, ignoresCancelOperations || cancelCount == cancelsAtStart {
      try await Task.sleep(for: .milliseconds(5))
    }
    guard ignoresCancelOperations || cancelCount == cancelsAtStart else { throw CancellationError() }
    let events = nextFetch
    nextFetch = []
    for event in events { await deliver(event) }
    if failsNextFetch {
      failsNextFetch = false
      throw URLError(.notConnectedToInternet)
    }
  }

  func sendChanges() async throws {
    if isDelivering { callsDuringEvent += 1 }
    sendCount += 1
    var saves: [Int] = []
    var deletes: [Int] = []
    for change in pendingChanges {
      switch change {
      case .saveZone: zoneSaveCount += 1
      case .saveRecord(let id): saves.append(id)
      case .deleteRecord(let id): deletes.append(id)
      }
    }
    remove([.saveZone])
    guard !saves.isEmpty || !deletes.isEmpty else { return }
    let records = await handler?.records(for: saves) ?? []
    remove(saves.map { .saveRecord($0) } + deletes.map { .deleteRecord($0) })
    sentRecords += records
    sentDeletes += deletes
    var saved: [CategoryAssignmentCloudRecordName] = []
    var failedSaves: [CategoryAssignmentFailedRecordSave] = []
    for record in records {
      let entryID = CategoryAssignmentCloudMapping.entryID(record.name) ?? 0
      if let failure = saveFailures.removeValue(forKey: entryID) {
        failedSaves.append(CategoryAssignmentFailedRecordSave(name: record.name, failure: failure))
      } else {
        saved.append(record.name)
      }
    }
    var deleted: [CategoryAssignmentCloudRecordName] = []
    var failedDeletes: [CategoryAssignmentFailedRecordDelete] = []
    for id in deletes {
      let name = CategoryAssignmentCloudMapping.cloudName(entryID: id)
      if let failure = deleteFailures.removeValue(forKey: id) {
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
  var holdsStatus = false
  /// Runs on each new engine before the sync uses it.
  var configure: (@MainActor (FakeCategoryAssignmentCloudEngine) -> Void)?

  var latest: FakeCategoryAssignmentCloudEngine? { engines.last }

  /// The default sleep never ends before a cancel, so every operation stays
  /// inside its limit.
  func makeSync(
    sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in try await Task.sleep(for: .seconds(3_600)) }
  ) -> CategoryAssignmentSync {
    CategoryAssignmentSync(
      makeEngine: { state, handler in
        let engine = FakeCategoryAssignmentCloudEngine(initialState: state)
        engine.handler = handler
        engine.status = self.status
        engine.holdsStatus = self.holdsStatus
        self.configure?(engine)
        self.engines.append(engine)
        return engine
      }, sleep: sleep)
  }
}

/// A sleep that ends only when the test fires it, or at a cancel.
final class CancellableManualSleep: Sendable {
  private let waiters = OSAllocatedUnfairLock(initialState: [UUID: CheckedContinuation<Void, any Error>]())

  var waitingCount: Int { waiters.withLock { $0.count } }

  func sleep(_: Duration) async throws {
    let id = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        waiters.withLock { $0[id] = continuation }
        if Task.isCancelled { waiters.withLock { $0.removeValue(forKey: id) }?.resume(throwing: CancellationError()) }
      }
    } onCancel: {
      waiters.withLock { $0.removeValue(forKey: id) }?.resume(throwing: CancellationError())
    }
  }

  /// Ends every sleep that waits now.
  func fireAll() {
    let continuations = waiters.withLock { waiters in
      defer { waiters.removeAll() }
      return Array(waiters.values)
    }
    for continuation in continuations { continuation.resume() }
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
    needsUpload: Bool = false, labelPending: Bool = false, needsDelete: Bool = false
  ) throws {
    modelContext.insert(
      CategoryAssignmentRecord(
        entryID: entryID, publishedAt: publishedAt, label: label, needsUpload: needsUpload,
        labelPending: labelPending, needsDelete: needsDelete))
    try modelContext.save()
  }

  func testEntryPublishedAt(_ id: Int) throws -> Date? {
    try modelContext.fetch(FetchDescriptor<Entry>(predicate: #Predicate<Entry> { $0.feedbinEntryID == id })).first?
      .publishedAt
  }

  func testCloudSyncStateCount() throws -> Int {
    try modelContext.fetchCount(FetchDescriptor<CloudSyncState>())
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

  static func record(_ entryID: Int, _ label: String?, publishedAt: Date? = recordDate) -> CategoryAssignmentCloudRecord {
    CategoryAssignmentCloudRecord(
      name: CategoryAssignmentCloudMapping.cloudName(entryID: entryID), publishedAt: publishedAt, label: label)
  }

  static func value(_ entryID: Int, _ label: String) -> CategoryAssignmentValue {
    CategoryAssignmentValue(entryID: entryID, publishedAt: recordDate, label: label)
  }

  static func shareable(_ id: Int, _ label: String) -> ClassificationResult {
    ClassificationResult(entryID: id, categoryLabel: label, isShareable: true)
  }

  /// A link that records results and drops each queue change.
  static let recordingLink = CategoryAssignmentLink(recordsResults: true) { _ in }
  /// A link that records no result: the sync is attached without an account.
  static let readingLink = CategoryAssignmentLink(recordsResults: false) { _ in }
}

/// A test copy of the category of one entry, or nil for a pending entry.
func assignedCategory(_ id: Int, in writer: DataWriter) async throws -> String? {
  guard let entry = try await writer.fetchEntrySnapshot(feedbinEntryID: id), entry.isClassified else { return nil }
  return entry.primaryCategory
}
