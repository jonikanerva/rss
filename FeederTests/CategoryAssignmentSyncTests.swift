import Foundation
import SwiftData
import Testing
import os

@testable import Feeder

/// Pins the phases, the queue, the events, and the units of work of the
/// category assignment sync with a fake engine.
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

  private func isOff(_ sync: CategoryAssignmentSync) -> Bool {
    if case .off = sync.phase { return true }
    return false
  }

  private func shareable(_ id: Int, _ label: String) -> ClassificationResult { Fixtures.shareable(id, label) }

  // MARK: - Phases

  @Test("Without an engine factory the sync stays off and the writer has no link")
  func offWithoutFactory() async throws {
    let writer = try await Fixtures.makeWriter(entries: [1])
    let sync = CategoryAssignmentSync(makeEngine: nil)

    await sync.attach(writer: writer)
    sync.applicationDidBecomeActive()
    let fetch = await sync.fetchBeforeDrain()
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))

    #expect(isOff(sync))
    #expect(fetch == .unavailable)
    #expect(await writer.categoryAssignmentLink == nil)
    #expect(try await writer.testAssignmentRows().isEmpty)
  }

  @Test("Without an iCloud account the sync fetches and sends nothing and records no result, and stored rows still apply")
  func noAccount() async throws {
    let factory = FakeCloudEngineFactory()
    factory.status = .unavailable
    let writer = try await Fixtures.makeWriter(entries: [1])
    try await writer.testInsertAssignment(entryID: 3, label: "world")
    let sync = factory.makeSync()

    await sync.attach(writer: writer)
    sync.applicationDidBecomeActive()
    let fetch = await sync.fetchBeforeDrain()
    let send = await sync.sendForBackgroundRun()
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    _ = try await writer.persistEntries(try Fixtures.entries([3]), unreadIDs: [3])

    let engine = try #require(factory.latest)
    #expect(isAccountUnavailable(sync))
    #expect(fetch == .unavailable)
    #expect(send == .unavailable)
    #expect(engine.statusCount == 1)
    #expect(engine.fetchCount == 0)
    #expect(engine.sendCount == 0)
    #expect(engine.pendingChanges.isEmpty)
    #expect(try await writer.testAssignmentRows().map(\.entryID) == [3])
    #expect(try await assignedCategory(3, in: writer) == "world")
  }

  @Test("The engine starts from the stored state, and saves join the queue only after a committed fetch")
  func savesWaitForCommittedFetch() async throws {
    let writer = try await Fixtures.makeWriter(entries: [1])
    try await writer.saveCategoryAssignmentEngineState(Data([9]))
    try await writer.testInsertAssignment(entryID: 1, label: "tech", needsUpload: true)
    try await writer.testInsertAssignment(entryID: 2, label: "tech", needsDelete: true)
    let factory = FakeCloudEngineFactory()
    factory.configure = { $0.failsNextFetch = true }
    let sync = factory.makeSync()

    await sync.attach(writer: writer)
    await sync.waitForOwnedFetches()
    let engine = try #require(factory.latest)
    #expect(isReady(sync))
    #expect(engine.initialState == Data([9]))
    #expect(engine.fetchCount == 1)
    #expect(engine.pendingChanges == [.deleteRecord(2)])
    #expect(await sync.sendForBackgroundRun() == .committed)
    #expect(engine.sentRecords.isEmpty)
    #expect(engine.sentDeletes == [2])

    #expect(await sync.fetchBeforeDrain() == .committed)

    #expect(Set(engine.pendingChanges) == [.saveZone, .saveRecord(1)])
    #expect(await writer.categoryAssignmentLink?.recordsResults == true)
  }

  // MARK: - Uploads and conflicts

  @Test("A recorded result is queued with the zone and sent, and a saved record waits for no upload")
  func recordedResultIsSent() async throws {
    let (sync, engine, writer) = try await readySync()

    try await writer.applyClassification(entryID: 1, result: shareable(1, "world"))
    #expect(Set(engine.pendingChanges) == [.saveZone, .saveRecord(1)])
    await sync.sendForBackgroundRun()

    #expect(engine.sentRecords == [Fixtures.record(1, "world", publishedAt: try await writer.testEntryPublishedAt(1))])
    #expect(engine.zoneSaveCount == 1)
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
    #expect(sync.appliedVersion == 1)
    await sync.sendForBackgroundRun()
    #expect(engine.sentRecords.count == 1)
  }

  @Test("A conflict without a valid value of iCloud deletes the row, uploads nothing again, and a later fetch applies the record")
  func conflictWithoutServerValue() async throws {
    let factory = FakeCloudEngineFactory()
    let (sync, engine, writer) = try await readySync(entries: [1, 2, 3], factory: factory)
    for id in 1...3 { try await writer.applyClassification(entryID: id, result: shareable(id, "tech")) }
    engine.saveFailures[1] = .serverRecordChanged(server: nil)
    engine.saveFailures[3] = .serverRecordChanged(server: Fixtures.record(9, "world"))

    await sync.sendForBackgroundRun()

    #expect(try await writer.testAssignmentRows().map(\.entryID) == [2])
    #expect(try await writer.testAssignmentRows().first?.needsUpload == false)
    #expect(try await assignedCategory(1, in: writer) == "tech")
    await sync.attach(writer: writer)
    await sync.waitForOwnedFetches()
    let reopened = try #require(factory.latest)
    #expect(reopened !== engine)
    #expect(reopened.pendingChanges.isEmpty)
    reopened.nextFetch = [.fetchedRecords(modified: [Fixtures.record(1, "world")], deleted: [])]
    await sync.fetchBeforeDrain()
    #expect(try await assignedCategory(1, in: writer) == "world")
    #expect(engine.sentRecords.count == 3)
  }

  @Test("A failed record save is sent again at the next send")
  func failedSaveIsSentAgain() async throws {
    let (sync, engine, writer) = try await readySync()
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    engine.saveFailures[1] = .other

    await sync.sendForBackgroundRun()
    #expect(try await writer.testAssignmentRows().first?.needsUpload == true)
    #expect(engine.pendingChanges.isEmpty)
    await sync.sendForBackgroundRun()

    #expect(engine.sentRecords.count == 2)
    #expect(try await writer.testAssignmentRows().first?.needsUpload == false)
  }

  @Test("A send drops a queued change that the store no longer needs")
  func sendDropsObsoleteChanges() async throws {
    let (sync, engine, _) = try await readySync()
    engine.add([.saveZone, .saveRecord(5), .deleteRecord(6)])

    await sync.sendForBackgroundRun()

    #expect(engine.sendCount == 1)
    #expect(engine.zoneSaveCount == 0)
    #expect(engine.sentRecords.isEmpty)
    #expect(engine.sentDeletes.isEmpty)
  }

  // MARK: - Missing zone

  @Test("After a missing zone, saves wait for a committed fetch: not after a failed fetch or a failed write, and not after a purge")
  func missingZoneWaitsForCommittedFetch() async throws {
    let store = try FailingWriteStore()
    defer { store.removeFolder() }
    let (writer, _) = try await store.makeWriterAndReader()
    try await Fixtures.seed(writer, entries: [1, 2])
    let factory = FakeCloudEngineFactory()
    let sync = factory.makeSync()
    await sync.attach(writer: writer)
    await sync.waitForOwnedFetches()
    let engine = try #require(factory.latest)
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    engine.saveFailures[1] = .zoneNotFound

    await sync.sendForBackgroundRun()
    #expect(engine.pendingChanges.isEmpty)
    #expect(try await writer.testAssignmentRows().first?.needsUpload == true)

    engine.failsNextFetch = true
    #expect(await sync.fetchBeforeDrain() == .failed)
    #expect(engine.pendingChanges.isEmpty)
    await sync.sendForBackgroundRun()
    #expect(engine.sentRecords.count == 1)

    let purge = CategoryAssignmentCloudEvent.fetchedZoneDeletions([
      CategoryAssignmentZoneDeletion(zoneName: CategoryAssignmentCloudMapping.zoneName, reason: .purged)
    ])
    try store.installFailingTrigger("DELETE", on: "ZCATEGORYASSIGNMENTRECORD")
    engine.nextFetch = [purge]
    #expect(await sync.fetchBeforeDrain() == .failed)
    #expect(sync.isRestartPending)
    #expect(try await writer.testAssignmentRows().count == 1)
    try store.dropFailingTrigger()

    factory.configure = { $0.nextFetch = [purge] }
    #expect(await sync.fetchBeforeDrain() == .committed)
    let restarted = try #require(factory.latest)
    #expect(factory.engines.count == 2)
    #expect(try await writer.testAssignmentRows().isEmpty)
    await sync.sendForBackgroundRun()
    #expect(factory.engines.map(\.zoneSaveCount) == [1, 0])
    #expect(restarted.sentRecords.isEmpty)
    #expect(try await assignedCategory(1, in: writer) == "tech")

    try await writer.applyClassification(entryID: 2, result: shareable(2, "world"))
    await sync.sendForBackgroundRun()
    #expect(restarted.zoneSaveCount == 1)
    #expect(restarted.sentRecords.map(\.label) == ["world"])
  }

  // MARK: - Fetched changes

  @Test("The record read of a send returns no record while saves wait for a committed fetch")
  func recordsWaitForCommittedFetch() async throws {
    let (sync, engine, writer) = try await readySync()
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    let handler = try #require(engine.handler)
    #expect(await handler.records(for: [1]).count == 1)

    engine.saveFailures[1] = .zoneNotFound
    await sync.sendForBackgroundRun()
    #expect(await handler.records(for: [1]).isEmpty)

    #expect(await sync.fetchBeforeDrain() == .committed)
    #expect(await handler.records(for: [1]).count == 1)
    await sync.stop()
  }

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

  @Test("A fetched record replaces a pending upload, and the committed fetch drops its queued save")
  func fetchedRecordSupersedesUpload() async throws {
    let (sync, engine, writer) = try await readySync()
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    #expect(engine.pendingChanges.contains(.saveRecord(1)))
    engine.nextFetch = [.fetchedRecords(modified: [Fixtures.record(1, "world")], deleted: [])]

    await sync.fetchBeforeDrain()

    #expect(try await assignedCategory(1, in: writer) == "world")
    #expect(engine.pendingChanges.isEmpty)
  }

  @Test("A failed write of fetched records retires the engine, keeps the stored engine state, and the next trigger fetches again")
  func failedFetchWriteRetires() async throws {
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
    let records = CategoryAssignmentCloudEvent.fetchedRecords(modified: [Fixtures.record(1, "world")], deleted: [])
    engine.nextFetch = [records, .stateUpdate(Data([2]))]

    #expect(await sync.fetchBeforeDrain() == .failed)

    #expect(try await writer.categoryAssignmentEngineState() == Data([1]))
    #expect(try await assignedCategory(1, in: writer) == nil)
    #expect(sync.isRestartPending)
    #expect(isOff(sync))
    #expect(await writer.categoryAssignmentLink?.recordsResults == false)
    try store.dropFailingTrigger()
    factory.configure = { $0.nextFetch = [records] }

    #expect(await sync.fetchBeforeDrain() == .committed)

    #expect(factory.engines.count == 2)
    #expect(factory.latest?.initialState == Data([1]))
    #expect(try await assignedCategory(1, in: writer) == "world")
    await sync.stop()
  }

  // MARK: - Retention

  @Test("The purge queues the record deletes, a failed delete goes out again at the next send, and a missing record counts as deleted")
  func retentionDeletesRetry() async throws {
    let (sync, engine, writer) = try await readySync()
    let old = Date().addingTimeInterval(-40 * 86_400)
    for id in [7, 8, 9] { try await writer.testInsertAssignment(entryID: id, publishedAt: old, label: "tech") }
    engine.deleteFailures[7] = .other
    engine.deleteFailures[8] = .notFound

    _ = try await writer.purgeEntriesOlderThan(30)
    #expect(Set(engine.pendingChanges) == [.deleteRecord(7), .deleteRecord(8), .deleteRecord(9)])
    await sync.sendForBackgroundRun()
    #expect(try await writer.testAssignmentRows().map(\.entryID) == [7])
    #expect(engine.pendingChanges.isEmpty)
    await sync.sendForBackgroundRun()

    #expect(try await writer.testAssignmentRows().isEmpty)
    #expect(engine.sentDeletes.filter { $0 == 7 }.count == 2)
    #expect(!sync.isRestartPending)
  }

  // MARK: - Account

  @Test("A sign-out deletes the rows and the engine state, keeps the categories, and builds a new engine with no state")
  func signOutClears() async throws {
    let factory = FakeCloudEngineFactory()
    let (sync, engine, writer) = try await readySync(factory: factory)
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    try await writer.saveCategoryAssignmentEngineState(Data([5]))
    factory.status = .unavailable

    await engine.deliver(.accountChange(.signOut))
    try await writer.applyClassification(entryID: 2, result: shareable(2, "tech"))

    #expect(isAccountUnavailable(sync))
    #expect(factory.engines.count == 2)
    #expect(factory.latest?.initialState == nil)
    #expect(try await writer.testAssignmentRows().isEmpty)
    #expect(try await writer.testCloudSyncStateCount() == 0)
    #expect(try await assignedCategory(1, in: writer) == "tech")
    #expect(await writer.categoryAssignmentLink?.recordsResults == false)
  }

  @Test("An account switch clears the rows, enters ready with a new engine, and makes no initial upload")
  func accountSwitchMakesNoInitialUpload() async throws {
    let factory = FakeCloudEngineFactory()
    let (sync, engine, writer) = try await readySync(factory: factory)
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))

    await engine.deliver(.accountChange(.switchAccounts))
    await sync.waitForOwnedFetches()

    let next = try #require(factory.latest)
    #expect(next !== engine)
    #expect(isReady(sync))
    #expect(next.fetchCount == 1)
    #expect(next.pendingChanges.isEmpty)
    #expect(try await writer.testAssignmentRows().isEmpty)
    #expect(try await assignedCategory(1, in: writer) == "tech")
  }

  @Test("A replaced engine reads and writes no attachment, and the current engine still does")
  func replacedEngineChangesNothing() async throws {
    let factory = FakeCloudEngineFactory()
    let (sync, oldEngine, oldWriter) = try await readySync(entries: [1], factory: factory)
    let oldHandler = try #require(oldEngine.handler)
    let newWriter = try await Fixtures.makeWriter(entries: [1])
    await sync.attach(writer: newWriter)
    await sync.waitForOwnedFetches()
    let newEngine = try #require(factory.latest)
    try await newWriter.applyClassification(entryID: 1, result: shareable(1, "tech"))
    let records = CategoryAssignmentCloudEvent.fetchedRecords(modified: [Fixtures.record(1, "world")], deleted: [])

    await oldHandler.handle(records)
    await oldHandler.handle(.stateUpdate(Data([7])))
    let oldRead = await oldHandler.records(for: [1])

    #expect(oldRead.isEmpty)
    #expect(try await assignedCategory(1, in: newWriter) == "tech")
    #expect(try await assignedCategory(1, in: oldWriter) == nil)
    #expect(try await newWriter.categoryAssignmentEngineState() == nil)
    #expect(try await oldWriter.categoryAssignmentEngineState() == nil)
    #expect(await newEngine.handler?.records(for: [1]).count == 1)
    await newEngine.deliver(records)
    #expect(try await assignedCategory(1, in: newWriter) == "world")
    #expect(try await assignedCategory(1, in: oldWriter) == nil)
  }

  @Test("A late state update after a sign-out stores no engine state")
  func lateStateUpdateAfterSignOut() async throws {
    let factory = FakeCloudEngineFactory()
    let (sync, engine, writer) = try await readySync(factory: factory)
    let handler = try #require(engine.handler)
    factory.status = .unavailable
    await engine.deliver(.accountChange(.signOut))

    await handler.handle(.stateUpdate(Data([9])))

    #expect(try await writer.testCloudSyncStateCount() == 0)
    await factory.latest?.deliver(.stateUpdate(Data([4])))
    #expect(try await writer.categoryAssignmentEngineState() == Data([4]))
    await sync.stop()
  }

  @Test("Attach reads the queue after the account status, so a store change during the wait joins the queue")
  func attachReadsStoreAfterStatus() async throws {
    let writer = try await Fixtures.makeWriter(entries: [1])
    let factory = FakeCloudEngineFactory()
    factory.holdsStatus = true
    let sync = factory.makeSync()
    let attach = BoundedTask { await sync.attach(writer: writer) }
    try await waitUntil("the status read starts") { await factory.latest?.statusCount == 1 }
    let engine = try #require(factory.latest)

    try await writer.testInsertAssignment(entryID: 1, publishedAt: Date(), label: "tech", needsUpload: true)
    try await writer.testInsertAssignment(
      entryID: 2, publishedAt: Date().addingTimeInterval(-40 * 86_400), label: "tech")
    _ = try await writer.purgeEntriesOlderThan(30)
    engine.holdsStatus = false
    _ = try await attach.value("the attach ends")
    await sync.waitForOwnedFetches()

    #expect(isReady(sync))
    #expect(Set(engine.pendingChanges) == [.saveZone, .saveRecord(1), .deleteRecord(2)])
  }

  @Test("A sign-out during the status read wins over the late status of the old engine")
  func signOutDuringStatusRead() async throws {
    let writer = try await Fixtures.makeWriter(entries: [1])
    let factory = FakeCloudEngineFactory()
    factory.holdsStatus = true
    let sync = factory.makeSync()
    let attach = BoundedTask { await sync.attach(writer: writer) }
    try await waitUntil("the status read starts") { await factory.latest?.statusCount == 1 }
    let first = try #require(factory.latest)
    factory.holdsStatus = false
    factory.status = .unavailable

    await first.deliver(.accountChange(.signOut))
    first.holdsStatus = false
    _ = try await attach.value("the attach ends")

    #expect(factory.engines.count == 2)
    #expect(isAccountUnavailable(sync))
    #expect(first.fetchCount == 0)
    #expect(await writer.categoryAssignmentLink?.recordsResults == false)
  }

  // MARK: - Units of work

  @Test("A second fetch joins the fetch in flight")
  func overlappingFetchesJoin() async throws {
    let (sync, engine, _) = try await readySync()
    let base = engine.fetchCount
    engine.holdsFetch = true

    let first = BoundedTask { await sync.fetchBeforeDrain() }
    try await waitUntil("the fetch starts") { await engine.fetchCount == base + 1 }
    let second = BoundedTask { await sync.fetchBeforeDrain() }
    for _ in 0..<10 { await Task.yield() }
    #expect(!second.isFinished)
    engine.holdsFetch = false

    #expect(try await first.value("the first fetch ends") == .committed)
    #expect(try await second.value("the second fetch ends") == .committed)
    #expect(engine.fetchCount == base + 1)
  }

  @Test("A caller that is cancelled before the admission makes no engine call")
  func cancelledCallerMakesNoEngineCall() async throws {
    let (sync, engine, writer) = try await readySync()
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))
    let fetchesBefore = engine.fetchCount

    let cancelled = Task { () -> [CategoryAssignmentUnitResult] in
      withUnsafeCurrentTask { $0?.cancel() }
      return [await sync.fetchBeforeDrain(), await sync.sendForBackgroundRun()]
    }

    #expect(await cancelled.value == [.cancelled, .cancelled])
    #expect(engine.fetchCount == fetchesBefore)
    #expect(engine.sendCount == 0)
    #expect(await sync.fetchBeforeDrain() == .committed)
    #expect(engine.fetchCount == fetchesBefore + 1)
  }

  @Test("A cancel after the admission cancels the operation and waits for its end")
  func cancelAfterAdmission() async throws {
    let (sync, engine, _) = try await readySync()
    let cancelsBefore = engine.cancelCount
    engine.holdsFetch = true

    let fetch = BoundedTask { await sync.fetchBeforeDrain() }
    try await waitUntil("the fetch starts") { await sync.operationsInFlight == 1 }
    fetch.cancel()

    #expect(try await fetch.value("the cancelled fetch ends") == .cancelled)
    #expect(engine.cancelCount == cancelsBefore + 1)
    #expect(sync.operationsInFlight == 0)
    #expect(!sync.isRestartPending)
    #expect(isReady(sync))
  }

  @Test("A timeout returns to the caller at once, retires the engine, and a new engine starts only after the old operation ends")
  func timeoutRetiresEngine() async throws {
    let sleep = CancellableManualSleep()
    let writer = try await Fixtures.makeWriter(entries: [1])
    let factory = FakeCloudEngineFactory()
    let sync = factory.makeSync(sleep: sleep.sleep)
    await sync.attach(writer: writer)
    await sync.waitForOwnedFetches()
    let engine = try #require(factory.latest)
    engine.holdsFetch = true
    engine.ignoresCancelOperations = true
    engine.nextFetch = [.fetchedRecords(modified: [Fixtures.record(1, "world")], deleted: [])]

    let fetch = BoundedTask { await sync.fetchBeforeDrain() }
    try await waitUntil("the fetch starts and its timer waits") {
      await sync.operationsInFlight == 1 && sleep.waitingCount == 1
    }
    sleep.fireAll()

    #expect(try await fetch.value("the timed-out fetch returns") == .timedOut)
    #expect(sync.operationsInFlight == 1)
    #expect(sync.isRestartPending)
    #expect(await sync.fetchBeforeDrain() == .unavailable)
    #expect(await sync.sendForBackgroundRun() == .unavailable)
    #expect(factory.engines.count == 1)
    #expect(engine.fetchCount == 2)
    try await waitUntil("the engine operations are cancelled") { await engine.cancelCount == 1 }

    engine.holdsFetch = false
    try await waitUntil("the old operation ends") { await sync.operationsInFlight == 0 }
    #expect(try await assignedCategory(1, in: writer) == nil)
    #expect(await sync.fetchBeforeDrain() == .committed)
    #expect(factory.engines.count == 2)
    #expect((factory.latest?.fetchCount ?? 0) >= 1)
  }

  @Test("A stop cancels the operations of the engine, and no unit runs after it")
  func stopAdmitsNothing() async throws {
    let (sync, engine, writer) = try await readySync()
    let fetchesBefore = engine.fetchCount

    await sync.stop()
    sync.applicationDidBecomeActive()
    let fetch = await sync.fetchBeforeDrain()
    let send = await sync.sendForBackgroundRun()
    try await writer.applyClassification(entryID: 1, result: shareable(1, "tech"))

    #expect(isOff(sync))
    #expect([fetch, send] == [.unavailable, .unavailable])
    #expect(engine.cancelCount == 1)
    #expect(engine.fetchCount == fetchesBefore)
    #expect(engine.sendCount == 0)
    #expect(await writer.categoryAssignmentLink == nil)
    #expect(try await writer.testAssignmentRows().isEmpty)
  }
}

