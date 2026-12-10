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

  /// The category assignment sync runs these at each start and each fetch.
  @Test
  func categoryAssignmentReadAndApplyRunOffMainWhenAwaitedFromMainActor() async throws {
    let container = try DataWriterTestSupport.makeInMemoryContainer()
    let writer = await DataWriter.makeDetached(
      modelContainer: container, defaultsFlagStore: InMemoryFlagStore())

    let outcome = try await writer.applyFetchedCategoryAssignments(
      [CategoryAssignmentFixtures.value(1, "tech")], deleted: [])
    let state = try await writer.categoryAssignmentQueueState()

    #expect(outcome.appliedEntryCount == 0)
    #expect(state.changes == [.saveZone(generation: 0)])
  }
}

@MainActor
private final class TaxonomyValueBox {
  var value: TaxonomyValue?
}
