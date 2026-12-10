import Foundation
import SwiftData
import Testing

@testable import Feeder

/// Pins the phases, the queue, the events, and the units of work of the
/// category assignment sync with a fake engine (`STACK.md § 5 → Category
/// assignment sync`, § 9 → Category assignment sync).
@MainActor
@Suite("Category assignment sync", .serialized, .timeLimit(.minutes(1)))
struct CategoryAssignmentSyncTests {
  private typealias Fixtures = CategoryAssignmentFixtures

  private func readySync(
    entries ids: [Int] = [1, 2], factory: FakeCloudEngineFactory = FakeCloudEngineFactory()
  ) async throws -> (CategoryAssignmentSync, FakeCategoryAssignmentCloudEngine, DataWriter) {
    let writer = try await Fixtures.makeWriter(entries: ids)
    let sync = factory.makeSync()
    await sync.attach(writer: writer)
    await sync.waitForOwnedFetches()
    return (sync, try #require(factory.latest), writer)
  }

  private func isReady(_ sync: CategoryAssignmentSync) -> Bool {
    if case .ready = sync.phase { return true }
    return false
  }

  private func isAccountUnavailable(_ sync: CategoryAssignmentSync) -> Bool {
    if case .accountUnavailable = sync.phase { return true }
    return false
  }

  private func shareable(_ id: Int, _ label: String) -> ClassificationResult {
    ClassificationResult(entryID: id, categoryLabel: label, isShareable: true)
  }

  // MARK: - Phases

  @Test("Without an engine factory the sync stays off and the writer records no result")
  func offWithoutFactory() async throws {
    let writer = try await Fixtures.makeWriter(entries: [1])
    let sync = CategoryAssignmentSync(makeEngine: nil)

    await sync.attach(writer: writer)
    sync.applicationDidBecomeActive()
    await sync.fetchBeforeDrain()
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))

