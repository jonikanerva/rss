import Foundation
import Synchronization
import Testing

@testable import Feeder

// MARK: - SyncEngine integration tests
//
// These tests exercise the engine's orchestration — its state machine, error
// handling, and race guard — against a fake client. The HTTP, JSON and
// Link-header layer is a different test scope. Only the answers of a read push
// (7f) also run through the real client over a fake transport.

@MainActor
@Suite("SyncEngine")
struct SyncEngineTests {
  // MARK: - Per-test isolation

  /// Per-test isolated `UserDefaults`, so this suite's keys never touch the
  /// standard domain and cannot race a sibling suite that asserts on them.
  /// `.serialized` would not help: it orders tests within one suite only.
  private let isolatedDefaults: IsolatedDefaults
  var defaults: UserDefaults { isolatedDefaults.defaults }
  /// The read-push timer of the test's engines. It fires only on request.
  private let timer = ManualSleep()

  init() throws {
    isolatedDefaults = try IsolatedDefaults("SyncEngine")
  }

  // MARK: - Builders

  /// Build a configured engine over an in-memory writer with the fake client
  /// attached. Its stored keys live in the per-test suite, never the standard
  /// domain.
  ///
  /// It deliberately does not bootstrap the writer: this suite covers sync
  /// orchestration, and the entry-persisting path needs feed rows, not the
  /// seeded taxonomy.
  func makeEngine(with client: FakeFeedbinClient) async throws -> (SyncEngine, DataWriter) {
    let writer = try await DataWriterTestSupport.makeWriter()
    return (makeEngine(writer: writer, client: client), writer)
  }

  /// An engine on this test's `UserDefaults` suite. Without a client it cannot
  /// reach Feedbin, as in an offline launch.
  func makeEngine(
    writer: DataWriter, client: (any FeedbinClientProtocol)? = nil, defaults: UserDefaults? = nil
  ) -> SyncEngine {
    // The attached fake replaces the client of the signed-in account.
    let timer = timer
    let engine = SyncEngine(
      defaults: defaults ?? self.defaults, credentialStore: MemoryFeedbinCredentialStore(),
      account: .signedIn(username: "reader@example.com"), sleep: { try await timer.sleep($0) })
    engine.attachWriter(writer)
    if let client { engine.attachClient(client) }
    return engine
  }

  /// Store unread entries with the given IDs in one feed.
  func seedUnreadEntries(_ ids: [Int], in writer: DataWriter) async throws {
    try await writer.syncFeeds([try FeedbinFixtures.subscription(id: 1, feedId: 100)])
    let entries = try ids.map { try FeedbinFixtures.entry(id: $0, feedId: 100) }
    _ = try await writer.persistEntries(entries, unreadIDs: Set(ids))
  }

  func isRead(_ id: Int, in writer: DataWriter) async throws -> Bool? {
    try await writer.fetchEntrySnapshot(feedbinEntryID: id)?.isRead
  }

  // MARK: - 1. Happy path

  @Test
  func successSyncFetchesAndPersistsEntries() async throws {
    let client = FakeFeedbinClient()
    let subscription = try FeedbinFixtures.subscription(id: 1, feedId: 100)
    let entries = [
      try FeedbinFixtures.entry(id: 1001, feedId: 100),
      try FeedbinFixtures.entry(id: 1002, feedId: 100, title: "Second"),
    ]
    await client.setSubscriptionsResponse([subscription])
    await client.setEntryPagesResponse([FeedbinFixtures.entriesPage(entries)])
    await client.setUnreadIDsResponse(entries.map(\.id))

    let (engine, writer) = try await makeEngine(with: client)

    await engine.sync()

    let storedCount = try await writer.entryCount()
    #expect(storedCount == 2)
    #expect(engine.isSyncing == false)
    #expect(engine.lastSyncDate != nil)
    #expect(engine.lastError == nil)
    #expect(engine.lastSyncChangedEntryCount == 2)
  }

  // MARK: - 2. Auth-error path resets isSyncing

  @Test
  func authErrorResetsSyncingFlag() async throws {
    let client = FakeFeedbinClient()
    await client.setSubscriptionsError(FeedbinError.unauthorized)

    let (engine, _) = try await makeEngine(with: client)

    await engine.sync()

    #expect(engine.isSyncing == false)
    #expect(engine.lastError != nil)
    #expect(engine.lastSyncChangedEntryCount == 0)
  }

  // MARK: - 3. Race guard: refetchHistory bows out while sync is in-flight

  /// A cancelled sync still commits the read state that Feedbin returned. The
  /// update gets a refresh signal, although the sync reports no changed
  /// entries. A cancel during the unread-IDs request requests no page.
  @Test(arguments: [true, false])
  func cancelledSyncSignalsItsCommittedReadStateFlips(holdsUnreadIDs: Bool) async throws {
    let client = FakeFeedbinClient()
    await client.setSubscriptionsResponse([try FeedbinFixtures.subscription(id: 1, feedId: 100)])
    await client.setEntryPagesResponse([FeedbinFixtures.entriesPage([try FeedbinFixtures.entry(id: 3, feedId: 100)])])
    await client.setUnreadIDsResponse([1])
    let gate = AsyncGate()
    defer { gate.open() }
    if holdsUnreadIDs {
      await client.holdUnreadIDs(until: gate)
    } else {
      await client.holdEntryPages(until: gate)
    }
    let (engine, writer) = try await makeEngine(with: client)
    try await seedUnreadEntries([1, 2], in: writer)
    let sync = Task { await engine.sync() }
    try await waitUntil("the sync reaches the held request") {
      if holdsUnreadIDs { return await client.unreadIDsCallCount == 1 }
      return await client.fetchEntryPagesCallCount == 1
    }
    let baseline = engine.lastPersistedPageVersion

    sync.cancel()
    gate.open()
    await sync.value

    #expect(try await isRead(2, in: writer) == true)
    #expect(engine.lastSyncChangedEntryCount == 0)
    #expect(engine.lastPersistedPageVersion > baseline)
    #expect(await client.fetchEntryPagesCallCount == (holdsUnreadIDs ? 0 : 1))
    #expect(try await isRead(3, in: writer) == nil)
    #expect(engine.entryCoverageCursor == nil)
  }

  @Test
  func refetchHistoryGuardedFromOverlappingPrimary() async throws {
    let client = FakeFeedbinClient()
    let subscription = try FeedbinFixtures.subscription()
    let entries = [try FeedbinFixtures.entry()]
    await client.setSubscriptionsResponse([subscription])
    await client.setEntryPagesResponse([FeedbinFixtures.entriesPage(entries)])
    await client.setUnreadIDsResponse([])
    // Hold the entry-page stream open for the race-guard window. The gate sits
    // between the call-count bump and the first page yield, so once the counter
    // moves the stream has started and stays open until the gate opens.
    let pageGate = AsyncGate()
    defer { pageGate.open() }
    await client.holdEntryPages(until: pageGate)

    let (engine, _) = try await makeEngine(with: client)

    let syncHandle = Task { await engine.sync() }

    // Gate on the client call counter, not the engine flag: that flag turns true
    // long before the stream is entered.
    try await waitUntil("fetchEntryPagesCallCount >= 1") {
      await client.fetchEntryPagesCallCount >= 1
    }

    engine.refetchHistory()

    // Let the backfill task run to completion. It must observe the in-flight
    // sync and bail out without touching the client, and the guarded path does
    // no I/O.
    try await Task.sleep(for: .milliseconds(50))

    // Release the primary sync and wait for it to finish.
    pageGate.open()
    await syncHandle.value

    let pagesAfter = await client.fetchEntryPagesCallCount
    #expect(pagesAfter == 1, "refetchHistory must not start a second entry-page fetch while sync() is running")
    #expect(engine.isSyncing == false)
  }