/// A thread-safe counter for a `@Sendable` closure.
final class CallCounter: Sendable {
  private let count = OSAllocatedUnfairLock(initialState: 0)
  var value: Int { count.withLock { $0 } }
  func increment() { count.withLock { $0 += 1 } }
}

/// Pins the category assignment rules of the classification drain.
@MainActor
@Suite("Classification with category assignments", .serialized, .timeLimit(.minutes(1)))
struct ClassificationCategoryAssignmentTests {
  private typealias Fixtures = CategoryAssignmentFixtures

  private func readySync(
    _ writer: DataWriter, factory: FakeCloudEngineFactory = FakeCloudEngineFactory()
  ) async throws -> (CategoryAssignmentSync, FakeCategoryAssignmentCloudEngine) {
    let sync = factory.makeSync()
    await sync.attach(writer: writer)
    await sync.waitForOwnedFetches()
    return (sync, try #require(factory.latest))
  }

  private func runner(
    _ writer: DataWriter, provider: FakeClassificationProvider, isBackgroundDrain: Bool = false,
    fetch: (@Sendable () async -> Void)? = nil
  ) -> ClassificationRunner {
    ClassificationRunner(
      writer: writer, providerFactory: { provider }, reportProgress: { _ in }, isBackgroundDrain: isBackgroundDrain,
      fetchCategoryAssignments: fetch)
  }

  // MARK: - Fetch before a drain

  @Test("A record that the fetch before the drain delivers classifies its entry with no provider request")
  func fetchBeforeDrainAvoidsProviderCall() async throws {
    let writer = try await Fixtures.makeWriter(entries: [1, 2])
    let (sync, engine) = try await readySync(writer)
    engine.nextFetch = [.fetchedRecords(modified: [Fixtures.record(1, "world")], deleted: [])]
    let fetchesBefore = engine.fetchCount
    let provider = FakeClassificationProvider()
    let classification = ClassificationEngine(providerFactoryOverride: { provider })
    classification.attachCategoryAssignmentFetch { await sync.fetchBeforeDrain() }

    await classification.classifyUnclassified(writer: writer)

    #expect(await provider.requestedTitles == ["Article 2"])
    #expect(try await assignedCategory(1, in: writer) == "world")
    #expect(try await assignedCategory(2, in: writer) == "tech")
    #expect(engine.fetchCount == fetchesBefore + 1)
    await sync.stop()
  }

  @Test("An explicit drain with no pending entry fetches and corrects a classified article")
  func explicitDrainFetchesWithoutPendingEntries() async throws {
    let writer = try await Fixtures.makeWriter(entries: [1])
    try await writer.applyClassification(entryID: 1, result: ClassificationResult(entryID: 1, categoryLabel: "tech"))
    let (sync, engine) = try await readySync(writer)
    engine.nextFetch = [.fetchedRecords(modified: [Fixtures.record(1, "world")], deleted: [])]
    let fetchesBefore = engine.fetchCount
    let factoryCalls = CallCounter()
    let provider = FakeClassificationProvider()
    let classification = ClassificationEngine(providerFactoryOverride: {
      factoryCalls.increment()
      return provider
    })
    classification.attachCategoryAssignmentFetch { await sync.fetchBeforeDrain() }

    await classification.classifyUnclassified(writer: writer)

    #expect(engine.fetchCount == fetchesBefore + 1)
    #expect(try await assignedCategory(1, in: writer) == "world")
    #expect(factoryCalls.value == 0)
    await sync.stop()
  }

  @Test("A batch of the loop fetches only when it finds pending entries, and a one-shot drain always fetches")
  func loopBatchFetchesOnlyWhenPending() async throws {
    let writer = try await Fixtures.makeWriter(entries: [])
    let fetches = CallCounter()
    let provider = FakeClassificationProvider()
    let drain = runner(writer, provider: provider) { fetches.increment() }

    _ = await drain.runOneBatch(cutoffDate: .distantPast, assignmentFetch: .whenPending)
    #expect(fetches.value == 0)
    _ = await drain.runOneBatch(cutoffDate: .distantPast, assignmentFetch: .first)
    #expect(fetches.value == 1)
    _ = try await writer.persistEntries(try Fixtures.entries([1]), unreadIDs: [1])
    _ = await drain.runOneBatch(cutoffDate: .distantPast, assignmentFetch: .whenPending)
    #expect(fetches.value == 2)
    #expect(await provider.callCount == 1)
  }

  @Test("Before each request the drain checks again that the entry is pending")
  func recheckBeforeEachRequest() async throws {
    let writer = try await Fixtures.makeWriter(entries: [1, 2])
    let provider = FakeClassificationProvider()
    await provider.configureHold(true)
    let classification = ClassificationEngine(providerFactoryOverride: { provider })

    let drain = BoundedTask { await classification.classifyUnclassified(writer: writer) }
    await provider.waitForCalls(1)
    _ = try await writer.applyFetchedCategoryAssignments([Fixtures.value(2, "world")], deleted: [])
    await provider.configureHold(false)
    _ = try await drain.value("the drain ends")

    #expect(await provider.requestedTitles == ["Article 1"])
    #expect(try await assignedCategory(1, in: writer) == "tech")
    #expect(try await assignedCategory(2, in: writer) == "world")
  }

  @Test("A record that arrives during the provider request wins over the result")
  func fetchedRecordDuringRequestWins() async throws {
    let writer = try await Fixtures.makeWriter(entries: [1])
    await writer.attachCategoryAssignmentLink(Fixtures.recordingLink)
    let provider = FakeClassificationProvider()
    await provider.configureHold(true)
    let classification = ClassificationEngine(providerFactoryOverride: { provider })

    let drain = BoundedTask { await classification.classifyUnclassified(writer: writer) }
    await provider.waitForCalls(1)
    _ = try await writer.applyFetchedCategoryAssignments([Fixtures.value(1, "world")], deleted: [])
    await provider.configureHold(false)
    _ = try await drain.value("the drain ends")

    #expect(await provider.callCount == 1)
    #expect(try await assignedCategory(1, in: writer) == "world")
    #expect(try await writer.testAssignmentRows().map(\.needsUpload) == [false])
  }

  @Test("A drain whose fetch classifies every pending entry builds no provider")
  func fetchThatClassifiesAllBuildsNoProvider() async throws {
    let writer = try await Fixtures.makeWriter(entries: [1])
    let factoryCalls = CallCounter()
    let provider = FakeClassificationProvider()
    let classification = ClassificationEngine(providerFactoryOverride: {
      factoryCalls.increment()
      return provider
    })
    classification.attachCategoryAssignmentFetch {
      _ = try? await writer.applyFetchedCategoryAssignments([Fixtures.value(1, "tech")], deleted: [])
    }

    await classification.classifyUnclassified(writer: writer)

    #expect(factoryCalls.value == 0)
    #expect(try await assignedCategory(1, in: writer) == "tech")
    _ = try await writer.persistEntries(try Fixtures.entries([2]), unreadIDs: [2])
    await classification.classifyUnclassified(writer: writer)
    #expect(factoryCalls.value == 1)
  }

  @Test("A new entry with a copy row is classified at insert and gets no provider request")
  func storedRecordAvoidsProviderCall() async throws {
    let writer = try await Fixtures.makeWriter(entries: [1])
    await writer.attachCategoryAssignmentLink(Fixtures.readingLink)
    try await writer.testInsertAssignment(entryID: 2, label: "world")
    _ = try await writer.persistEntries(try Fixtures.entries([2]), unreadIDs: [2])
    let provider = FakeClassificationProvider()
    let classification = ClassificationEngine(providerFactoryOverride: { provider })

    await classification.classifyUnclassified(writer: writer)

    #expect(await provider.requestedTitles == ["Article 1"])
    #expect(try await assignedCategory(2, in: writer) == "world")
  }

  // MARK: - Shareable results

  @Test("A provider result and the content check record a row, and each local fallback records none")
  func onlyProviderResultsAndContentCheckRecord() async throws {
    let writer = try await Fixtures.makeWriter(entries: [])
    _ = try await writer.persistEntries(try Fixtures.entries([1, 2, 3], untitled: [3]), unreadIDs: [1, 2, 3])
    await writer.attachCategoryAssignmentLink(Fixtures.recordingLink)
    let provider = FakeClassificationProvider()
    await provider.configureFailure(AppleFMClassificationError.guardrailViolation, forTitle: "Article 2")
    let classification = ClassificationEngine(providerFactoryOverride: { provider })

    await classification.classifyUnclassified(writer: writer)

    #expect(try await assignedCategory(2, in: writer) == uncategorizedLabel)
    let rows = try await writer.testAssignmentRows()
    #expect(rows.map(\.entryID) == [1, 3])
    #expect(rows.map(\.label) == ["tech", uncategorizedLabel])
  }

  @Test("The fallback for an unsupported language and the fallback after three strikes record no row")
  func languageAndStrikeFallbacksStayLocal() async throws {
    let writer = try await Fixtures.makeWriter(entries: [1, 2])
    await writer.attachCategoryAssignmentLink(Fixtures.recordingLink)
    let provider = FakeClassificationProvider()
    await provider.configureSupportedLanguages(["xx"])
    var failures = TransientEntryFailures()
    for _ in 0..<TransientEntryFailures.fallbackDrainCount { failures.record(failedIDs: [2], anotherEntrySucceeded: true) }

    _ = await runner(writer, provider: provider).runOneBatch(cutoffDate: .distantPast, failures: &failures)

    #expect(await provider.callCount == 0)
    #expect(try await assignedCategory(1, in: writer) == uncategorizedLabel)
    #expect(try await assignedCategory(2, in: writer) == uncategorizedLabel)
    #expect(try await writer.testAssignmentRows().isEmpty)
    // The same link records a shareable result.
    _ = try await writer.persistEntries(try Fixtures.entries([3]), unreadIDs: [3])
    try await writer.applyClassification(entryID: 3, result: Fixtures.shareable(3, "tech"))
    #expect(try await writer.testAssignmentRows().map(\.entryID) == [3])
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

  // MARK: - Kept results

  @Test("A failed result write keeps the provider result: later drains send no request, and the result commits after recovery")
  func failedResultWriteKeepsResult() async throws {
    let store = try FailingWriteStore()
    defer { store.removeFolder() }
    let (writer, _) = try await store.makeWriterAndReader()
    try await Fixtures.seed(writer, entries: [1])
    await writer.attachCategoryAssignmentLink(Fixtures.recordingLink)
    try store.installFailingTrigger("INSERT", on: "ZCATEGORYASSIGNMENTRECORD")
    let provider = FakeClassificationProvider()
    let classification = ClassificationEngine(providerFactoryOverride: { provider })

    for _ in 0..<3 { await classification.classifyUnclassified(writer: writer) }

    #expect(await provider.callCount == 1)
    #expect(try await assignedCategory(1, in: writer) == nil)
    #expect(classification.lastAbort == nil)
    #expect(classification.currentEntryFailures.keptResults.map(\.entryID) == [1])
    try store.dropFailingTrigger()

    await classification.classifyUnclassified(writer: writer)

    #expect(await provider.callCount == 1)
    #expect(try await assignedCategory(1, in: writer) == "tech")
    #expect(try await writer.testAssignmentRows().map(\.needsUpload) == [true])
    #expect(classification.currentEntryFailures.keptResults.isEmpty)
  }

  @Test("A background drain writes a kept result before any request, and sends no request when that write fails")
  func backgroundDrainWritesKeptResultFirst() async throws {
    let store = try FailingWriteStore()
    defer { store.removeFolder() }
    let (writer, _) = try await store.makeWriterAndReader()
    try await Fixtures.seed(writer, entries: [1, 2])
    let provider = FakeClassificationProvider()
    let drain = runner(writer, provider: provider, isBackgroundDrain: true)
    var failures = TransientEntryFailures()
    failures.keep(Fixtures.shareable(1, "world"))
    try store.installFailingTrigger("UPDATE", on: "ZENTRY")

    let failed = await drain.runOneBatch(cutoffDate: .distantPast, failures: &failures)

    guard case .aborted(.transient, completed: 0) = failed else {
      Issue.record("The drain did not stop with the transient disposition")
      return
    }
    #expect(await provider.callCount == 0)
    #expect(failures.keptResults.map(\.entryID) == [1])
    try store.dropFailingTrigger()

    _ = await drain.runOneBatch(cutoffDate: .distantPast, failures: &failures)

    #expect(try await assignedCategory(1, in: writer) == "world")
    #expect(await provider.requestedTitles == ["Article 2"])
    #expect(failures.keptResults.isEmpty)
  }

  @Test("A kept result with a label that no longer exists is dropped")
  func keptResultWithRemovedLabelIsDropped() async throws {
    let writer = try await Fixtures.makeWriter(entries: [1])
    let provider = FakeClassificationProvider()
    var failures = TransientEntryFailures()
    failures.keep(Fixtures.shareable(1, "removed"))

    _ = await runner(writer, provider: provider).runOneBatch(cutoffDate: .distantPast, failures: &failures)

    #expect(failures.keptResults.isEmpty)
    #expect(try await assignedCategory(1, in: writer) == "tech")
    #expect(await provider.callCount == 1)
  }

  // MARK: - Reclassify All

  @Test("Reclassify All fetches first: results apply to entries with rows and upload nothing, and an entry without a row uploads")
  func reclassifyAllStaysLocal() async throws {
    let writer = try await Fixtures.makeWriter(entries: [1, 2])
    let (sync, engine) = try await readySync(writer)
    engine.nextFetch = [.fetchedRecords(modified: [Fixtures.record(1, "world")], deleted: [])]
    await sync.fetchBeforeDrain()
    #expect(try await assignedCategory(1, in: writer) == "world")
    engine.nextFetch = [.fetchedRecords(modified: [Fixtures.record(1, "world")], deleted: [])]
    let fetchesBefore = engine.fetchCount
    let provider = FakeClassificationProvider()
    let classification = ClassificationEngine(providerFactoryOverride: { provider })
    classification.attachCategoryAssignmentFetch { await sync.fetchBeforeDrain() }

    await classification.reclassifyAll(writer: writer)
    await sync.sendForBackgroundRun()

    #expect(engine.fetchCount == fetchesBefore + 1)
    #expect(await provider.callCount == 2)
    #expect(try await assignedCategory(1, in: writer) == "tech")
    #expect(try await assignedCategory(2, in: writer) == "tech")
    let rows = try await writer.testAssignmentRows()
    #expect(rows.map(\.label) == ["world", "tech"])
    #expect(rows.allSatisfy { !$0.needsUpload && !$0.labelPending })
    #expect(engine.sentRecords.map(\.name.recordName) == ["2"])
    await sync.stop()
  }
}
