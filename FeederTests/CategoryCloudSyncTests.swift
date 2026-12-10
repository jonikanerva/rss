import CloudKit
import Foundation
import Testing

@testable import Feeder

/// In-memory `CategoryCloudStore`: fixed records, an optional fetch or save
/// failure, and the saved records that the tests assert on.
actor FakeCategoryCloudStore {
  private let records: [Int: String]
  private let fetchError: (any Error)?
  private let saveError: (any Error)?
  private(set) var savedRecords: [CategoryRecord] = []

  init(records: [Int: String] = [:], fetchError: (any Error)? = nil, saveError: (any Error)? = nil) {
    self.records = records
    self.fetchError = fetchError
    self.saveError = saveError
  }

  func labels(for entryIDs: [Int]) throws -> [Int: String] {
    if let fetchError { throw fetchError }
    return records.filter { entryIDs.contains($0.key) }
  }

  func save(_ record: CategoryRecord) throws {
    if let saveError { throw saveError }
    savedRecords.append(record)
  }
}

/// On the primary declaration, the `nonisolated` of the protocol would be
/// inferred onto the actor, which the compiler rejects.
extension FakeCategoryCloudStore: CategoryCloudStore {}

private struct CloudTestError: Error {}

/// The category sync through iCloud (`STACK.md § 5 → Category sync`).
@Suite("Category sync through iCloud")
struct CategoryCloudSyncTests {
  private static let entryID = 1001
  private static let published = "2026-12-10T08:00:00.000000Z"
  /// The instant of `published`.
  private static let publishedAt = Date(timeIntervalSince1970: 1_796_889_600)

  /// A writer with the categories `tech` and `world`, the fallback, and one
  /// pending article.
  private func makeWriter() async throws -> DataWriter {
    let writer = try await DataWriterTestSupport.makeWriter()
    for (index, label) in ["tech", "world", uncategorizedLabel].enumerated() {
      try await writer.addCategory(label: label, displayName: label, description: label, sortOrder: index)
    }
    try await writer.syncFeeds([try FeedbinFixtures.subscription()])
    let entry = try FeedbinFixtures.entry(id: Self.entryID, title: "Article", published: Self.published)
    _ = try await writer.persistEntries([entry], unreadIDs: [Self.entryID])
    return writer
  }

  private func runBatch(
    _ writer: DataWriter, provider: FakeClassificationProvider, cloud: FakeCategoryCloudStore
  ) async -> ClassificationBatchOutcome {
    let runner = ClassificationRunner(
      writer: writer, providerFactory: { provider }, reportProgress: { _ in }, categoryCloud: cloud)
    return await runner.runOneBatch(cutoffDate: .distantPast)
  }

  @Test
  func fetchedRecordGivesItsCategoryWithoutProviderRequest() async throws {
    let writer = try await makeWriter()
    let provider = FakeClassificationProvider()
    let cloud = FakeCategoryCloudStore(records: [Self.entryID: "world"])

    _ = await runBatch(writer, provider: provider, cloud: cloud)

    #expect(await provider.callCount == 0)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: Self.entryID)?.primaryCategory == "world")
    #expect(await cloud.savedRecords.isEmpty)
  }

  @Test
  func missingRecordClassifiesAndSavesOneRecord() async throws {
    let writer = try await makeWriter()
    let provider = FakeClassificationProvider()
    let cloud = FakeCategoryCloudStore()

    _ = await runBatch(writer, provider: provider, cloud: cloud)

    #expect(await provider.callCount == 1)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: Self.entryID)?.primaryCategory == "tech")
    #expect(await cloud.savedRecords == [CategoryRecord(entryID: Self.entryID, publishedAt: Self.publishedAt, label: "tech")])
  }

  @Test
  func failedFetchSendsNoProviderRequest() async throws {
    let writer = try await makeWriter()
    let provider = FakeClassificationProvider()
    let cloud = FakeCategoryCloudStore(fetchError: CloudTestError())

    let outcome = await runBatch(writer, provider: provider, cloud: cloud)

    #expect(await provider.callCount == 0)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: Self.entryID)?.isClassified == false)
    guard case .aborted(.transient(retryAfter: nil), completed: 0) = outcome else {
      Issue.record("Expected a transient stop, got \(outcome)")
      return
    }
  }

  @Test
  func unknownRecordLabelLeadsToClassification() async throws {
    let writer = try await makeWriter()
    let provider = FakeClassificationProvider()
    let cloud = FakeCategoryCloudStore(records: [Self.entryID: "removed-category"])

    _ = await runBatch(writer, provider: provider, cloud: cloud)

    #expect(await provider.callCount == 1)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: Self.entryID)?.primaryCategory == "tech")
  }

  /// Only a device without an account classifies without the sync. A status
  /// that does not decide is a failed fetch.
  @Test
  func accountStatusDecidesTheSync() throws {
    #expect(try CloudKitCategoryStore.syncs(with: .available))
    #expect(try !CloudKitCategoryStore.syncs(with: .noAccount))
    #expect(try !CloudKitCategoryStore.syncs(with: .restricted))
    #expect(throws: CKError.self) { try CloudKitCategoryStore.syncs(with: .temporarilyUnavailable) }
    #expect(throws: CKError.self) { try CloudKitCategoryStore.syncs(with: .couldNotDetermine) }
  }

  @Test
  func failedSaveDoesNotFailTheRun() async throws {
    let writer = try await makeWriter()
    let provider = FakeClassificationProvider()
    let cloud = FakeCategoryCloudStore(saveError: CloudTestError())

    let outcome = await runBatch(writer, provider: provider, cloud: cloud)

    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: Self.entryID)?.primaryCategory == "tech")
    guard case .completed(1) = outcome else {
      Issue.record("Expected a completed run, got \(outcome)")
      return
    }
  }
}