  // MARK: - 4. Mid-flight page bumps drive the live-refresh signal

  /// The article list refreshes mid-sync from `lastPersistedPageVersion`.
  /// Without a per-page bump it would update only on the terminal edge, and
  /// entries from earlier pages would stay hidden until the sync ended. The
  /// counter must advance once per persisted page.
  @Test
  func lastPersistedPageVersionBumpsPerPage() async throws {
    let client = FakeFeedbinClient()
    let subscription = try FeedbinFixtures.subscription(id: 1, feedId: 100)
    let pages = [
      FeedbinFixtures.entriesPage([try FeedbinFixtures.entry(id: 2001)]),
      FeedbinFixtures.entriesPage([try FeedbinFixtures.entry(id: 2002, title: "Page 2")]),
      FeedbinFixtures.entriesPage([try FeedbinFixtures.entry(id: 2003, title: "Page 3")]),
    ]
    await client.setSubscriptionsResponse([subscription])
    await client.setEntryPagesResponse(pages)
    await client.setUnreadIDsResponse([2001, 2002, 2003])

    let (engine, _) = try await makeEngine(with: client)
    let baseline = engine.lastPersistedPageVersion

    await engine.sync()

    let bumps = engine.lastPersistedPageVersion - baseline
    #expect(bumps == pages.count, "Expected one bump per persisted page; got \(bumps)")
    #expect(engine.isSyncing == false)
  }

  // MARK: - 5. Queued read IDs are flushed during sync

  @Test
  func markReadFlushesIDsOnSync() async throws {
    let client = FakeFeedbinClient()
    let subscription = try FeedbinFixtures.subscription()
    await client.setSubscriptionsResponse([subscription])
    await client.setEntryPagesResponse([FeedbinFixtures.entriesPage([])])
    await client.setUnreadIDsResponse([])

    let (engine, _) = try await makeEngine(with: client)

    let queuedIDs: Set<Int> = [1, 2, 3]
    engine.queueReadIDs(queuedIDs)

    await engine.sync()

    let calls = await client.deleteUnreadEntriesCallLog
    #expect(calls.count == 1, "Expected a single delete-unread batch flush")
    // The order inside a batch comes from the set's array conversion, so assert
    // by set equality and stay stable across Swift releases.
    #expect(Set(calls.first ?? []) == queuedIDs)
  }

  // MARK: - 6. Fetch total (B) is live mid-stream

  /// The fetch total must update in real time: the engine sets it un-throttled
  /// from each page's record count the instant that page lands, and only the
  /// numerator is throttled. This pins the behaviour, so a refactor cannot
  /// silently defer the total to the terminal edge.
  ///
  /// The fake holds the second page, so the assertion window sees the total
  /// while the sync is still running.
  @Test
  func fetchTotalIsLiveWhileStreamOpen() async throws {
    let client = FakeFeedbinClient()
    let subscription = try FeedbinFixtures.subscription(id: 1, feedId: 100)
    // The record-count header is the query total and is the same on every page,
    // so both pages carry it even though each yields one row.
    let pages = [
      FeedbinFixtures.entriesPage([try FeedbinFixtures.entry(id: 5001)], totalCount: 1000),
      FeedbinFixtures.entriesPage(
        [try FeedbinFixtures.entry(id: 5002, title: "Page 2")], totalCount: 1000),
    ]
    await client.setSubscriptionsResponse([subscription])
    await client.setEntryPagesResponse(pages)
    await client.setUnreadIDsResponse([5001, 5002])
    let laterPageGate = AsyncGate()
    defer { laterPageGate.open() }
    await client.holdLaterEntryPages(until: laterPageGate)

    let (engine, _) = try await makeEngine(with: client)

    let syncHandle = Task { await engine.sync() }

    // Poll the engine until the total lands from the first page. The gate keeps
    // the stream open until the asserts below have run.
    try await waitUntil("the first page total lands") { await engine.totalToFetch != 0 }

    #expect(engine.totalToFetch == 1000, "totalToFetch (B) must be live from page 1's record-count total")
    #expect(
      engine.isSyncing == true,
      "sync must still be in-flight while the gate holds the second page")