    guard case .off = sync.phase else {
      Issue.record("The sync left the off phase")
      return
    }
    #expect(await writer.categoryAssignmentLink == nil)
    #expect(try await writer.testAssignmentRows().isEmpty)
  }

  @Test("Without an iCloud account the sync fetches nothing and records no result, and Reclassify All still wipes")
  func noAccount() async throws {
    let factory = FakeCloudEngineFactory()
    factory.status = .unavailable
    let writer = try await Fixtures.makeWriter(entries: [1])
    let sync = factory.makeSync()

    await sync.attach(writer: writer)
    sync.applicationDidBecomeActive()
    await sync.fetchBeforeDrain()
    await sync.sendForBackgroundRun()
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    try await writer.resetClassification()

    let engine = try #require(factory.latest)
    #expect(isAccountUnavailable(sync))
    #expect(engine.fetchCount == 0)
    #expect(engine.sendCount == 0)
    #expect(engine.pendingChanges.isEmpty)
    #expect(try await writer.testAssignmentRows().isEmpty)
    #expect(try await writer.categoryAssignmentQueueState().changes == [.deleteZone(generation: 0), .saveZone(generation: 1)])
  }

  @Test("A ready sync builds the engine from the stored state, rebuilds the queue from the store, and fetches once")
  func readyRebuildsQueueAndFetches() async throws {
    let writer = try await Fixtures.makeWriter(entries: [1])
    try await writer.saveCategoryAssignmentEngineState(Data([9]))
    try await writer.testInsertAssignment(entryID: 1, label: "tech", needsUpload: true)
    try await writer.testInsertAssignment(entryID: 2, label: "tech", needsDelete: true)
    let factory = FakeCloudEngineFactory()
    let sync = factory.makeSync()

    await sync.attach(writer: writer)
    await sync.waitForOwnedFetches()

    let engine = try #require(factory.latest)
    #expect(isReady(sync))
    #expect(engine.initialState == Data([9]))
    #expect(engine.fetchCount == 1)
    #expect(
      Set(engine.pendingChanges) == [.saveZone(generation: 0), .saveRecord(Fixtures.id(1)), .deleteRecord(Fixtures.id(2))])
    #expect(await writer.categoryAssignmentLink?.recordsResults == true)
  }

  @Test("A reopened store after a crash during Reclassify All queues the old zone delete and the new zone")
  func wipeContinuesAfterReopen() async throws {
    let store = try FailingWriteStore()
    defer { store.removeFolder() }
    let (writer, _) = try await store.makeWriterAndReader()
    try await Fixtures.seed(writer, entries: [1])
    try await writer.testInsertAssignment(entryID: 1, label: "tech", needsUpload: true)
    try await writer.resetClassification()
    let (reopened, _) = try await store.makeWriterAndReader()
    let factory = FakeCloudEngineFactory()
    let sync = factory.makeSync()

    await sync.attach(writer: reopened)
    await sync.waitForOwnedFetches()

    let engine = try #require(factory.latest)
    #expect(Set(engine.pendingChanges) == [.deleteZone(generation: 0), .saveZone(generation: 1)])
    await sync.stop()
  }

  // MARK: - Uploads and conflicts

  @Test("A recorded result is queued and sent, and a saved record waits for no upload")
  func recordedResultIsSent() async throws {
    let (sync, engine, writer) = try await readySync()

    try await writer.applyClassification(entryID: 1, result: shareable(1, "world"))
    #expect(engine.pendingChanges.contains(.saveRecord(Fixtures.id(1))))
    await sync.sendForBackgroundRun()

    #expect(engine.sentRecords == [Fixtures.record(1, "world", publishedAt: try await writer.testEntryPublishedAt(1))])
    #expect(engine.pendingChanges.isEmpty)
    #expect(try await writer.testAssignmentRows().map(\.needsUpload) == [false])
    #expect(engine.callsDuringEvent == 0)
  }

  @Test("A save that another device made first applies the value of iCloud and is not sent again")
  func conflictAppliesServerValue() async throws {
    let (sync, engine, writer) = try await readySync()
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    engine.saveFailures[1] = .serverRecordChanged(server: Fixtures.record(1, "world"))

    await sync.sendForBackgroundRun()

    #expect(try await assignedCategory(1, in: writer) == "world")
    #expect(try await writer.testAssignmentRows().first?.needsUpload == false)
    #expect(engine.pendingChanges.isEmpty)
    #expect(sync.appliedVersion == 1)
    await sync.sendForBackgroundRun()
    #expect(engine.sentRecords.count == 1)
  }

  @Test("A save to a missing zone fetches after the event and saves the current zone again")
  func zoneNotFoundFetchesAfterTheEvent() async throws {
    let (sync, engine, writer) = try await readySync()
    try await writer.applySentCategoryAssignmentZones(saved: [0], deleted: [])
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    engine.remove(engine.pendingChanges.filter { $0 == .saveZone(generation: 0) })
    engine.saveFailures[1] = .zoneNotFound

    await sync.sendForBackgroundRun()
    await sync.waitForOwnedFetches()

    #expect(engine.fetchCount == 2)
    #expect(engine.callsDuringEvent == 0)
    #expect(Set(engine.pendingChanges) == [.saveZone(generation: 0), .saveRecord(Fixtures.id(1))])
  }

  // MARK: - Fetched changes

  @Test("A fetch applies each valid record with no classification, and one invalid record changes nothing else")
  func fetchAppliesValidRecords() async throws {
    let (sync, engine, writer) = try await readySync(entries: [1, 2, 3])
    engine.nextFetch = [
      .fetchedRecords(
        modified: [Fixtures.record(1, "world"), Fixtures.record(2, " "), Fixtures.record(3, "tech")], deleted: [])
    ]

    await sync.fetchBeforeDrain()

    #expect(try await assignedCategory(1, in: writer) == "world")
    #expect(try await assignedCategory(2, in: writer) == nil)
    #expect(try await assignedCategory(3, in: writer) == "tech")
    #expect(sync.appliedVersion == 1)
    #expect(try await writer.testAssignmentRows().map(\.entryID) == [1, 3])
  }

  @Test("A fetched record replaces a pending upload and removes its queued save")
  func fetchedRecordSupersedesUpload() async throws {
    let (sync, engine, writer) = try await readySync()
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    engine.nextFetch = [.fetchedRecords(modified: [Fixtures.record(1, "world")], deleted: [])]

    await sync.fetchBeforeDrain()

    #expect(try await assignedCategory(1, in: writer) == "world")
    #expect(!engine.pendingChanges.contains(.saveRecord(Fixtures.id(1))))
  }

  @Test("A purged current zone moves to the next generation and drops every queued save of the old zone")
  func purgedZoneMoves() async throws {
    let (sync, engine, writer) = try await readySync()
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    engine.nextFetch = [
      .fetchedZones(modified: [], deleted: [CategoryAssignmentZoneDeletion(zoneName: "assignments-0", reason: .purged)])
    ]

    await sync.fetchBeforeDrain()

    #expect(engine.pendingChanges == [.saveZone(generation: 1)])
    #expect(try await assignedCategory(1, in: writer) == "tech")
    try await writer.applyClassification(entryID: 2, result: shareable(2, "world"))
    #expect(Set(engine.pendingChanges) == [.saveZone(generation: 1), .saveRecord(Fixtures.id(2, generation: 1))])
  }

  @Test("A failed write of fetched records keeps the stored engine state, so the next start fetches them again")
  func failedFetchWriteHoldsEngineState() async throws {
    let store = try FailingWriteStore()
    defer { store.removeFolder() }
    let (writer, _) = try await store.makeWriterAndReader()
    try await Fixtures.seed(writer, entries: [1])
    try await writer.saveCategoryAssignmentEngineState(Data([1]))
    let factory = FakeCloudEngineFactory()
    let sync = factory.makeSync()
    await sync.attach(writer: writer)
    await sync.waitForOwnedFetches()
    let engine = try #require(factory.latest)
    try store.installFailingTrigger("INSERT", on: "ZCATEGORYASSIGNMENTRECORD")
    engine.nextFetch = [.fetchedRecords(modified: [Fixtures.record(1, "tech")], deleted: []), .stateUpdate(Data([2]))]

    await sync.fetchBeforeDrain()

    #expect(try await writer.categoryAssignmentQueueState().engineState == Data([1]))
    #expect(try await assignedCategory(1, in: writer) == nil)
    await sync.stop()
  }

  // MARK: - Reclassify All and retention

  @Test("Reclassify All while ready queues the old zone delete and the new zone and drops the old saves")
  func wipeRebuildsQueue() async throws {
    let (sync, engine, writer) = try await readySync()
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    #expect(engine.pendingChanges.contains(.saveRecord(Fixtures.id(1))))

    try await writer.resetClassification()

    #expect(Set(engine.pendingChanges) == [.deleteZone(generation: 0), .saveZone(generation: 1)])
    await sync.stop()
  }

  @Test("The purge queues the record delete, and a delete of a record that iCloud no longer holds removes the row")
  func expiredRecordsAreDeleted() async throws {
    let (sync, engine, writer) = try await readySync()
    let old = Date().addingTimeInterval(-40 * 86_400)
    try await writer.testInsertAssignment(entryID: 7, publishedAt: old, label: "tech")
    try await writer.testInsertAssignment(entryID: 8, publishedAt: old, label: "tech")
    engine.deleteFailures[8] = .notFound

    _ = try await writer.purgeEntriesOlderThan(30)
    #expect(Set(engine.pendingChanges).isSuperset(of: [.deleteRecord(Fixtures.id(7)), .deleteRecord(Fixtures.id(8))]))
    await sync.sendForBackgroundRun()

    #expect(try await writer.testAssignmentRows().isEmpty)
    #expect(engine.pendingChanges.isEmpty)
  }

  // MARK: - Account

  @Test("A sign-out clears the rows and the queue, keeps the categories, and stops the record of results")
  func signOutClears() async throws {
    let (sync, engine, writer) = try await readySync()
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))

    await engine.deliver(.accountChange(.signOut))
    try await writer.applyClassification(entryID: 2, result: shareable(2, "tech"))

    #expect(isAccountUnavailable(sync))
    #expect(engine.pendingChanges.isEmpty)
    #expect(try await writer.testAssignmentRows().isEmpty)
    #expect(try await assignedCategory(1, in: writer) == "tech")
    #expect(await writer.categoryAssignmentLink?.recordsResults == false)
  }

  @Test("An account switch clears the rows and makes no initial upload of existing categories")
  func accountSwitchMakesNoInitialUpload() async throws {
    let (sync, engine, writer) = try await readySync()
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))

    await engine.deliver(.accountChange(.switchAccounts))
    await sync.waitForOwnedFetches()

    #expect(isReady(sync))
    #expect(engine.pendingChanges == [.saveZone(generation: 0)])
    #expect(try await writer.testAssignmentRows().isEmpty)
    #expect(try await assignedCategory(1, in: writer) == "tech")
  }

  // MARK: - Units of work

  @Test("Two fetches before a drain share one fetch of the engine")
  func overlappingFetchesJoin() async throws {
    let (sync, engine, _) = try await readySync()
    engine.holdsFetch = true

    let first = BoundedTask { await sync.fetchBeforeDrain() }
    try await waitUntil("the fetch starts") { await engine.fetchCount == 2 }
    let second = BoundedTask { await sync.fetchBeforeDrain() }
    engine.holdsFetch = false

    _ = try await first.value("the first fetch ends")
    _ = try await second.value("the second fetch ends")
    #expect(engine.fetchCount == 2)
  }

  @Test("A fetch past the operation limit cancels the operations of the engine")
  func fetchPastLimitIsCancelled() async throws {
    let writer = try await Fixtures.makeWriter(entries: [])
    let factory = FakeCloudEngineFactory()
    let sync = factory.makeSync(sleep: { _ in })
    await sync.attach(writer: writer)
    await sync.waitForOwnedFetches()
    let engine = try #require(factory.latest)
    engine.holdsFetch = true

    _ = try await BoundedTask { await sync.fetchBeforeDrain() }.value("the fetch ends")

    #expect(engine.cancelCount >= 1)
  }

  @Test("A cancelled caller cancels the fetch that it started, and a stop starts no new unit")
  func cancelAndStop() async throws {
    let (sync, engine, writer) = try await readySync()
    engine.holdsFetch = true

    let fetch = BoundedTask { await sync.fetchBeforeDrain() }
    try await waitUntil("the fetch starts") { await engine.fetchCount == 2 }
    fetch.cancel()
    _ = try await fetch.value("the cancelled fetch ends")
    #expect(engine.cancelCount == 1)

    await sync.stop()
    sync.applicationDidBecomeActive()
    await sync.fetchBeforeDrain()
    await sync.sendForBackgroundRun()
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))

    guard case .off = sync.phase else {
      Issue.record("The stop left a phase other than off")
      return
    }
    #expect(engine.cancelCount == 2)
    #expect(engine.fetchCount == 2)
    #expect(engine.sendCount == 0)
    #expect(await writer.categoryAssignmentLink == nil)
  }
}

