import Foundation
import Testing

@testable import Feeder

/// Pins the task owner of the taxonomy sync: only a committed user edit writes
/// the value, a device with no unwritten edit takes the value of iCloud, and
/// a received value acts like a local category change (`STACK.md § 5 →
/// Taxonomy sync`).
@MainActor
@Suite("Taxonomy sync", .serialized, .timeLimit(.minutes(1)))
struct TaxonomySyncTests {
  private typealias Fixtures = TaxonomySyncFixtures

  @MainActor
  private struct Harness {
    let sync: TaxonomySync
    let cloud: FakeTaxonomyCloudStore
    let ledger: MemoryTaxonomySyncLedger
    let writer: DataWriter
    let restarts: RestartRecorder

    /// Returns when the run has handled every event before this call.
    func settle() async throws {
      let count = cloud.synchronizeCount
      sync.applicationDidBecomeActive()
      try await waitUntil("the run handles a recheck") { await cloud.synchronizeCount > count }
    }
  }

  /// A new store, seeded by the bootstrap, and a started sync.
  private func start(
    cloudValue: TaxonomyValue? = nil, ledger: MemoryTaxonomySyncLedger = MemoryTaxonomySyncLedger(),
    isActive: Bool = true
  ) async throws -> Harness {
    let writer = try await DataWriterTestSupport.makeWriter()
    let outcome = try await writer.bootstrap()
    try await writer.syncFeeds([try FeedbinFixtures.subscription(id: 1, feedId: 100)])
    let cloud = try FakeTaxonomyCloudStore(value: cloudValue)
    let sync = TaxonomySync(cloud: cloud, ledger: ledger)
    let restarts = RestartRecorder()
    await sync.attach(
      writer: writer, storeWasSeeded: outcome.action == .seeded, restartClassification: restarts.restart)
    if isActive { sync.setActive(true) }
    return Harness(sync: sync, cloud: cloud, ledger: ledger, writer: writer, restarts: restarts)
  }

  // MARK: - New store

  @Test("A new install with a value in iCloud takes that value and writes nothing")
  func newInstallTakesCloudValue() async throws {
    let remote = Fixtures.remoteValue()
    let harness = try await start(cloudValue: remote)

    try await waitUntil("the store holds the value of iCloud") {
      await (try? harness.writer.taxonomySnapshot().value) == remote
    }
    #expect(harness.cloud.writes.isEmpty)
  }

  @Test("A new install with no value in iCloud keeps the seed and writes nothing")
  func newInstallWritesNoSeed() async throws {
    let harness = try await start()
    let seed = try await harness.writer.taxonomySnapshot().value

    try await harness.settle()

    #expect(harness.cloud.writes.isEmpty)
    #expect(try await harness.writer.taxonomySnapshot().value == seed)
  }

  @Test("Start Over takes the value of iCloud and writes no seed, also after an unwritten edit")
  func startOverTakesCloudValue() async throws {
    let remote = Fixtures.remoteValue()
    let harness = try await start(cloudValue: remote, ledger: MemoryTaxonomySyncLedger(edit: 3, published: 1))

    try await waitUntil("the store holds the value of iCloud") {
      await (try? harness.writer.taxonomySnapshot().value) == remote
    }
    #expect(harness.cloud.writes.isEmpty)
    #expect(!harness.ledger.hasUnpublishedEdit)
  }

  @Test("A launch in the background starts no run")
  func inactiveSyncDoesNotRun() async throws {
    let harness = try await start(cloudValue: Fixtures.remoteValue(), isActive: false)

    #expect(!harness.sync.isRunning)
    #expect(harness.cloud.synchronizeCount == 0)
  }

  // MARK: - Local edits

