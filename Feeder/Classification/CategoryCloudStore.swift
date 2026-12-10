import CloudKit
import Foundation

/// The category of one article in iCloud (`STACK.md § 2 → Frameworks`).
nonisolated struct CategoryRecord: Sendable, Equatable {
  let entryID: Int
  let publishedAt: Date
  let label: String
}

/// The categories of iCloud behind a seam. Only
/// `ClassificationEngine.make(environment:)` creates the live store; a test, a
/// preview, and the headless host never use it.
nonisolated protocol CategoryCloudStore: Sendable {
  /// The label of each entry that has a record. An entry without a record is
  /// absent from the result. Throws when the fetch fails.
  func labels(for entryIDs: [Int]) async throws -> [Int: String]
  /// Saves a new record. Throws when the record is not saved, also when a
  /// record for the entry exists: a record never changes.
  func save(_ record: CategoryRecord) async throws
}

/// A failed fetch of the categories of iCloud. The drain stops before the
/// provider requests of the chunk, and the loop backoff starts the next run.
nonisolated struct CategoryCloudFetchFailure: ClassificationFailure {
  var batchAbort: ClassificationAbortReason? { .offline }
  var retryDisposition: ClassificationRetry { .transient(retryAfter: nil) }
}

/// The category records of `STACK.md § 2 → Frameworks`. On a device without an
/// iCloud account, the store has no records and saves nothing.
///
/// Create it only in a build that signs the CloudKit entitlement
/// (`TaxonomySyncGate`): CloudKit stops the app for a container that the
/// entitlements do not name.
nonisolated struct CloudKitCategoryStore: CategoryCloudStore {
  static let containerIdentifier = "iCloud.com.calmdonut.feeder"
  private static let recordType = "ArticleCategory"
  private static let labelKey = "label"
  private static let publishedAtKey = "publishedAt"
  /// The CloudKit guideline for the items of one request.
  private static let requestItemLimit = 400

  private let container = CKContainer(identifier: containerIdentifier)

  func labels(for entryIDs: [Int]) async throws -> [Int: String] {
    guard try await syncs() else { return [:] }
    var labels: [Int: String] = [:]
    for start in stride(from: 0, to: entryIDs.count, by: Self.requestItemLimit) {
      let recordIDs = entryIDs[start..<min(start + Self.requestItemLimit, entryIDs.count)].map {
        CKRecord.ID(recordName: String($0))
      }
      let results = try await withDatabase { try await $0.records(for: recordIDs, desiredKeys: [Self.labelKey]) }
      for (recordID, result) in results {
        switch result {
        case .success(let record):
          if let entryID = Int(recordID.recordName), let label = record[Self.labelKey] as? String {
            labels[entryID] = label
          }
        case .failure(let error as CKError) where error.code == .unknownItem:
          continue
        case .failure(let error):
          throw error
        }
      }
    }
    return labels
  }

  func save(_ record: CategoryRecord) async throws {
    guard try await syncs() else { return }
    let cloudRecord = CKRecord(recordType: Self.recordType, recordID: CKRecord.ID(recordName: String(record.entryID)))
    cloudRecord[Self.publishedAtKey] = record.publishedAt
    cloudRecord[Self.labelKey] = record.label
    let results = try await withDatabase {
      try await $0.modifyRecords(saving: [cloudRecord], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false)
    }
    for result in results.saveResults.values {
      if case .failure(let error) = result { throw error }
    }
  }

  private func syncs() async throws -> Bool {
    try Task.checkCancellation()
    return try Self.syncs(with: await container.accountStatus())
  }

  /// True for an available account, false for a device without an account.
  /// A status that does not decide throws: the fetch or the save fails.
  static func syncs(with status: CKAccountStatus) throws -> Bool {
    switch status {
    case .available: return true
    case .noAccount, .restricted: return false
    default: throw CKError(.accountTemporarilyUnavailable)
    }
  }

  /// CloudKit runs these calls at a low priority by default. Classification
  /// waits for each call, so it runs at the user-initiated priority. A
  /// cancelled task starts no request (`STACK.md § 9 → Stop rule`).
  private func withDatabase<Value>(_ body: @Sendable (CKDatabase) async throws -> Value) async throws -> Value {
    try Task.checkCancellation()
    let configuration = CKOperation.Configuration()
    configuration.qualityOfService = .userInitiated
    return try await container.privateCloudDatabase.configuredWith(configuration: configuration, group: nil, body: body)
  }
}