/// Pins the category assignment rules of the classification drain.
@MainActor
@Suite("Classification with category assignments", .serialized, .timeLimit(.minutes(1)))
struct ClassificationCategoryAssignmentTests {
  private typealias Fixtures = CategoryAssignmentFixtures

  @Test("A record that the fetch before the drain delivers classifies its entry with no provider request")
  func fetchBeforeDrainAvoidsProviderCall() async throws {
    let writer = try await Fixtures.makeWriter(entries: [1, 2])
    let factory = FakeCloudEngineFactory()
    let sync = factory.makeSync()
    await sync.attach(writer: writer)
    await sync.waitForOwnedFetches()
    let engine = try #require(factory.latest)
    engine.nextFetch = [.fetchedRecords(modified: [Fixtures.record(1, "world")], deleted: [])]
    let provider = FakeClassificationProvider()
    let classification = ClassificationEngine(providerFactoryOverride: { provider })
    classification.attachCategoryAssignmentFetch { await sync.fetchBeforeDrain() }

    await classification.classifyUnclassified(writer: writer)

    #expect(await provider.requestedTitles == ["Article 2"])
    #expect(try await assignedCategory(1, in: writer) == "world")
    #expect(try await assignedCategory(2, in: writer) == "tech")
    #expect(engine.fetchCount == 2)
    await sync.stop()
  }

