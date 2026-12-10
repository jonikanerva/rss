import Foundation

// MARK: - Values

/// The identity of one category assignment record in iCloud: the generation
/// of its zone and the Feedbin entry ID, which is the record name.
nonisolated struct CategoryAssignmentRecordID: Sendable, Hashable {
  let generation: Int
  let entryID: Int
}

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

/// One change in the queue of the cloud engine.
nonisolated enum CategoryAssignmentPendingChange: Sendable, Hashable {
  case saveRecord(CategoryAssignmentRecordID)
  case deleteRecord(CategoryAssignmentRecordID)
  case saveZone(generation: Int)
  case deleteZone(generation: Int)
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
  /// The record or the zone no longer exists. A delete counts it as a success.
  case notFound
  case other
}

nonisolated struct CategoryAssignmentFailedRecordDelete: Sendable, Equatable {
  let name: CategoryAssignmentCloudRecordName
  let failure: CategoryAssignmentDeleteFailure
}

nonisolated struct CategoryAssignmentFailedZoneDelete: Sendable, Equatable {
  let zoneName: String
  let failure: CategoryAssignmentDeleteFailure
}

/// One event that the cloud engine delivers.
nonisolated enum CategoryAssignmentCloudEvent: Sendable, Equatable {
  case stateUpdate(Data)
  case accountChange(CategoryAssignmentAccountChange)
  case fetchedZones(modified: [String], deleted: [CategoryAssignmentZoneDeletion])
  case fetchedRecords(modified: [CategoryAssignmentCloudRecord], deleted: [CategoryAssignmentCloudRecordName])
  case sentZones(saved: [String], deleted: [String], failedDeletes: [CategoryAssignmentFailedZoneDelete])
  case sentRecords(
    saved: [CategoryAssignmentCloudRecordName], failedSaves: [CategoryAssignmentFailedRecordSave],
    deleted: [CategoryAssignmentCloudRecordName], failedDeletes: [CategoryAssignmentFailedRecordDelete])
}

// MARK: - Seam

/// The cloud engine of the category assignment sync behind a seam
/// (`STACK.md § 5 → Category assignment sync`). A test uses a fake. A unit-test
/// host, the headless host, a preview, and a build without
/// `FEEDER_ICLOUD_SYNC` never construct a live engine.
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

/// What the cloud engine calls. The engine waits for each call to end
/// before it delivers the next event. A call never fetches or sends.
@MainActor
protocol CategoryAssignmentCloudEventHandler: AnyObject {
  func handle(_ event: CategoryAssignmentCloudEvent) async
  /// The records of the pending saves in `saves`. A save with no record
  /// leaves the queue.
  func records(for saves: [CategoryAssignmentRecordID]) async -> [CategoryAssignmentCloudRecord]
}

// MARK: - Mapping

/// The pure map between a record in iCloud and its local values. A zone is
/// `assignments-<generation>`, a record name is the decimal Feedbin entry
/// ID, and a record holds `publishedAt` and `label`.
nonisolated enum CategoryAssignmentCloudMapping {
  static let zonePrefix = "assignments-"

  static func zoneName(generation: Int) -> String { "\(zonePrefix)\(generation)" }

  /// Nil for a name of another form, a leading zero, or a value that does not
  /// fit. The largest `Int` is refused, so `generation + 1` cannot overflow.
  static func generation(zoneName: String) -> Int? {
    guard zoneName.hasPrefix(zonePrefix) else { return nil }
    guard let value = decimal(String(zoneName.dropFirst(zonePrefix.count))), value < Int.max else { return nil }
    return value
  }

  static func recordName(entryID: Int) -> String { String(entryID) }

  static func entryID(recordName: String) -> Int? {
    guard let value = decimal(recordName), value > 0 else { return nil }
    return value
  }

  static func recordID(_ name: CategoryAssignmentCloudRecordName) -> CategoryAssignmentRecordID? {
    guard let generation = generation(zoneName: name.zoneName), let entryID = entryID(recordName: name.recordName)
    else { return nil }
    return CategoryAssignmentRecordID(generation: generation, entryID: entryID)
  }

  static func cloudName(_ id: CategoryAssignmentRecordID) -> CategoryAssignmentCloudRecordName {
    CategoryAssignmentCloudRecordName(
      zoneName: zoneName(generation: id.generation), recordName: recordName(entryID: id.entryID))
  }

  /// Nil for an invalid name, a missing `publishedAt`, or a blank label.
  static func assignment(_ record: CategoryAssignmentCloudRecord) -> (CategoryAssignmentRecordID, CategoryAssignmentValue)? {
    guard let id = recordID(record.name), let publishedAt = record.publishedAt, let label = record.label,
      !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return nil }
    return (id, CategoryAssignmentValue(entryID: id.entryID, publishedAt: publishedAt, label: label))
  }

  static func cloudRecord(_ id: CategoryAssignmentRecordID, _ value: CategoryAssignmentValue) -> CategoryAssignmentCloudRecord {
    CategoryAssignmentCloudRecord(name: cloudName(id), publishedAt: value.publishedAt, label: value.label)
  }

  /// ASCII digits only, with no sign and no leading zero.
  private static func decimal(_ text: String) -> Int? {
    guard !text.isEmpty, text.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
      text == "0" || !text.hasPrefix("0")
    else { return nil }
    return Int(text)
  }

  /// The generation that a device moves to after it sees the zones
  /// `existing` and the deleted zones `deleted`. It is never lower than a
  /// seen generation, and never the generation of a deleted zone at or above
  /// `current`.
  static func targetGeneration(current: Int, existing: [Int], deleted: [Int]) -> Int {
    var target = current
    for generation in existing where generation > target { target = generation }
    for generation in deleted where generation >= current { target = max(target, generation + 1) }
    return target
  }
}
