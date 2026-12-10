import Foundation

// MARK: - Values

/// One valid category assignment.
nonisolated struct CategoryAssignmentValue: Sendable, Equatable {
  let entryID: Int
  let publishedAt: Date
  let label: String
}

/// The name of a record as the cloud engine reports it, before validation.
nonisolated struct CategoryAssignmentCloudRecordName: Sendable, Hashable {
  let zoneName: String
  let recordName: String
}

/// A record as the cloud engine reports it, before validation. A field is
/// nil when the record lacks it or holds another type.
nonisolated struct CategoryAssignmentCloudRecord: Sendable, Equatable {
  let name: CategoryAssignmentCloudRecordName
  let publishedAt: Date?
  let label: String?
}

/// One change in the queue of the cloud engine. A record change names the
/// Feedbin entry ID of its record.
nonisolated enum CategoryAssignmentPendingChange: Sendable, Hashable {
  case saveZone
  case saveRecord(Int)
  case deleteRecord(Int)
}

// MARK: - Events

nonisolated enum CategoryAssignmentAccountStatus: Sendable, Equatable {
  case available
  case unavailable
}

nonisolated enum CategoryAssignmentAccountChange: Sendable, Equatable {
  case signIn
  case signOut
  case switchAccounts
}

nonisolated enum CategoryAssignmentZoneDeletionReason: Sendable, Equatable {
  case deleted
  case purged
  case encryptedDataReset
}

nonisolated struct CategoryAssignmentZoneDeletion: Sendable, Equatable {
  let zoneName: String
  let reason: CategoryAssignmentZoneDeletionReason
}

nonisolated enum CategoryAssignmentRecordSaveFailure: Sendable, Equatable {
  /// Another device saved the record first. `server` is its value in iCloud.
  case serverRecordChanged(server: CategoryAssignmentCloudRecord?)
  case zoneNotFound
  case other
}

nonisolated struct CategoryAssignmentFailedRecordSave: Sendable, Equatable {
  let name: CategoryAssignmentCloudRecordName
  let failure: CategoryAssignmentRecordSaveFailure
}

nonisolated enum CategoryAssignmentDeleteFailure: Sendable, Equatable {
  /// The record no longer exists. A delete counts it as a success.
  case notFound
  case other
}

nonisolated struct CategoryAssignmentFailedRecordDelete: Sendable, Equatable {
  let name: CategoryAssignmentCloudRecordName
  let failure: CategoryAssignmentDeleteFailure
}

/// One event that the cloud engine delivers.
nonisolated enum CategoryAssignmentCloudEvent: Sendable, Equatable {
  case stateUpdate(Data)
  case accountChange(CategoryAssignmentAccountChange)
  case fetchedZoneDeletions([CategoryAssignmentZoneDeletion])
  /// The engine may name one record in both lists. The sync then deletes it.
  case fetchedRecords(modified: [CategoryAssignmentCloudRecord], deleted: [CategoryAssignmentCloudRecordName])
  case sentRecords(
    saved: [CategoryAssignmentCloudRecordName], failedSaves: [CategoryAssignmentFailedRecordSave],
    deleted: [CategoryAssignmentCloudRecordName], failedDeletes: [CategoryAssignmentFailedRecordDelete])
}

// MARK: - Seam

/// The cloud engine of the category assignment sync (`STACK.md § 5 →
/// Category assignment sync`).
@MainActor
protocol CategoryAssignmentCloudEngine: AnyObject, Sendable {
  var pendingChanges: [CategoryAssignmentPendingChange] { get }
  /// Adding a change that the queue holds changes nothing.
  func add(_ changes: [CategoryAssignmentPendingChange])
  func remove(_ changes: [CategoryAssignmentPendingChange])
  func accountStatus() async -> CategoryAssignmentAccountStatus
  func fetchChanges() async throws
  func sendChanges() async throws
  func cancelOperations() async
}

/// What the cloud engine calls. The engine holds it weakly and waits for each
/// call to end before it delivers the next event. A call never fetches or
/// sends.
@MainActor
protocol CategoryAssignmentCloudEventHandler: AnyObject {
  func handle(_ event: CategoryAssignmentCloudEvent) async
  /// The records of the pending saves of the entry IDs `saves`. A save with
  /// no record leaves the queue.
  func records(for saves: [Int]) async -> [CategoryAssignmentCloudRecord]
}

// MARK: - Mapping

/// The pure map between a record in iCloud and its local values. Every record
/// is in the zone `zoneName`, a record name is the decimal Feedbin entry ID,
/// and a record holds `publishedAt` and `label`.
nonisolated enum CategoryAssignmentCloudMapping {
  static let zoneName = "category-assignments"

  static func recordName(entryID: Int) -> String { String(entryID) }

  static func cloudName(entryID: Int) -> CategoryAssignmentCloudRecordName {
    CategoryAssignmentCloudRecordName(zoneName: zoneName, recordName: recordName(entryID: entryID))
  }

  /// Nil for another zone, or a record name that is not a positive decimal
  /// with ASCII digits only and no leading zero.
  static func entryID(_ name: CategoryAssignmentCloudRecordName) -> Int? {
    guard name.zoneName == zoneName, let value = decimal(name.recordName), value > 0 else { return nil }
    return value
  }

  /// Nil for an invalid name, a missing `publishedAt`, or a blank label.
  static func assignment(_ record: CategoryAssignmentCloudRecord) -> CategoryAssignmentValue? {
    guard let entryID = entryID(record.name), let publishedAt = record.publishedAt, let label = record.label,
      !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return nil }
    return CategoryAssignmentValue(entryID: entryID, publishedAt: publishedAt, label: label)
  }

  static func cloudRecord(_ value: CategoryAssignmentValue) -> CategoryAssignmentCloudRecord {
    CategoryAssignmentCloudRecord(
      name: cloudName(entryID: value.entryID), publishedAt: value.publishedAt, label: value.label)
  }

  private static func decimal(_ text: String) -> Int? {
    guard !text.isEmpty, text.utf8.allSatisfy({ (0x30...0x39).contains($0) }), !text.hasPrefix("0") else {
      return nil
    }
    return Int(text)
  }
}