  @Test("A committed create, edit, reorder, and delete each write the whole taxonomy")
  func userEditsWriteTheValue() async throws {
    let harness = try await start()
    let writer = harness.writer
    let cloud = harness.cloud

    try await writer.addCategory(label: "mine", displayName: "Mine", description: "first", sortOrder: 5, folderLabel: nil)
    try await waitUntil("the create is written") { await cloud.writes.count == 1 }
    #expect(cloud.storedValue?.categories.contains { $0.label == "mine" } == true)

    try await writer.updateCategoryFields(label: "mine", displayName: "Mine", description: "second")
    try await waitUntil("the edit is written") { await cloud.writes.count == 2 }
    #expect(cloud.storedValue?.categories.first { $0.label == "mine" }?.description == "second")

    try await writer.reorderCategories(inFolder: nil, orderedLabels: ["mine"])
    try await waitUntil("the reorder is written") { await cloud.writes.count == 3 }
    #expect(cloud.storedValue?.categories.first { $0.label == "mine" }?.sortOrder == 0)

    try await writer.deleteCategory(label: "mine")
    try await waitUntil("the delete is written") { await cloud.writes.count == 4 }
    #expect(cloud.storedValue?.categories.contains { $0.label == "mine" } == false)
    #expect(cloud.storedValue == (try await writer.taxonomySnapshot().value))
    #expect(!harness.ledger.hasUnpublishedEdit)
  }

  @Test("An edit after the first read of iCloud writes the received taxonomy with the edit")
  func editAfterAdoptKeepsCloudTaxonomy() async throws {
    let remote = Fixtures.remoteValue()
    let harness = try await start(cloudValue: remote)
    try await waitUntil("the store holds the value of iCloud") {
      await (try? harness.writer.taxonomySnapshot().value) == remote
    }

    try await harness.writer.addFolder(label: "mine", displayName: "Mine", sortOrder: 1)

    try await waitUntil("the edit is written") { await harness.cloud.writes.count == 1 }
    #expect(harness.cloud.storedValue?.folders.map(\.label) == ["mine", "remote_folder"])
    #expect(harness.cloud.storedValue?.categories == remote.categories)
  }

  @Test("An edit while the sync is stopped is written at the next start")
  func stoppedSyncWritesAtNextStart() async throws {
    let harness = try await start()
    harness.sync.setActive(false)

    try await harness.writer.addFolder(label: "mine", displayName: "Mine", sortOrder: 1)
    #expect(harness.ledger.hasUnpublishedEdit)
    #expect(harness.cloud.writes.isEmpty)

    harness.sync.setActive(true)
    try await waitUntil("the edit is written") { await harness.cloud.writes.count == 1 }
    #expect(harness.cloud.storedValue?.folders.contains { $0.label == "mine" } == true)
  }

  @Test("A value too large for iCloud stays local and unwritten, and a later valid edit is written")
  func oversizedEditStaysUnwritten() async throws {
    let harness = try await start(cloudValue: Fixtures.remoteValue())
    try await waitUntil("the store holds the value of iCloud") {
      await (try? harness.writer.taxonomySnapshot().value) == Fixtures.remoteValue()
    }
    let large = String(repeating: "x", count: TaxonomyValue.maximumEncodedBytes)

    try await harness.writer.updateCategoryFields(label: "remote_root", displayName: "Remote Root", description: large)
    try await harness.settle()
    try await harness.settle()

    #expect(harness.cloud.writes.isEmpty)
    #expect(harness.ledger.hasUnpublishedEdit)
    let kept = try await harness.writer.taxonomySnapshot().value
    #expect(kept.categories.first { $0.label == "remote_root" }?.description == large)

    try await harness.writer.updateCategoryFields(label: "remote_root", displayName: "Remote Root", description: "short")
    try await waitUntil("the valid edit is written") { await harness.cloud.writes.count == 1 }
    #expect(harness.cloud.storedValue?.categories.first { $0.label == "remote_root" }?.description == "short")
    #expect(!harness.ledger.hasUnpublishedEdit)
  }

  @Test("A write that iCloud refuses over its quota is written again at the next recheck")
  func quotaViolationWritesAgain() async throws {
    let harness = try await start()
    try await harness.settle()
    try await harness.writer.addFolder(label: "mine", displayName: "Mine", sortOrder: 9)
    try await waitUntil("the edit is written") { await harness.cloud.writes.count == 1 }

    harness.cloud.notify(reason: .quotaViolation, changedKeys: nil)
    try await waitUntil("the refused write counts as unwritten") { harness.ledger.hasUnpublishedEdit }
    try await harness.settle()

    try await waitUntil("the edit is written again") { await harness.cloud.writes.count == 2 }
    #expect(!harness.ledger.hasUnpublishedEdit)
    #expect(try await harness.writer.taxonomySnapshot().value.folders.contains { $0.label == "mine" })
  }

  // MARK: - Received values

