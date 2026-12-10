import Foundation
import SwiftData
import Testing

@testable import Feeder

/// Regression detector for the off-main executor binding.
///
/// `DefaultSerialModelExecutor` runs an actor method's body on the awaiting
/// caller's thread, which is main for every MainActor call site, so a reverted
/// binding is a silent performance regression no functional assertion catches.
/// This suite is `@MainActor` to reproduce that call shape: every guarded
/// method opens with a not-on-main precondition, so a reverted binding traps
/// loudly instead of hanging quietly.
@MainActor
@Suite("DataWriter off-main executor")
struct DataWriterOffMainExecutorTests {
  @Test
  func guardedWriteRunsOffMainWhenAwaitedFromMainActor() async throws {
    let container = try DataWriterTestSupport.makeInMemoryContainer()
    let writer = await DataWriter.makeDetached(
      modelContainer: container, defaultsFlagStore: InMemoryFlagStore())

    // `bootstrap()` is a guarded write (fetchCount + seed + save). The real
    // assertion is the precondition NOT trapping; the outcome check just
    // proves the write completed against the fresh store.
    let outcome = try await writer.bootstrap()
    #expect(outcome.action == .seeded)
  }

  @Test
  func accountDataDeleteRunsOffMainWhenAwaitedFromMainActor() async throws {
    let container = try DataWriterTestSupport.makeInMemoryContainer()
    let writer = await DataWriter.makeDetached(
      modelContainer: container, defaultsFlagStore: InMemoryFlagStore())

    let deletion = try await writer.deleteAccountData()
    #expect(deletion == AccountDataDeletion(feedCount: 0, entryModelIDs: []))
  }

  @Test
  func markUnreadWriteRunsOffMainWhenAwaitedFromMainActor() async throws {
    let container = try DataWriterTestSupport.makeInMemoryContainer()
    let writer = await DataWriter.makeDetached(
      modelContainer: container, defaultsFlagStore: InMemoryFlagStore())

    try await writer.markEntriesUnread(feedbinEntryIDs: [1])
  }

  /// The read-state routine runs this write at each app activation.
  @Test
  func readStateUpdateRunsOffMainWhenAwaitedFromMainActor() async throws {
    let container = try DataWriterTestSupport.makeInMemoryContainer()
    let writer = await DataWriter.makeDetached(
      modelContainer: container, defaultsFlagStore: InMemoryFlagStore())

    let flips = try await writer.updateReadState(unreadIDs: [], queuedReadIDs: [], queuedUnreadIDs: [], heldIDs: [])
    #expect(flips == 0)
  }

  /// The feed icon pass runs these after each sync, and one write per batch.
  @Test
  func feedIconReadAndWriteRunOffMainWhenAwaitedFromMainActor() async throws {
    let container = try DataWriterTestSupport.makeInMemoryContainer()
    let writer = await DataWriter.makeDetached(
      modelContainer: container, defaultsFlagStore: InMemoryFlagStore())
    try await writer.syncFeeds([try FeedbinFixtures.subscription(id: 1, feedId: 100, siteUrl: "https://a.example")])
    let icons = [FeedbinIcon(host: "a.example", url: "https://icons.example/a.png")]

    let needed = try await writer.iconURLsNeedingFetch(icons)
    try await writer.syncIcons(icons, prefetchedData: ["https://icons.example/a.png": Data([1])])

    #expect(needed == ["https://icons.example/a.png"])
    #expect(try await writer.iconURLsNeedingFetch(icons).isEmpty)
  }

  /// The taxonomy sync runs these at each read of iCloud.
  @Test
  func taxonomySnapshotAndApplyRunOffMainWhenAwaitedFromMainActor() async throws {
    let container = try DataWriterTestSupport.makeInMemoryContainer()
    let writer = await DataWriter.makeDetached(
      modelContainer: container, defaultsFlagStore: InMemoryFlagStore())

    let snapshot = try await writer.taxonomySnapshot()
    let outcome = try await writer.applyTaxonomy(snapshot.value, replacing: snapshot.value)

    #expect(outcome == .unchanged)
  }

  /// A user edit of the taxonomy reads the taxonomy before the edit and, with
  /// the sync on, after the commit.
  @Test
  func taxonomyEditReadsRunOffMainWhenAwaitedFromMainActor() async throws {
    let container = try DataWriterTestSupport.makeInMemoryContainer()
    let writer = await DataWriter.makeDetached(
      modelContainer: container, defaultsFlagStore: InMemoryFlagStore())
    let written = TaxonomyValueBox()
    await writer.attachTaxonomyEditLink(TaxonomyEditLink(editCommitted: { value, _ in written.value = value }))

    try await writer.addFolder(label: "tech", displayName: "Tech", sortOrder: 0)

    #expect(written.value?.folders.map(\.label) == ["tech"])
  }

  /// Every store operation of the category assignment sync, and each writer
  /// operation that reads the copy rows while a link is attached.
  @Test
  func categoryAssignmentOperationsRunOffMainWhenAwaitedFromMainActor() async throws {
    let container = try DataWriterTestSupport.makeInMemoryContainer()
    let writer = await DataWriter.makeDetached(
      modelContainer: container, defaultsFlagStore: InMemoryFlagStore())
    try await CategoryAssignmentFixtures.seed(writer, entries: [])
    await writer.attachCategoryAssignmentLink(CategoryAssignmentFixtures.recordingLink)

    _ = try await writer.persistEntries(try CategoryAssignmentFixtures.entries([1, 2]), unreadIDs: [1, 2])
    #expect(try await writer.isEntryPending(1))
    try await writer.applyClassification(entryID: 1, result: CategoryAssignmentFixtures.shareable(1, "tech"))
    try await writer.saveCategoryAssignmentEngineState(Data([1]))
    let applied = try await writer.applyFetchedCategoryAssignments([CategoryAssignmentFixtures.value(2, "world")], deleted: [])
    let state = try await writer.categoryAssignmentQueueState()
    let uploads = try await writer.categoryAssignmentUploads([1])
    _ = try await writer.applySentCategoryAssignments(saved: [1], conflicts: [], deleted: [])
    try await writer.resetClassification()
    _ = try await writer.purgeEntriesOlderThan(30)
    try await writer.deleteCategoryAssignmentRows()
    try await writer.clearCategoryAssignments()

    #expect(applied == 1)
    #expect(state.pendingUploads == [1])
    #expect(uploads.keys.sorted() == [1])
    #expect(try await writer.categoryAssignmentEngineState() == nil)
  }
}

@MainActor
private final class TaxonomyValueBox {
  var value: TaxonomyValue?
}