  @Test("A drain whose fetch classifies every pending entry builds no provider")
  func fetchThatClassifiesAllBuildsNoProvider() async throws {
    let writer = try await Fixtures.makeWriter(entries: [1])
    let provider = FakeClassificationProvider()
    let classification = ClassificationEngine(providerFactoryOverride: { provider })
    classification.attachCategoryAssignmentFetch {
      _ = try? await writer.applyFetchedCategoryAssignments([Fixtures.value(1, "tech")], deleted: [])
    }

    await classification.classifyUnclassified(writer: writer)

    #expect(await provider.callCount == 0)
    #expect(try await assignedCategory(1, in: writer) == "tech")
  }

  @Test("A new entry with a stored record is classified at insert and gets no provider request")
  func storedRecordAvoidsProviderCall() async throws {
    let writer = try await Fixtures.makeWriter(entries: [1])
    try await writer.testInsertAssignment(entryID: 2, label: "world")
    _ = try await writer.persistEntries(try Fixtures.entries([2]), unreadIDs: [2])
    let provider = FakeClassificationProvider()
    let classification = ClassificationEngine(providerFactoryOverride: { provider })

    await classification.classifyUnclassified(writer: writer)

    #expect(await provider.requestedTitles == ["Article 1"])
    #expect(try await assignedCategory(2, in: writer) == "world")
  }