    laterPageGate.open()
    await syncHandle.value
    #expect(engine.isSyncing == false)
  }

  // MARK: - 7. Read queue across quit, failed pushes, and syncs

  @Test
  func failedPushKeepsQueuedReadReadWithoutBanner() async throws {
    let client = FakeFeedbinClient()
    await client.setUnreadIDsResponse([1, 2])
    await client.setDeleteUnreadEntriesError(URLError(.notConnectedToInternet))
    let (engine, writer) = try await makeEngine(with: client)
    try await seedUnreadEntries([1, 2], in: writer)
    engine.queueReadIDs([1])
    try await writer.markEntriesRead(feedbinEntryIDs: [1])

    await engine.sync()

    #expect(try await isRead(1, in: writer) == true)
    #expect(try await isRead(2, in: writer) == false)
    #expect(engine.lastError == nil)
    await client.setDeleteUnreadEntriesError(nil)
    await engine.pushPendingReads()
    #expect(await client.deleteUnreadEntriesCallLog == [[1], [1]])
  }

  @Test
  func readQueuedDuringPushSurvivesPushSuccess() async throws {
    let client = FakeFeedbinClient()
    let gate = AsyncGate()
    defer { gate.open() }
    await client.holdDeleteUnreadEntries(until: gate)
    let (engine, _) = try await makeEngine(with: client)
    engine.queueReadIDs([1])
    let push = Task { await engine.pushPendingReads() }
    try await waitUntil("the push reaches the client") { await client.deleteUnreadEntriesCallLog.count == 1 }

    engine.queueReadIDs([2])
    gate.open()
    await push.value
    await engine.pushPendingReads()

    #expect(await client.deleteUnreadEntriesCallLog == [[1], [2]])
  }

  /// A push during a sync is sent at once. The sync pulled its unread list
  /// before the push, so the read stays queued until the sync applies that
  /// list, and the apply keeps the entry read.
  @Test
  func pushDuringASyncRetiresTheReadAfterTheApply() async throws {
    let client = FakeFeedbinClient()
    await client.setUnreadIDsResponse([7])
    await client.setEntryPagesResponse([FeedbinFixtures.entriesPage([])])
    let gate = AsyncGate()
    defer { gate.open() }
    await client.holdEntryPages(until: gate)
    let (engine, writer) = try await makeEngine(with: client)
    try await seedUnreadEntries([7], in: writer)
    let firstSync = Task { await engine.sync() }
    try await waitUntil("the sync reaches the entry pages") { await client.fetchEntryPagesCallCount == 1 }
    engine.queueReadIDs([7])
    try await writer.markEntriesRead(feedbinEntryIDs: [7])

    await engine.pushPendingReads()
    #expect(await client.deleteUnreadEntriesCallLog == [[7]])
    #expect(queuedReadIDs == [7])
    gate.open()
    await firstSync.value

    #expect(try await isRead(7, in: writer) == true)
    #expect(queuedReadIDs.isEmpty)
  }

  @Test
  func inertClientKeepsTheQueue() async throws {
    let writer = try await DataWriterTestSupport.makeWriter()
    let engine = makeEngine(writer: writer, client: InertFeedbinClient())
    engine.queueReadIDs([1])

    await engine.pushPendingReads()

    let client = FakeFeedbinClient()
    engine.attachClient(client)
    await engine.pushPendingReads()
    #expect(await client.deleteUnreadEntriesCallLog == [[1]])
  }

  // MARK: - 7a. Unread queue

  @Test
  func queuedUnreadIDStaysUnreadThroughSyncAndPushesAsUnread() async throws {
    let client = FakeFeedbinClient()
    await client.setUnreadIDsResponse([])
    let (engine, writer) = try await makeEngine(with: client)
    try await seedUnreadEntries([1, 2], in: writer)
    try await writer.markEntriesRead(feedbinEntryIDs: [1, 2])
    await client.setCreateUnreadEntriesError(URLError(.notConnectedToInternet))
    engine.queueUnreadIDs([1])

    await engine.sync()

    #expect(try await isRead(1, in: writer) == false)
    #expect(try await isRead(2, in: writer) == true)
    #expect(engine.lastError == nil)
    await client.setCreateUnreadEntriesError(nil)
    await engine.pushPendingReads()
    #expect(await client.createUnreadEntriesCallLog == [[1], [1]])
    await engine.pushPendingReads()
    #expect(await client.createUnreadEntriesCallLog == [[1], [1]])
  }

  @Test
  func newestIntentRemovesTheIDFromTheOtherQueue() async throws {
    let client = FakeFeedbinClient()
    let (engine, _) = try await makeEngine(with: client)

    engine.queueReadIDs([1, 2])
    engine.queueUnreadIDs([1])
    await engine.pushPendingReads()
    #expect(await client.deleteUnreadEntriesCallLog == [[2]])
    #expect(await client.createUnreadEntriesCallLog == [[1]])

    engine.queueUnreadIDs([3])
    engine.queueReadIDs([3])
    await engine.pushPendingReads()
    #expect(await client.deleteUnreadEntriesCallLog == [[2], [3]])
    #expect(await client.createUnreadEntriesCallLog == [[1]])
  }

  /// A read after an unread of the same article is a new intent.
  @Test
  func readAfterAnUnreadIsANewIntent() async throws {
    let client = FakeFeedbinClient()
    let (engine, _) = try await makeEngine(with: client)
    engine.queueReadIDs([1])
    engine.queueUnreadIDs([1])

    engine.queueReadIDs([1])
    await engine.pushPendingReads()

    #expect(await client.deleteUnreadEntriesCallLog == [[1]])
    #expect(await client.createUnreadEntriesCallLog.isEmpty)
  }

  @Test
  func launchAppliesQueuedUnreads() async throws {
    let writer = try await DataWriterTestSupport.makeWriter()
    try await seedUnreadEntries([1, 2], in: writer)
    try await writer.markEntriesRead(feedbinEntryIDs: [1, 2])
    makeEngine(writer: writer).queueUnreadIDs([1])

    await makeEngine(writer: writer).applyQueuedReads()

    #expect(try await isRead(1, in: writer) == false)
    #expect(try await isRead(2, in: writer) == true)
  }

  // MARK: - 7c. Push timer and retirement

  private var queuedUnreadIDs: Set<Int> {
    Set(defaults.array(forKey: pendingUnreadIDsUserDefaultsKey) as? [Int] ?? [])
  }

  /// The intent is in `UserDefaults` before any push, so another engine on
  /// the same suite, as after a relaunch, pushes it.
  @Test
  func acceptedIntentIsStoredBeforeAnyPush() async throws {
    let client = FakeFeedbinClient()
    let (engine, writer) = try await makeEngine(with: client)

    engine.queueReadIDs([1])
    engine.queueUnreadIDs([2])
    #expect(await client.deleteUnreadEntriesCallLog.isEmpty)

    let relaunched = makeEngine(writer: writer, client: client)
    await relaunched.pushPendingReads()
    #expect(await client.deleteUnreadEntriesCallLog == [[1]])
    #expect(await client.createUnreadEntriesCallLog == [[2]])
  }

  /// One timer covers every intent until it fires: a later intent does not
  /// move the deadline.
  @Test
  func queuedIntentsPushOnceTheDelayEnds() async throws {
    let client = FakeFeedbinClient()
    let (engine, _) = try await makeEngine(with: client)

    engine.queueReadIDs([1])
    engine.queueUnreadIDs([2])
    engine.queueReadIDs([3])
    let timer = timer
    try await waitUntil("the timer waits") { await timer.delays.count == 1 }
    #expect(await client.deleteUnreadEntriesCallLog.isEmpty)
    await timer.fire()
    let queues = StoredReadQueues(defaults)
    try await waitUntil("the push retires both queues") {
      let (read, unread) = await (queues.read, queues.unread)
      return read.isEmpty && unread.isEmpty
    }

    #expect(await timer.delays == [.seconds(5)])
    #expect(await client.deleteUnreadEntriesCallLog.map(Set.init) == [[1, 3]])
    #expect(await client.createUnreadEntriesCallLog == [[2]])
  }

  /// An intent that the running push missed arms a new timer.
  @Test
  func intentDuringAPushArmsANewTimer() async throws {
    let client = FakeFeedbinClient()
    let gate = AsyncGate()
    defer { gate.open() }
    await client.holdDeleteUnreadEntries(until: gate)
    let (engine, _) = try await makeEngine(with: client)
    let (timer, queues) = (timer, StoredReadQueues(defaults))
    engine.queueReadIDs([1])
    try await waitUntil("the first timer waits") { await timer.delays.count == 1 }
    await timer.fire()
    try await waitUntil("the push reaches the client") { await client.deleteUnreadEntriesCallLog.count == 1 }

    engine.queueReadIDs([2])
    try await waitUntil("a second timer waits") { await timer.delays.count == 2 }
    gate.open()
    try await waitUntil("the first push retires its read") { await queues.read == [2] }
    await timer.fire()
    try await waitUntil("the second push retires its read") { await queues.read.isEmpty }

    #expect(await client.deleteUnreadEntriesCallLog == [[1], [2]])
  }

  /// Feedbin leaves out an ID that it did not apply. The applied IDs retire.
  /// A left-out unread ID leaves the queue, so no later push sends it again. A
  /// left-out read ID stays queued for the next push.
  @Test
  func answerThatLeavesOutAnIDDropsOnlyTheUnreadID() async throws {
    let client = FakeFeedbinClient()
    await client.setUnappliedIDs([2, 4])
    let (engine, _) = try await makeEngine(with: client)
    engine.queueUnreadIDs([1, 2])
    engine.queueReadIDs([3, 4])

    await engine.pushPendingReads()
    #expect(queuedUnreadIDs.isEmpty)
    #expect(queuedReadIDs == [4])
    await engine.pushPendingReads()

    #expect(await client.createUnreadEntriesCallLog.map(Set.init) == [[1, 2]])
    #expect(await client.deleteUnreadEntriesCallLog.map(Set.init) == [[3, 4], [4]])
  }

  /// The user marks the article read and unread again while its unread push
  /// runs, and Feedbin leaves the ID out. The intent changed after the push
  /// started, so the ID stays queued and the next push sends it again.
  @Test
  func leftOutUnreadIDWhoseIntentChangesDuringThePushStaysQueued() async throws {
    let client = FakeFeedbinClient()
    await client.setUnappliedIDs([1])
    let gate = AsyncGate()
    defer { gate.open() }
    await client.holdCreateUnreadEntries(until: gate)
    let (engine, _) = try await makeEngine(with: client)
    engine.queueUnreadIDs([1])
    let push = Task { await engine.pushPendingReads() }
    try await waitUntil("the push reaches the client") { await client.createUnreadEntriesCallLog.count == 1 }

    engine.queueReadIDs([1])
    engine.queueUnreadIDs([1])
    gate.open()
    await push.value

    #expect(queuedUnreadIDs == [1])
  }

  /// The user marks the article unread and read again while its read push
  /// runs. The intent changed after the push started, so the ID stays queued
  /// and the next push sends it again.
  @Test
  func intentThatChangesDuringThePushStaysQueued() async throws {
    let client = FakeFeedbinClient()
    let gate = AsyncGate()
    defer { gate.open() }
    await client.holdDeleteUnreadEntries(until: gate)
    let (engine, _) = try await makeEngine(with: client)
    engine.queueReadIDs([1])
    let push = Task { await engine.pushPendingReads() }
    try await waitUntil("the push reaches the client") { await client.deleteUnreadEntriesCallLog.count == 1 }

    engine.queueUnreadIDs([1])
    engine.queueReadIDs([1])
    gate.open()
    await push.value
    #expect(queuedReadIDs == [1])
    await engine.pushPendingReads()

    #expect(await client.deleteUnreadEntriesCallLog == [[1], [1]])
    #expect(await client.createUnreadEntriesCallLog.isEmpty)
    #expect(queuedReadIDs.isEmpty)
  }

  /// A push retries every ID of a failed request, and the retry retires them.
  @Test
  func failedPushRetriesAndThenRetires() async throws {
    let client = FakeFeedbinClient()
    await client.setCreateUnreadEntriesError(URLError(.timedOut))
    let (engine, _) = try await makeEngine(with: client)
    engine.queueUnreadIDs([1])

    await engine.pushPendingReads()
    #expect(queuedUnreadIDs == [1])
    await client.setCreateUnreadEntriesError(nil)
    await engine.pushPendingReads()

    #expect(queuedUnreadIDs.isEmpty)
    #expect(await client.createUnreadEntriesCallLog == [[1], [1]])
  }

  /// A push that starts while another push runs waits for it. Two requests at
  /// once would share the intent-change record of one request.
  @Test
  func overlappingPushesRunOneAfterTheOther() async throws {
    let client = FakeFeedbinClient()
    let gate = AsyncGate()
    defer { gate.open() }
    await client.holdDeleteUnreadEntries(until: gate)
    let (engine, _) = try await makeEngine(with: client)
    engine.queueReadIDs([1])
    let first = Task { await engine.pushPendingReads() }
    try await waitUntil("the first push reaches the client") { await client.deleteUnreadEntriesCallLog.count == 1 }

    engine.queueReadIDs([2])
    let second = Task { await engine.pushPendingReads() }
    // Give a second push that does not wait the time to send its request.
    try await Task.sleep(for: .milliseconds(50))
    #expect(await client.deleteUnreadEntriesCallLog.count == 1)
    gate.open()
    await first.value
    await second.value

    #expect(await client.deleteUnreadEntriesCallLog == [[1], [2]])
    #expect(queuedReadIDs.isEmpty)
  }

  /// A push of more than one batch fails after the first batch. The applied
  /// IDs of the answered batch retire. A left-out read ID of that batch and the
  /// IDs of the failed batch stay queued.
  @Test
  func partlyFailedPushRetiresTheAppliedBatch() async throws {
    let client = FakeFeedbinClient()
    await client.setDeleteUnreadEntriesError(
      PartialReadStatePush(appliedIDs: [1, 2], answeredIDs: [1, 2, 3], cause: URLError(.networkConnectionLost)))
    let (engine, _) = try await makeEngine(with: client)
    engine.queueReadIDs([1, 2, 3, 4])

    await engine.pushPendingReads()

    #expect(queuedReadIDs == [3, 4])
  }

  /// An unread push of more than one batch fails after the first batch. The
  /// answered batch retires its applied IDs and drops its left-out IDs, also
  /// when Feedbin applied none of them. The IDs of the failed batch stay
  /// queued.
  @Test(arguments: [[1], []])
  func partlyFailedUnreadPushDropsOnlyTheLeftOutIDsOfTheAnsweredBatch(applied: [Int]) async throws {
    let client = FakeFeedbinClient()
    await client.setCreateUnreadEntriesError(
      PartialReadStatePush(appliedIDs: applied, answeredIDs: [1, 2], cause: URLError(.networkConnectionLost)))
    let (engine, _) = try await makeEngine(with: client)
    engine.queueUnreadIDs([1, 2, 3])

    await engine.pushPendingReads()

    #expect(queuedUnreadIDs == [3])
  }

  // MARK: - 7f. Read-push answers through the real client

  /// An engine whose real client sends each unread-entries request to
  /// `answer`: the request number, from 1, and the IDs of the batch give the
  /// HTTP status and the returned IDs, or `nil` for a lost connection.
  private func makeEngine(answering answer: @escaping UnreadEntriesTransport.Answer) async throws -> SyncEngine {
    let transport = UnreadEntriesTransport(answer: answer)
    let client = FeedbinClient(
      username: "reader@example.com", password: "fake-password", send: { try await transport.send($0) })
    return makeEngine(writer: try await DataWriterTestSupport.makeWriter(), client: client)
  }

  /// Feedbin answers a successful batch with HTTP 200, also when it applies no
  /// ID. The answered batch drops its left-out unread IDs.
  @Test
  func emptyHTTP200UnreadAnswerDropsTheBatch() async throws {
    let engine = try await makeEngine { _, _ in (200, []) }
    engine.queueUnreadIDs([1, 2])

    await engine.pushPendingReads()

    #expect(queuedUnreadIDs.isEmpty)
  }

  /// An answer with a status other than 200 does not show that Feedbin
  /// processed the batch, so every ID of the batch stays queued.
  @Test
  func unreadAnswerThatIsNotHTTP200KeepsTheBatchQueued() async throws {
    let engine = try await makeEngine { _, _ in (202, []) }
    engine.queueUnreadIDs([1, 2])

    await engine.pushPendingReads()

    #expect(queuedUnreadIDs == [1, 2])
  }

  /// The answer of the first batch lists an ID of the second batch, and the
  /// second batch fails. The first answer does not match the contract, so no
  /// ID leaves the queue.
  @Test
  func unreadAnswerWithAnIDOfAnotherBatchKeepsEveryIDQueued() async throws {
    let queued = Set(1...1001)
    let engine = try await makeEngine { request, batch in
      guard request == 1, let other = queued.subtracting(batch).first else { return nil }
      return (200, [other])
    }
    engine.queueUnreadIDs(queued)

    await engine.pushPendingReads()

    #expect(queuedUnreadIDs == queued)
  }

  /// The first batch gets a valid answer, and the answer of the second batch
  /// does not match the contract. The first batch takes effect; the IDs of the
  /// second batch stay queued.
  @Test(arguments: [(status: 202, foreignID: false), (status: 200, foreignID: true)])
  func nonConformingLaterAnswerKeepsOnlyItsBatchQueued(second: (status: Int, foreignID: Bool)) async throws {
    let queued = Set(1...1001)
    let firstBatch = Mutex<Set<Int>>([])
    let engine = try await makeEngine { request, batch in
      guard request == 2 else {
        firstBatch.withLock { $0 = Set(batch) }
        return (200, Array(batch.prefix(1)))
      }
      let foreign = queued.subtracting(batch).first.map { [$0] } ?? []
      return (second.status, second.foreignID ? foreign : [])
    }
    engine.queueUnreadIDs(queued)

    await engine.pushPendingReads()

    let answered = firstBatch.withLock { $0 }
    #expect(answered.count == 1000)
    #expect(queuedUnreadIDs == queued.subtracting(answered))
  }

  // MARK: - 7d. Read-state routine

  @Test
  func routinePushesBeforeItPulls() async throws {
    let client = FakeFeedbinClient()
    await client.setUnreadIDsResponse([2])
    let gate = AsyncGate()
    defer { gate.open() }
    await client.holdDeleteUnreadEntries(until: gate)
    let (engine, writer) = try await makeEngine(with: client)
    try await seedUnreadEntries([1, 2, 3], in: writer)
    engine.queueReadIDs([1])

    let routine = try #require(engine.refreshReadState())
    try await waitUntil("the push reaches the client") { await client.deleteUnreadEntriesCallLog.count == 1 }
    #expect(await client.unreadIDsCallCount == 0)
    gate.open()
    await routine.value

    #expect(await client.unreadIDsCallCount == 1)
    #expect(try await isRead(1, in: writer) == true)
    #expect(try await isRead(2, in: writer) == false)
    #expect(try await isRead(3, in: writer) == true)
    #expect(queuedReadIDs.isEmpty)
  }

  /// The push fails, so Feedbin still lists the read entry as unread. The
  /// queue keeps the read, and the pull does not undo it.
  @Test
  func routineWithAFailedPushKeepsTheQueueAndTheLocalRead() async throws {
    let client = FakeFeedbinClient()
    await client.setUnreadIDsResponse([1, 2])
    await client.setDeleteUnreadEntriesError(URLError(.notConnectedToInternet))
    let (engine, writer) = try await makeEngine(with: client)
    try await seedUnreadEntries([1, 2], in: writer)
    engine.queueReadIDs([1])
    try await writer.markEntriesRead(feedbinEntryIDs: [1])

    await engine.refreshReadState()?.value

    #expect(queuedReadIDs == [1])
    #expect(try await isRead(1, in: writer) == true)
    #expect(try await isRead(2, in: writer) == false)
    #expect(engine.lastError == nil)
  }

  @Test
  func routineWithAFailedPullChangesNoLocalState() async throws {
    let client = FakeFeedbinClient()
    await client.setUnreadIDsError(URLError(.notConnectedToInternet))
    let (engine, writer) = try await makeEngine(with: client)
    try await seedUnreadEntries([1, 2], in: writer)
    let version = engine.lastPersistedPageVersion

    await engine.refreshReadState()?.value

    #expect(try await isRead(1, in: writer) == false)
    #expect(try await isRead(2, in: writer) == false)
    #expect(engine.lastPersistedPageVersion == version)
    #expect(engine.lastError == nil)
  }

  /// A routine that changes rows sends the commit signal that refreshes the
  /// article list.
  @Test
  func routineThatFlipsRowsSignalsTheCommit() async throws {
    let client = FakeFeedbinClient()
    await client.setUnreadIDsResponse([2])
    let (engine, writer) = try await makeEngine(with: client)
    try await seedUnreadEntries([1, 2], in: writer)
    let version = engine.lastPersistedPageVersion

    await engine.refreshReadState()?.value

    #expect(try await isRead(1, in: writer) == true)
    #expect(engine.lastPersistedPageVersion == version + 1)
  }

  /// A window shows entry 1 as read, but no flush wrote it yet. The pull keeps
  /// its stored state, so its row stays in the Unread list.
  @Test
  func routineKeepsTheStoredStateOfAWindowRead() async throws {
    let client = FakeFeedbinClient()
    await client.setUnreadIDsResponse([2])
    let (engine, writer) = try await makeEngine(with: client)
    try await seedUnreadEntries([1, 2], in: writer)
    engine.recordPendingReads([1], forWindow: UUID())
    engine.queueReadIDs([1])

    await engine.refreshReadState()?.value

    #expect(try await isRead(1, in: writer) == false)
    #expect(queuedReadIDs.isEmpty)
  }

  /// A push that retires a read while the routine's pull runs: the pulled list
  /// predates the push and still lists the entry as unread. The read stays
  /// queued until the apply, so the apply keeps it read.
  @Test
  func pushDuringTheRoutinePullCannotUndoTheRead() async throws {
    let client = FakeFeedbinClient()
    await client.setUnreadIDsResponse([1, 2])
    let gate = AsyncGate()
    defer { gate.open() }
    await client.holdUnreadIDs(until: gate)
    let (engine, writer) = try await makeEngine(with: client)
    try await seedUnreadEntries([1, 2], in: writer)
    let routine = try #require(engine.refreshReadState())
    try await waitUntil("the pull reaches the client") { await client.unreadIDsCallCount == 1 }
    engine.queueReadIDs([1])
    try await writer.markEntriesRead(feedbinEntryIDs: [1])

    await engine.pushPendingReads()
    #expect(queuedReadIDs == [1])
    gate.open()
    await routine.value

    #expect(try await isRead(1, in: writer) == true)
    #expect(queuedReadIDs.isEmpty)
  }

  /// A cancelled routine applies nothing, also when its pull already ended.
  @Test
  func cancelledRoutineAppliesNothing() async throws {
    let client = FakeFeedbinClient()
    await client.setUnreadIDsResponse([])
    let gate = AsyncGate()
    defer { gate.open() }
    await client.holdUnreadIDs(until: gate)
    let (engine, writer) = try await makeEngine(with: client)
    try await seedUnreadEntries([1], in: writer)
    let routine = try #require(engine.refreshReadState())
    try await waitUntil("the pull reaches the client") { await client.unreadIDsCallCount == 1 }

    routine.cancel()
    gate.open()
    await routine.value

    #expect(try await isRead(1, in: writer) == false)
  }

  /// A call after a cancel does not join the cancelled routine, which applies
  /// nothing. The new routine pulls after the cancelled one ends, so two
  /// applies never interleave.
  @Test
  func callAfterACancelStartsANewRoutine() async throws {
    let client = FakeFeedbinClient()
    await client.setUnreadIDsResponse([2])
    let gate = AsyncGate()
    defer { gate.open() }
    await client.holdUnreadIDs(until: gate)
    let (engine, writer) = try await makeEngine(with: client)
    try await seedUnreadEntries([1, 2], in: writer)
    let cancelled = try #require(engine.refreshReadState())
    try await waitUntil("the pull reaches the client") { await client.unreadIDsCallCount == 1 }
    cancelled.cancel()

    let next = try #require(engine.refreshReadState())
    #expect(next != cancelled)
    try await waitUntil("the new routine waits for the cancelled routine") {
      await MainActor.run { engine.routinesWaitingForCancelledRoutine == 1 }
    }
    #expect(await client.unreadIDsCallCount == 1)
    gate.open()
    _ = try await BoundedTask { await next.value }.value("the new routine ends")

    #expect(await client.unreadIDsCallCount == 2)
    #expect(try await isRead(1, in: writer) == true)
    #expect(try await isRead(2, in: writer) == false)
  }

  /// The headless launch has no signed-in account and an inert client that
  /// pulls an empty unread list. The routine does not start, so the seeded
  /// entries stay unread.
  @Test
  func routineDoesNotStartWithoutASignedInAccount() async throws {
    let writer = try await DataWriterTestSupport.makeWriter()
    try await seedUnreadEntries([1, 2], in: writer)
    let engine = SyncEngine(defaults: defaults, credentialStore: MemoryFeedbinCredentialStore(), account: .unused)
    engine.attachWriter(writer)
    engine.attachClient(InertFeedbinClient())

    #expect(engine.refreshReadState() == nil)

    #expect(try await isRead(1, in: writer) == false)
    #expect(try await isRead(2, in: writer) == false)
  }

  /// A push during a pull retires its read only after the apply. The next
  /// push during the same pull must not send that read again: a second send
  /// would undo a later unread from another device.
  @Test
  func pushDuringAPullDoesNotSendADeferredReadAgain() async throws {
    let client = FakeFeedbinClient()
    let gate = AsyncGate()
    defer { gate.open() }
    await client.holdUnreadIDs(until: gate)
    let (engine, _) = try await makeEngine(with: client)
    let routine = try #require(engine.refreshReadState())
    try await waitUntil("the pull reaches the client") { await client.unreadIDsCallCount == 1 }
    engine.queueReadIDs([1])
    await engine.pushPendingReads()

    engine.queueReadIDs([2])
    await engine.pushPendingReads()
    gate.open()
    await routine.value

    #expect(await client.deleteUnreadEntriesCallLog == [[1], [2]])
    #expect(queuedReadIDs.isEmpty)
  }

  /// A push during a pull drops a left-out unread ID only after the apply, so
  /// the apply keeps the entry unread, and the next push during the same pull
  /// does not send the ID again. The pull after the drop decides the read state.
  @Test
  func pushDuringAPullDefersTheDropOfALeftOutUnreadID() async throws {
    let client = FakeFeedbinClient()
    await client.setUnappliedIDs([1])
    await client.setUnreadIDsResponse([])
    let gate = AsyncGate()
    defer { gate.open() }
    await client.holdUnreadIDs(until: gate)
    let (engine, writer) = try await makeEngine(with: client)
    try await seedUnreadEntries([1], in: writer)
    let routine = try #require(engine.refreshReadState())
    try await waitUntil("the pull reaches the client") { await client.unreadIDsCallCount == 1 }
    engine.queueUnreadIDs([1])

    await engine.pushPendingReads()
    #expect(queuedUnreadIDs == [1])
    await engine.pushPendingReads()
    gate.open()
    await routine.value

    #expect(await client.createUnreadEntriesCallLog == [[1]])
    #expect(queuedUnreadIDs.isEmpty)
    #expect(try await isRead(1, in: writer) == false)
    await engine.refreshReadState()?.value
    #expect(try await isRead(1, in: writer) == true)
  }

  /// A sync that starts during the routine waits for it, so two applies of
  /// different pulls do not interleave.
  @Test
  func syncWaitsForARunningRoutine() async throws {
    let client = FakeFeedbinClient()
    await client.setEntryPagesResponse([FeedbinFixtures.entriesPage([])])
    let gate = AsyncGate()
    defer { gate.open() }
    await client.holdUnreadIDs(until: gate)
    let (engine, _) = try await makeEngine(with: client)
    let routine = try #require(engine.refreshReadState())
    try await waitUntil("the pull reaches the client") { await client.unreadIDsCallCount == 1 }

    let sync = Task { await engine.sync() }
    try await waitUntil("the sync starts") { await engine.isSyncing }
    // Give a sync that does not wait the time to send its first request.
    try await Task.sleep(for: .milliseconds(50))
    #expect(await client.fetchSubscriptionsCallCount == 0)
    gate.open()
    await routine.value
    await sync.value

    #expect(await client.fetchSubscriptionsCallCount == 1)
  }

  /// A second call joins the running routine. A call during a sync starts no
  /// routine: the sync pushes and pulls by itself.
  @Test
  func routineJoinsARunningRoutineAndSkipsDuringASync() async throws {
    let client = FakeFeedbinClient()
    await client.setEntryPagesResponse([FeedbinFixtures.entriesPage([])])
    let gate = AsyncGate()
    let pagesGate = AsyncGate()
    defer {
      gate.open()
      pagesGate.open()
    }
    await client.holdUnreadIDs(until: gate)
    await client.holdEntryPages(until: pagesGate)
    let (engine, _) = try await makeEngine(with: client)

    let first = try #require(engine.refreshReadState())
    #expect(engine.refreshReadState() == first)
    let sync = Task { await engine.sync() }
    try await waitUntil("the sync starts") { await engine.isSyncing }
    gate.open()
    await first.value
    try await waitUntil("the sync reaches the entry pages") { await client.fetchEntryPagesCallCount == 1 }
    #expect(engine.refreshReadState() == nil)
    pagesGate.open()
    await sync.value

    #expect(await client.unreadIDsCallCount == 2)
  }

  // MARK: - 7e. Two devices on one account

  /// One engine, writer, and `UserDefaults` suite per device, on one shared
  /// Feedbin account. Every entry starts unread.
  private func makeDevice(
    on account: FakeFeedbinAccount, defaults: UserDefaults, entryIDs: [Int]
  ) async throws -> (SyncEngine, DataWriter) {
    let writer = try await DataWriterTestSupport.makeWriter()
    try await seedUnreadEntries(entryIDs, in: writer)
    let engine = makeEngine(writer: writer, client: SharedAccountFeedbinClient(account: account), defaults: defaults)
    return (engine, writer)
  }

  @Test
  func readOnOneDeviceShowsAsReadOnTheOtherAfterActivation() async throws {
    let account = FakeFeedbinAccount(unreadIDs: [1, 2, 3])
    let otherDefaults = try IsolatedDefaults("SyncEngine.other")
    let (mac, macStore) = try await makeDevice(on: account, defaults: defaults, entryIDs: [1, 2, 3])
    let (phone, phoneStore) = try await makeDevice(on: account, defaults: otherDefaults.defaults, entryIDs: [1, 2, 3])

    mac.queueReadIDs([1])
    await mac.pushPendingReads()
    await phone.refreshReadState()?.value
    #expect(try await isRead(1, in: phoneStore) == true)
    #expect(try await isRead(2, in: phoneStore) == false)

    phone.queueReadIDs([3])
    await phone.refreshReadState()?.value
    await mac.refreshReadState()?.value
    #expect(try await isRead(3, in: macStore) == true)
    #expect(try await isRead(2, in: macStore) == false)
  }

  /// Opposite edits of one article: the push that Feedbin applies last wins on
  /// both devices.
  @Test(arguments: [true, false])
  func oppositeEditsEndWithTheLastPush(unreadPushesLast: Bool) async throws {
    let account = FakeFeedbinAccount(unreadIDs: [1])
    let otherDefaults = try IsolatedDefaults("SyncEngine.other")
    let (reader, readerStore) = try await makeDevice(on: account, defaults: defaults, entryIDs: [1])
    let (unreader, unreaderStore) = try await makeDevice(on: account, defaults: otherDefaults.defaults, entryIDs: [1])
    try await unreaderStore.markEntriesRead(feedbinEntryIDs: [1])

    reader.queueReadIDs([1])
    unreader.queueUnreadIDs([1])
    if unreadPushesLast {
      await reader.pushPendingReads()
      await unreader.pushPendingReads()
    } else {
      await unreader.pushPendingReads()
      await reader.pushPendingReads()
    }
    await reader.refreshReadState()?.value
    await unreader.refreshReadState()?.value

    #expect(try await isRead(1, in: readerStore) == !unreadPushesLast)
    #expect(try await isRead(1, in: unreaderStore) == !unreadPushesLast)
  }

  // MARK: - 7b. Mark all read

  var queuedReadIDs: Set<Int> {
    Set(defaults.array(forKey: pendingReadIDsUserDefaultsKey) as? [Int] ?? [])
  }

  /// Unread entries 1 and 2 in `technology`, unread entry 3 in `world_news`,
  /// and read entry 4 in `technology`. The entries are new, so the engine's
  /// `queryCutoffDate` from the clock keeps them.
  private func seedMarkAllReadEntries(in writer: DataWriter) async throws {
    try await writer.syncFeeds([try FeedbinFixtures.subscription(id: 1, feedId: 100)])
    let published = formatDateForFeedbin(.now)
    let entries = try [1, 2, 3, 4].map { try FeedbinFixtures.entry(id: $0, feedId: 100, published: published) }
    _ = try await writer.persistEntries(entries, unreadIDs: [1, 2, 3, 4])
    try await writer.markEntriesRead(feedbinEntryIDs: [4])
    try await writer.addCategory(label: "technology", displayName: "Technology", description: "Tech", sortOrder: 0)
    try await writer.addCategory(label: "world_news", displayName: "World", description: "World", sortOrder: 1)
    for (id, label) in [(1, "technology"), (2, "technology"), (3, "world_news"), (4, "technology")] {
      try await writer.applyClassification(entryID: id, result: .init(entryID: id, categoryLabel: label))
    }
  }

  @Test
  func markAllReadQueuesExactlyTheMarkedIDs() async throws {
    let (engine, writer) = try await makeEngine(with: FakeFeedbinClient())
    try await seedMarkAllReadEntries(in: writer)
    engine.queueReadIDs([99])

    #expect(await engine.markAllAsRead(scope: .category("technology")) == .written)

    #expect(queuedReadIDs == [1, 2, 99])
    #expect(try await isRead(1, in: writer) == true)
    #expect(try await isRead(2, in: writer) == true)
    #expect(try await isRead(3, in: writer) == false)
  }

  @Test
  func markAllReadWithNothingUnreadQueuesNothing() async throws {
    let (engine, writer) = try await makeEngine(with: FakeFeedbinClient())
    try await seedMarkAllReadEntries(in: writer)

    #expect(await engine.markAllAsRead(scope: .category("unknown")) == .nothingToMark)

    #expect(queuedReadIDs.isEmpty)
  }

  /// A failed store write reports `.failed` with the queued IDs, so the caller
  /// sends no refresh and does not queue them again. The IDs stay queued for
  /// the next sync.
  @Test
  func failedMarkAllWriteReportsFailureAndKeepsTheQueue() async throws {
    let store = try FailingWriteStore()
    defer { store.removeFolder() }
    let (writer, _) = try await store.makeWriterAndReader()
    let engine = makeEngine(writer: writer)
    try await store.seedUnreadEntries(writer, ids: [1, 2], published: .now)
    try store.installFailingTrigger("UPDATE", on: "ZENTRY")

    #expect(await engine.markAllAsRead(scope: .all) == .failed(queuedIDs: [1, 2]))

    #expect(queuedReadIDs == [1, 2])
    #expect(try await isRead(1, in: writer) == false)
  }

  /// The window that the store write and the queue write leave open: a sync
  /// takes its queue snapshot after the mark-all-read fetch and before the
  /// store write, and Feedbin still lists the entries as unread. The steps
  /// run in the order of `SyncEngine.markAllAsRead(scope:)`.
  @Test
  func syncSnapshotBeforeTheStoreWriteKeepsMarkedEntriesRead() async throws {
    let (engine, writer) = try await makeEngine(with: FakeFeedbinClient())
    try await seedMarkAllReadEntries(in: writer)

    let ids = try await writer.fetchUnreadEntryIDs(in: .category("technology"), cutoffDate: .distantPast)
    engine.queueReadIDs(ids)
    let syncSnapshot = queuedReadIDs
    try await writer.markEntriesRead(feedbinEntryIDs: ids)
    let flips = try await writer.updateReadState(unreadIDs: [1, 2, 3, 4], queuedReadIDs: syncSnapshot, queuedUnreadIDs: [], heldIDs: [])

    #expect(flips == 1, "only entry 4 becomes unread")
    #expect(try await isRead(1, in: writer) == true)
    #expect(try await isRead(2, in: writer) == true)
    #expect(try await isRead(3, in: writer) == false)
  }

  /// A sync that waits for its entry pages while the user marks all read still
  /// keeps the marked entries read, and the IDs stay queued for the push.
  @Test
  func syncDuringMarkAllReadKeepsMarkedEntriesRead() async throws {
    let client = FakeFeedbinClient()
    await client.setUnreadIDsResponse([1, 2, 3, 4])
    await client.setEntryPagesResponse([FeedbinFixtures.entriesPage([])])
    let gate = AsyncGate()
    defer { gate.open() }
    await client.holdEntryPages(until: gate)
    let (engine, writer) = try await makeEngine(with: client)
    try await seedMarkAllReadEntries(in: writer)
    let sync = Task { await engine.sync() }
    try await waitUntil("the sync reaches the entry pages") { await client.fetchEntryPagesCallCount == 1 }

    #expect(await engine.markAllAsRead(scope: .category("technology")) == .written)
    gate.open()
    await sync.value

    #expect(try await isRead(1, in: writer) == true)
    #expect(try await isRead(2, in: writer) == true)
    #expect(try await isRead(3, in: writer) == false)
    #expect(queuedReadIDs == [1, 2])
  }

  // MARK: - 8. Extracted content

  private static func extractURL(_ id: Int) -> String {
    "https://extract.feedbin.com/parser/feedbin/\(id)"
  }

  /// A client whose entry pages hold one entry with an extract URL per ID.
  private func extractClient(entryIDs: [Int]) async throws -> FakeFeedbinClient {
    let client = FakeFeedbinClient()
    await client.setSubscriptionsResponse([try FeedbinFixtures.subscription(id: 1, feedId: 100)])
    try await setEntries(entryIDs, on: client)
    return client
  }

  /// The entries are one hour old, inside every keep-days window, because the
  /// engine requests extracted content only after `articleCutoffDate()`.
  private func setEntries(_ ids: [Int], on client: FakeFeedbinClient) async throws {
    let published = formatDateForFeedbin(Date().addingTimeInterval(-3600))
    let entries = try ids.map {
      try FeedbinFixtures.entry(
        id: $0, feedId: 100, published: published, extractedContentURL: Self.extractURL($0))
    }
    await client.setEntryPagesResponse([FeedbinFixtures.entriesPage(entries)])
  }

  /// Runs one sync and waits until its extracted-content batch ends.
  private func syncAndWaitForBatch(_ engine: SyncEngine) async throws {
    await engine.sync()
    try await waitUntil("the extracted-content batch ends") { await !engine.hasScheduledSyncWork }
  }

  private static func requestCount(_ id: Int, on client: FakeFeedbinClient) async -> Int {
    await client.extractedContentCallLog.filter { $0 == Self.extractURL(id) }.count
  }

  private static func pendingExtractIDs(in writer: DataWriter) async throws -> Set<Int> {
    Set(try await writer.fetchExtractedContentRequests(cutoffDate: articleCutoffDate()).map(\.entryID))
  }

  @Test(arguments: [ExtractedContentFailure.http(status: 404), .transport(.timedOut)])
  func failedEntriesWaitAndTheBatchContinues(_ failure: ExtractedContentFailure) async throws {
    let ids = Array(1...65)
    let client = try await extractClient(entryIDs: ids)
    await client.setDefaultExtractedContentResult(.failure(failure))
    let (engine, _) = try await makeEngine(with: client)

    try await syncAndWaitForBatch(engine)
    #expect(await client.extractedContentCallLog.count == ids.count)

    try await syncAndWaitForBatch(engine)
    #expect(await client.extractedContentCallLog.count == ids.count)
  }

  @Test
  func newEntryIsRequestedWhileAFailedEntryWaits() async throws {
    let client = try await extractClient(entryIDs: [1])
    await client.setExtractedContentResult(.failure(.http(status: 404)), for: Self.extractURL(1))
    await client.setExtractedContentResult(.success("<p>Two</p>"), for: Self.extractURL(2))
    let (engine, writer) = try await makeEngine(with: client)
    try await syncAndWaitForBatch(engine)

    try await setEntries([1, 2], on: client)
    try await syncAndWaitForBatch(engine)

    #expect(await client.extractedContentCallLog == [Self.extractURL(1), Self.extractURL(2)])
    #expect(try await Self.pendingExtractIDs(in: writer) == [1])
  }

  @Test(arguments: [ExtractedContentFailure.http(status: 429), .transport(.notConnectedToInternet)])
  func hostFailureStopsTheBatchAndRecordsNothing(_ failure: ExtractedContentFailure) async throws {
    let ids = Array(1...65)
    let client = try await extractClient(entryIDs: ids)
    await client.setDefaultExtractedContentResult(.failure(failure))
    let (engine, writer) = try await makeEngine(with: client)

    try await syncAndWaitForBatch(engine)
    #expect(await client.extractedContentCallLog.count == 64)

    await client.setDefaultExtractedContentResult(.success("<p>Full</p>"))
    try await syncAndWaitForBatch(engine)
    #expect(await client.extractedContentCallLog.count == 64 + ids.count)
    #expect(try await Self.pendingExtractIDs(in: writer).isEmpty)
  }

  @Test
  func syncDoesNotRestartARunningBatch() async throws {
    let client = try await extractClient(entryIDs: [1])
    await client.setExtractedContentResult(.success("<p>One</p>"), for: Self.extractURL(1))
    let gate = AsyncGate()
    defer { gate.open() }
    await client.holdExtractedContent(for: Self.extractURL(1), until: gate)
    let (engine, writer) = try await makeEngine(with: client)
    await engine.sync()
    try await waitUntil("the batch sends the request") { await Self.requestCount(1, on: client) == 1 }

    await engine.sync()
    gate.open()
    try await waitUntil("the batch ends") { await !engine.hasScheduledSyncWork }

    #expect(await Self.requestCount(1, on: client) == 1)
    #expect(try await Self.pendingExtractIDs(in: writer).isEmpty)
  }

  @Test
  func stoppedBatchWritesArrivedContentAndRequestsTheCancelledEntryAgain() async throws {
    let client = try await extractClient(entryIDs: [1, 2])
    await client.setExtractedContentResult(.success("<p>One</p>"), for: Self.extractURL(1))
    await client.setExtractedContentResult(.success("<p>Two</p>"), for: Self.extractURL(2))
    let gate = AsyncGate()
    defer { gate.open() }
    await client.holdExtractedContent(for: Self.extractURL(2), until: gate)
    let (engine, writer) = try await makeEngine(with: client)
    await engine.sync()
    try await waitUntil("the batch sends both requests") { await client.extractedContentCallLog.count == 2 }

    engine.stopPeriodicSync()
    gate.open()
    try await waitUntil("the arrived content is written") { await (try? Self.pendingExtractIDs(in: writer)) == [2] }

    await client.holdExtractedContent(for: Self.extractURL(2), until: nil)
    await engine.sync()
    try await waitUntil("the cancelled entry is written") { await (try? Self.pendingExtractIDs(in: writer)) == [] }
    #expect(await Self.requestCount(1, on: client) == 1)
    #expect(await Self.requestCount(2, on: client) == 2)
  }

  @Test
  func batchSendsAtMostEightRequestsAndNoneAfterCancellation() async throws {
    let client = FakeFeedbinClient()
    let gate = AsyncGate()
    defer { gate.open() }
    await client.holdExtractedContentCalls(after: 0, until: gate)
    let requests = (1...10).map { (entryID: $0, url: Self.extractURL($0)) }
    let batch = Task { await fetchExtractedContentBatch(requests: requests, using: client) }
    try await waitUntil("8 requests are sent") { await client.extractedContentCallLog.count >= 8 }

    batch.cancel()
    gate.open()
    let results = await batch.value

    #expect(await client.extractedContentCallLog.count == 8)
    #expect(results.map(\.result) == Array(repeating: .failure(.cancelled), count: 8))
  }

  @Test
  func batchWritesEachChunkBeforeTheNextChunkEnds() async throws {
    let ids = Array(1...65)
    let client = try await extractClient(entryIDs: ids)
    await client.setDefaultExtractedContentResult(.success("<p>Full</p>"))
    let gate = AsyncGate()
    defer { gate.open() }
    await client.holdExtractedContentCalls(after: 64, until: gate)
    let (engine, writer) = try await makeEngine(with: client)
    await engine.sync()

    try await waitUntil("the first chunk is written while its next request waits") {
      await (try? Self.pendingExtractIDs(in: writer).count) == 1
    }
    gate.open()
    try await waitUntil("the second chunk is written") { await (try? Self.pendingExtractIDs(in: writer)) == [] }
    #expect(await client.extractedContentCallLog.count == ids.count)
  }

  @Test
  func stopKeepsTheRetryDelayOfAFailedEntry() async throws {
    let client = try await extractClient(entryIDs: [1])
    await client.setExtractedContentResult(.failure(.http(status: 404)), for: Self.extractURL(1))
    let (engine, _) = try await makeEngine(with: client)
    try await syncAndWaitForBatch(engine)

    engine.stopPeriodicSync()
    try await syncAndWaitForBatch(engine)

    #expect(await Self.requestCount(1, on: client) == 1)
  }

  @Test
  func batchWithNothingPendingLetsTheNextSyncStartABatch() async throws {
    let client = try await extractClient(entryIDs: [])
    await client.setExtractedContentResult(.success("<p>One</p>"), for: Self.extractURL(1))
    let (engine, writer) = try await makeEngine(with: client)
    try await syncAndWaitForBatch(engine)

    try await setEntries([1], on: client)
    await engine.sync()

    try await waitUntil("the new entry is written") { await (try? Self.pendingExtractIDs(in: writer)) == [] }
    #expect(await Self.requestCount(1, on: client) == 1)
  }
}

/// Answers each unread-entries request of the real client with the result of
/// `answer`, which gets the request number, from 1, and the IDs of the batch.
/// A `nil` result fails the request with a lost connection.
private actor UnreadEntriesTransport {
  typealias Answer = @Sendable (_ request: Int, _ batch: [Int]) -> (status: Int, ids: [Int])?

  private var requestCount = 0
  private let answer: Answer

  init(answer: @escaping Answer) {
    self.answer = answer
  }

  func send(_ request: URLRequest) throws -> (Data, URLResponse) {
    requestCount += 1
    let body = try JSONDecoder().decode([String: [Int]].self, from: request.httpBody ?? Data())
    guard let url = request.url, let result = answer(requestCount, body["unread_entries"] ?? []) else {
      throw URLError(.networkConnectionLost)
    }
    guard let response = HTTPURLResponse(url: url, statusCode: result.status, httpVersion: "HTTP/1.1", headerFields: nil)
    else { throw URLError(.badURL) }
    return (try JSONEncoder().encode(result.ids), response)
  }
}