  @Test("A received value that removes a category moves its articles to the fallback and restarts classification")
  func receivedRemovalRestartsClassification() async throws {
    let harness = try await start()
    _ = try await harness.writer.persistEntries([try FeedbinFixtures.entry(id: 1)], unreadIDs: [1])
    try await harness.writer.applyClassification(
      entryID: 1, result: ClassificationResult(entryID: 1, categoryLabel: "apple"))
    try await harness.settle()
    let current = try await harness.writer.taxonomySnapshot().value
    let withoutApple = TaxonomyValue(
      folders: current.folders, categories: current.categories.filter { $0.label != "apple" },
      fallback: current.fallback)

    harness.cloud.deliver(try withoutApple.encoded())

    try await waitUntil("the article moves to the fallback") {
      await (try? harness.writer.fetchEntrySnapshot(feedbinEntryID: 1))??.primaryCategory == uncategorizedLabel
    }
    #expect(try await harness.writer.fetchEntrySnapshot(feedbinEntryID: 1)?.isClassified == true)
    #expect(harness.restarts.count == 1)
    #expect(harness.sync.appliedVersion == 1)
    #expect(harness.cloud.writes.isEmpty)
    #expect(harness.ledger.editGeneration == 0)
  }

  @Test("A received keyword change reaches the category definitions")
  func receivedKeywordChange() async throws {
    let harness = try await start()
    try await harness.settle()
    let current = try await harness.writer.taxonomySnapshot().value
    let changed = TaxonomyValue(
      folders: current.folders,
      categories: current.categories.map {
        guard $0.label == "apple" else { return $0 }
        return TaxonomyValue.Category(
          label: $0.label, displayName: $0.displayName, description: $0.description, keywords: ["new keyword"],
          sortOrder: $0.sortOrder, folderLabel: $0.folderLabel)
      },
      fallback: current.fallback)

    harness.cloud.deliver(try changed.encoded())

    try await waitUntil("the keywords change") {
      await (try? harness.writer.fetchCategoryDefinitions())?.first { $0.label == "apple" }?.keywords == ["new keyword"]
    }
    #expect(harness.restarts.count == 1)
  }

  @Test("A received value that does not decode or is not valid changes no row and no assignment")
  func badValueChangesNothing() async throws {
    let harness = try await start()
    try await harness.settle()
    _ = try await harness.writer.persistEntries([try FeedbinFixtures.entry(id: 1, title: "One")], unreadIDs: [1])
    try await harness.writer.applyClassification(
      entryID: 1, result: ClassificationResult(entryID: 1, categoryLabel: "apple"))
    let before = try await harness.writer.taxonomySnapshot()
    let invalid = TaxonomyValue(
      folders: [], categories: [Fixtures.category("a", name: "A", folder: "missing")], fallback: Fixtures.fallback)
    let blankLabel = Fixtures.remoteValue(categories: [
      Fixtures.category("remote_news", name: "Remote News", folder: "remote_folder"),
      Fixtures.category(" ", name: "Imported", folder: nil),
    ])

    harness.cloud.deliver(Data("not a taxonomy".utf8))
    try await harness.settle()
    harness.cloud.deliver(try invalid.encoded())
    try await harness.settle()
    harness.cloud.deliver(try blankLabel.encoded())
    try await harness.settle()

    #expect(try await harness.writer.taxonomySnapshot() == before)
    #expect(try await harness.writer.countEntries(primaryCategoryLabel: "apple") == 1)
    #expect(harness.restarts.count == 0)
    #expect(harness.sync.appliedVersion == 0)
  }

  @Test("A notification without a key list reads the value")
  func notificationWithoutKeysReadsValue() async throws {
    let harness = try await start()
    try await harness.settle()
    let remote = Fixtures.remoteValue()

    harness.cloud.deliver(try remote.encoded(), reason: .unknown, changedKeys: nil)

    try await waitUntil("the store holds the received value") {
      await (try? harness.writer.taxonomySnapshot().value) == remote
    }
  }

  @Test("An equal received value restarts nothing")
  func equalValueRestartsNothing() async throws {
    let harness = try await start()
    try await harness.settle()
    let current = try await harness.writer.taxonomySnapshot().value

    harness.cloud.deliver(try current.encoded(), reason: .unknown)
    try await harness.settle()

    #expect(harness.restarts.count == 0)
    #expect(harness.sync.appliedVersion == 0)
  }

