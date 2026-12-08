import Foundation
import SwiftData

@testable import Feeder

// MARK: - Fake Feedbin client

/// In-memory `FeedbinClientProtocol` for the sync tests. It models only the
/// surface those tests exercise; a method the engine calls but no test asserts
/// on returns a safe default and still behaves like the real client, so a sync
/// runs end to end. The methods that the tests assert on record their calls, so
/// a test introspects the orchestration without reaching into private state.
actor FakeFeedbinClient: FeedbinClientProtocol {
  // MARK: Configurable responses

  var subscriptionsResponse: [FeedbinSubscription] = []
  var unreadIDsResponse: [Int] = []
  var iconsResponse: [FeedbinIcon] = []
  var entryPagesResponse: [FeedbinEntriesPage] = []
  /// While set, the page stream models the Feedbin `since` filter: one page
  /// with the entries whose `createdAt` is after `since`, newest first.
  /// `entryPagesResponse` is then ignored.
  var serverEntries: [FeedbinEntry]?
  /// Thrown by the page stream after it yields every configured page, as a
  /// failed request for the next page.
  var entryPagesError: Error?
  var verifyResult: Result<Bool, any Error> = .success(true)
  /// The answer to an extract URL that `extractedContentResults` does not name.
  var defaultExtractedContentResult: Result<String, ExtractedContentFailure> = .failure(.noContent)
  var extractedContentResults: [String: Result<String, ExtractedContentFailure>] = [:]

  // MARK: Configurable errors (non-nil → thrown instead of returning)

  var subscriptionsError: Error?
  var iconsError: Error?
  /// Thrown by `fetchUnreadEntryIDs()` after any gate wait.
  var unreadIDsError: Error?
  /// Thrown after the call enters `deleteUnreadEntriesCallLog`, so the log
  /// also holds the batch of a failed push.
  var deleteUnreadEntriesError: Error?
  /// Thrown after the call enters `createUnreadEntriesCallLog`.
  var createUnreadEntriesError: Error?
  /// IDs that a push sends but Feedbin leaves out of its answer.
  var unappliedIDs: Set<Int> = []

  // MARK: Gates

  /// While set, `fetchUnreadEntryIDs()` waits until the gate opens.
  private var unreadIDsGate: AsyncGate?
  private var subscriptionsGate: AsyncGate?
  /// While set, `verifyCredentials()` waits until the gate opens.
  private var verifyGate: AsyncGate?
  /// While set, `deleteUnreadEntries` logs the call and then waits until the
  /// gate opens.
  private var deleteUnreadEntriesGate: AsyncGate?
  /// While set, `createUnreadEntries` logs the call and then waits until the
  /// gate opens.
  private var createUnreadEntriesGate: AsyncGate?
  /// While set, the page stream bumps `fetchEntryPagesCallCount` and then waits
  /// until the gate opens before it yields a page.
  private var entryPagesGate: AsyncGate?
  /// While set, the page stream waits until the gate opens before it yields
  /// each page after the first, so the stream stays open after the first page.
  private var laterEntryPagesGate: AsyncGate?
  /// While a URL has a gate, its extract request logs the call and then waits
  /// until the gate opens. A request that is cancelled before the gate opens
  /// throws `.cancelled`.
  private var extractedContentGates: [String: AsyncGate] = [:]
  /// While set, each extract request after the first `count` calls logs the
  /// call and then waits until the gate opens. A gate for its URL replaces this
  /// gate. Both gates have the same cancellation rule.
  private var laterExtractedContentCallsGate: (count: Int, gate: AsyncGate)?

  // MARK: Call logs

  /// Each entry is the ID batch passed to one `deleteUnreadEntries` call.
  var deleteUnreadEntriesCallLog: [[Int]] = []
  /// Each entry is the ID batch passed to one `createUnreadEntries` call.
  var createUnreadEntriesCallLog: [[Int]] = []
  /// Recorded URLs `fetchExtractedContent(from:)` was called with.
  var extractedContentCallLog: [String] = []
  /// How many times the page stream was entered. The stream bumps it in the
  /// actor hop that reads its configuration, before it yields a page, so a
  /// race-guard test gates on it.
  var fetchEntryPagesCallCount: Int = 0
  /// Each `since` that the page stream was entered with.
  var fetchEntryPagesSinceLog: [Date?] = []
  /// Bumped when `fetchUnreadEntryIDs()` is entered, before any gate wait.
  var unreadIDsCallCount: Int = 0
  /// Bumped when `fetchSubscriptions()` is entered: the first request of a
  /// sync.
  var fetchSubscriptionsCallCount: Int = 0
  /// Bumped when `verifyCredentials()` is entered, before any gate wait.
  var verifyCallCount: Int = 0
  /// The value of `fetchEntryPagesCallCount` at each `fetchIcons()` call.
  var entryPagesCallCountAtIconsRequest: [Int] = []

  // MARK: - FeedbinClientProtocol

  func fetchSubscriptions() async throws -> [FeedbinSubscription] {
    fetchSubscriptionsCallCount += 1
    if let subscriptionsGate { await subscriptionsGate.wait() }
    if let error = subscriptionsError { throw error }
    return subscriptionsResponse
  }

  func fetchIcons() async throws -> [FeedbinIcon] {
    entryPagesCallCountAtIconsRequest.append(fetchEntryPagesCallCount)
    if let error = iconsError { throw error }
    return iconsResponse
  }

  func fetchUnreadEntryIDs() async throws -> [Int] {
    unreadIDsCallCount += 1
    if let unreadIDsGate { await unreadIDsGate.wait() }
    if let unreadIDsError { throw unreadIDsError }
    return unreadIDsResponse
  }

  func deleteUnreadEntries(_ ids: [Int]) async throws -> [Int] {
    deleteUnreadEntriesCallLog.append(ids)
    if let deleteUnreadEntriesGate { await deleteUnreadEntriesGate.wait() }
    if let deleteUnreadEntriesError { throw deleteUnreadEntriesError }
    return ids.filter { !unappliedIDs.contains($0) }
  }

  func createUnreadEntries(_ ids: [Int]) async throws -> [Int] {
    createUnreadEntriesCallLog.append(ids)
    if let createUnreadEntriesGate { await createUnreadEntriesGate.wait() }
    if let createUnreadEntriesError { throw createUnreadEntriesError }
    return ids.filter { !unappliedIDs.contains($0) }
  }

  func verifyCredentials() async throws -> Bool {
    verifyCallCount += 1
    if let verifyGate { await verifyGate.wait() }
    return try verifyResult.get()
  }

  func fetchExtractedContent(from extractedContentURL: String) async throws(ExtractedContentFailure) -> String {
    let callIndex = extractedContentCallLog.count
    extractedContentCallLog.append(extractedContentURL)
    let laterCallsGate = laterExtractedContentCallsGate.flatMap { callIndex >= $0.count ? $0.gate : nil }
    if let gate = extractedContentGates[extractedContentURL] ?? laterCallsGate {
      await gate.wait()
      if Task.isCancelled { throw .cancelled }
    }
    return try (extractedContentResults[extractedContentURL] ?? defaultExtractedContentResult).get()
  }

  nonisolated func fetchAllEntryPages(since: Date?) -> AsyncThrowingStream<FeedbinEntriesPage, Error> {
    // As in the live stream, a cancelled caller requests no page.
    guard !Task.isCancelled else { return AsyncThrowingStream { $0.finish() } }
    // One snapshot of the configuration, taken in a single hop, so the stream's
    // task holds no actor across a page yield and never captures `self`
    // (`STACK.md § 7`).
    let snapshotTask = Task { await self.snapshotEntryPagesState(since: since) }
    return AsyncThrowingStream { continuation in
      let task = Task {
        let snapshot = await snapshotTask.value
        if let gate = snapshot.gate { await gate.wait() }
        for (index, page) in snapshot.pages.enumerated() {
          if Task.isCancelled { break }
          if index > 0, let laterGate = snapshot.laterGate { await laterGate.wait() }
          continuation.yield(page)
        }
        continuation.finish(throwing: snapshot.error)
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  // MARK: - Configuration setters (actor-isolated mutators)

  func setSubscriptionsResponse(_ value: [FeedbinSubscription]) { subscriptionsResponse = value }
  func setUnreadIDsResponse(_ value: [Int]) { unreadIDsResponse = value }
  func setEntryPagesResponse(_ value: [FeedbinEntriesPage]) { entryPagesResponse = value }
  func setServerEntries(_ value: [FeedbinEntry]?) { serverEntries = value }
  func setEntryPagesError(_ value: Error?) { entryPagesError = value }
  func setSubscriptionsError(_ value: Error?) { subscriptionsError = value }
  func setIconsResponse(_ value: [FeedbinIcon]) { iconsResponse = value }
  func setIconsError(_ value: Error?) { iconsError = value }
  func setUnreadIDsError(_ value: Error?) { unreadIDsError = value }
  func holdUnreadIDs(until gate: AsyncGate) { unreadIDsGate = gate }
  func holdSubscriptions(until gate: AsyncGate) { subscriptionsGate = gate }
  func setVerifyResult(_ value: Result<Bool, any Error>) { verifyResult = value }
  func holdVerification(until gate: AsyncGate) { verifyGate = gate }
  func setDeleteUnreadEntriesError(_ value: Error?) { deleteUnreadEntriesError = value }
  func holdDeleteUnreadEntries(until gate: AsyncGate) { deleteUnreadEntriesGate = gate }
  func setCreateUnreadEntriesError(_ value: Error?) { createUnreadEntriesError = value }
  func holdCreateUnreadEntries(until gate: AsyncGate) { createUnreadEntriesGate = gate }
  func setUnappliedIDs(_ value: Set<Int>) { unappliedIDs = value }
  func holdEntryPages(until gate: AsyncGate) { entryPagesGate = gate }
  func holdLaterEntryPages(until gate: AsyncGate) { laterEntryPagesGate = gate }
  func setDefaultExtractedContentResult(_ value: Result<String, ExtractedContentFailure>) {
    defaultExtractedContentResult = value
  }
  func setExtractedContentResult(_ value: Result<String, ExtractedContentFailure>, for url: String) {
    extractedContentResults[url] = value
  }
  func holdExtractedContent(for url: String, until gate: AsyncGate?) { extractedContentGates[url] = gate }
  func holdExtractedContentCalls(after count: Int, until gate: AsyncGate) {
    laterExtractedContentCallsGate = (count, gate)
  }

  // MARK: - Internal

  /// Read the snapshot and bump the call counter in one actor hop, so a moved
  /// counter means that the stream has read its configuration, gates included.
  /// The engine's own flag is no such signal: it flips before any client call.
  private func snapshotEntryPagesState(since: Date?) -> (
    pages: [FeedbinEntriesPage], gate: AsyncGate?, laterGate: AsyncGate?, error: Error?
  ) {
    fetchEntryPagesCallCount += 1
    fetchEntryPagesSinceLog.append(since)
    let pages =
      serverEntries.map { entries in
        let created = entries.filter { entry in since.map { entry.createdAt > $0 } ?? true }
        return [FeedbinFixtures.entriesPage(created.sorted { $0.createdAt > $1.createdAt })]
      } ?? entryPagesResponse
    return (pages, entryPagesGate, laterEntryPagesGate, entryPagesError)
  }
}

// MARK: - Stored read-state queues

/// The IDs that `SyncEngine` stores under `key`.
nonisolated func storedIDs(_ key: String, in defaults: UserDefaults) -> Set<Int> {
  Set(defaults.array(forKey: key) as? [Int] ?? [])
}

/// Reads the stored queues from a `waitUntil` condition, which cannot capture
/// a `UserDefaults`.
@MainActor
final class StoredReadQueues {
  private let defaults: UserDefaults

  init(_ defaults: UserDefaults) {
    self.defaults = defaults
  }

  var read: Set<Int> { storedIDs(pendingReadIDsUserDefaultsKey, in: defaults) }
  var unread: Set<Int> { storedIDs(pendingUnreadIDsUserDefaultsKey, in: defaults) }
}

// MARK: - Read-push timer

/// The read-push timer of a test engine. Each sleep records its delay and
/// waits until `fire()`. A sleep whose task was cancelled throws after that.
actor ManualSleep {
  private(set) var delays: [Duration] = []
  private var gate = AsyncGate()

  func sleep(_ duration: Duration) async throws {
    delays.append(duration)
    let gate = gate
    await gate.wait()
    try Task.checkCancellation()
  }

  func fire() {
    gate.open()
    gate = AsyncGate()
  }
}

// MARK: - Shared Feedbin account

/// The unread list of one Feedbin account that several clients share, as two
/// devices share one account.
actor FakeFeedbinAccount {
  private(set) var unreadIDs: Set<Int>

  init(unreadIDs: Set<Int>) {
    self.unreadIDs = unreadIDs
  }

  func markRead(_ ids: [Int]) -> [Int] {
    unreadIDs.subtract(ids)
    return ids
  }

  func markUnread(_ ids: [Int]) -> [Int] {
    unreadIDs.formUnion(ids)
    return ids
  }
}

/// A client of one device on a `FakeFeedbinAccount`. It serves only the
/// read-state calls; the other calls return no data.
actor SharedAccountFeedbinClient: FeedbinClientProtocol {
  private let account: FakeFeedbinAccount

  init(account: FakeFeedbinAccount) {
    self.account = account
  }

  func fetchSubscriptions() async throws -> [FeedbinSubscription] { [] }
  func fetchIcons() async throws -> [FeedbinIcon] { [] }
  func fetchUnreadEntryIDs() async throws -> [Int] { Array(await account.unreadIDs) }
  func deleteUnreadEntries(_ ids: [Int]) async throws -> [Int] { await account.markRead(ids) }
  func createUnreadEntries(_ ids: [Int]) async throws -> [Int] { await account.markUnread(ids) }
  func verifyCredentials() async throws -> Bool { true }

  func fetchExtractedContent(from extractedContentURL: String) async throws(ExtractedContentFailure) -> String {
    throw .noContent
  }

  nonisolated func fetchAllEntryPages(since: Date?) -> AsyncThrowingStream<FeedbinEntriesPage, Error> {
    AsyncThrowingStream { $0.finish() }
  }
}

// MARK: - Test-only DataWriter introspection

extension DataWriter {
  /// Count the entry rows in the in-memory store, so a test asserts the engine
  /// persisted entries without crossing actor boundaries by hand.
  func entryCount() throws -> Int {
    try modelContext.fetchCount(FetchDescriptor<Entry>())
  }

  func entryModelIDs() throws -> Set<PersistentIdentifier> {
    Set(try modelContext.fetch(FetchDescriptor<Entry>()).map(\.persistentModelID))
  }

  func feedCount() throws -> Int {
    try modelContext.fetchCount(FetchDescriptor<Feed>())
  }

  func taxonomyCount() throws -> (folders: Int, categories: Int) {
    (
      try modelContext.fetchCount(FetchDescriptor<Folder>()),
      try modelContext.fetchCount(FetchDescriptor<Feeder.Category>())
    )
  }
}