  @Test("A provider result and the content check record a row, and a fallback stays local")
  func onlyProviderResultsAndContentCheckRecord() async throws {
    let writer = try await DataWriterTestSupport.makeWriter()
    try await Fixtures.seed(writer, entries: [])
    let entries = try Fixtures.entries([1, 2, 3], untitled: [3])
    _ = try await writer.persistEntries(entries, unreadIDs: [1, 2, 3])
    await writer.attachCategoryAssignmentLink(Fixtures.recordingLink)
    let provider = FakeClassificationProvider()
    await provider.configureFailure(AppleFMClassificationError.guardrailViolation, forTitle: "Article 2")
    let classification = ClassificationEngine(providerFactoryOverride: { provider })

    await classification.classifyUnclassified(writer: writer)

    for id in 1...3 { #expect(try await assignedCategory(id, in: writer) != nil) }
    #expect(try await assignedCategory(2, in: writer) == uncategorizedLabel)
    let rows = try await writer.testAssignmentRows()
    #expect(rows.map(\.entryID) == [1, 3])
    #expect(rows.map(\.label) == ["tech", uncategorizedLabel])
  }

  @Test("Only a resolved provider result is shareable")
  func resolvedResultsAreShareable() throws {
    let input = ClassificationInput(entryID: 1, title: "t", body: "b", url: "")
    let categories = [CategoryDefinition(label: "tech", description: "", folderLabel: nil)]
    #expect(try resolveClassification(.choice(category: "tech"), input: input, categories: categories).isShareable)
    #expect(
      try resolveClassification(.generative(category: "tech", confidence: 0.1), input: input, categories: categories)
        .isShareable)
    #expect(!ClassificationResult(entryID: 1, categoryLabel: uncategorizedLabel).isShareable)
  }
}