  // MARK: - Off

  @Test("The unit-test host builds no opted-in product and gets the off sync")
  func testHostIsOff() {
    #expect(!TaxonomySyncGate.isOptedIn)
    #expect(TaxonomySync.make(environment: ProcessInfo.processInfo.environment).isOff)
  }

  @Test(
    "Only an opted-in build outside a test host, a preview, and the headless host makes the live store",
    arguments: [
      ([String: String](), true, true),
      ([:], false, false),
      (["XCTestBundlePath": "/tmp/Tests.xctest"], true, false),
      (["FEEDER_HEADLESS": "1"], true, false),
      (["XCODE_RUNNING_FOR_PREVIEWS": "1"], true, false),
    ])
  func factoryMakesLiveStoreOnlyWhenAllowed(environment: [String: String], isOptedIn: Bool, isLive: Bool) throws {
    var madeLiveStore = false
    let fake = try FakeTaxonomyCloudStore()
    let sync = TaxonomySync.make(environment: environment, isOptedIn: isOptedIn) {
      madeLiveStore = true
      return fake
    }

    #expect(madeLiveStore == isLive)
    #expect(sync.isOff == !isLive)
  }

  @Test("The off sync links no writer and never runs")
  func offSyncNeverRuns() async throws {
    let writer = try await DataWriterTestSupport.makeWriter()
    _ = try await writer.bootstrap()
    let ledger = MemoryTaxonomySyncLedger()
    let sync = TaxonomySync(cloud: nil, ledger: ledger)
    await sync.attach(writer: writer, storeWasSeeded: true, restartClassification: { _ in })
    sync.setActive(true)

    try await writer.addFolder(label: "mine", displayName: "Mine", sortOrder: 1)

    #expect(!sync.isRunning)
    #expect(ledger.editGeneration == 0)
  }
}

/// Pins the adapter over iCloud key-value storage with a private notification
/// center and an in-memory backing.
@MainActor
@Suite("Taxonomy cloud store adapter", .timeLimit(.minutes(1)))
struct TaxonomyCloudStoreAdapterTests {
  private final class Source: Sendable {}

  @Test("The adapter forwards reads, writes, and synchronize to its backing")
  func forwardsToBacking() {
    var stored: [String: Data] = [:]
    let store = KeyValueTaxonomyCloudStore(
      synchronize: { false }, data: { stored[$0] }, set: { stored[$1] = $0 }, notificationCenter: NotificationCenter(),
      notificationObject: nil)

    store.set(Data([1]), forKey: "taxonomy")

    #expect(store.data(forKey: "taxonomy") == Data([1]))
    #expect(!store.synchronize())
  }

  @Test("Each external change notification of the store becomes one change")
  func mapsNotifications() async throws {
    let center = NotificationCenter()
    let source = Source()
    let store = KeyValueTaxonomyCloudStore(
      synchronize: { true }, data: { _ in nil }, set: { _, _ in }, notificationCenter: center,
      notificationObject: source)
    let changes = store.externalChanges()
    let name = NSUbiquitousKeyValueStore.didChangeExternallyNotification

    center.post(name: name, object: Source())
    center.post(
      name: name, object: source,
      userInfo: [
        NSUbiquitousKeyValueStoreChangeReasonKey: NSUbiquitousKeyValueStoreServerChange,
        NSUbiquitousKeyValueStoreChangedKeysKey: ["other"],
      ])
    center.post(
      name: name, object: source, userInfo: [NSUbiquitousKeyValueStoreChangeReasonKey: NSUbiquitousKeyValueStoreQuotaViolationChange])
    center.post(name: name, object: source)

    var received: [TaxonomyCloudChange] = []
    for await change in changes {
      received.append(change)
      if received.count == 3 { break }
    }

    #expect(
      received == [
        TaxonomyCloudChange(reason: .server, changedKeys: ["other"]),
        TaxonomyCloudChange(reason: .quotaViolation, changedKeys: nil),
        TaxonomyCloudChange(reason: .unknown, changedKeys: nil),
      ])
    #expect(received.map { $0.mayChange(key: TaxonomySync.valueKey) } == [false, false, true])
    #expect(TaxonomyCloudChange(reason: .initialSync, changedKeys: ["taxonomy"]).mayChange(key: "taxonomy"))
  }
}
