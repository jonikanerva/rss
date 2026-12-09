import Foundation
import OSLog
import SwiftData
import os.signpost

private let logger = Logger(subsystem: "com.calmdonut.feeder", category: "SyncEngine")

// MARK: - UserDefaults keys

/// Period (seconds) between automatic background syncs.
nonisolated let syncIntervalUserDefaultsKey = "sync_interval"
/// Number of days of article history the app retains on device.
nonisolated let articleKeepDaysUserDefaultsKey = "article_keep_days"
/// Timestamp of the last successful sync completion, on the Mac clock. The
/// entry fetch never reads it.
nonisolated let lastSyncDateUserDefaultsKey = "lastSyncDate"
/// `EntryCoverageCursor.newestCreatedAt` of the incremental entry fetch.
nonisolated let entryCoverageCursorUserDefaultsKey = "entryCoverageCursor"
/// Entry IDs queued to push to Feedbin as read. Start Over
/// (`StoreRecovery.startOver`) keeps this key. A switch to another Feedbin
/// account clears it.
nonisolated let pendingReadIDsUserDefaultsKey = "pendingReadIDsToSync"
/// Entry IDs queued to push to Feedbin as unread. It holds no ID of the read
/// queue. Start Over keeps this key. A switch to another Feedbin account
/// clears it.
nonisolated let pendingUnreadIDsUserDefaultsKey = "pendingUnreadIDsToSync"
/// Entry IDs that a window showed as read at the quit while the store still
/// held them as unread. The launch writes them as read and removes the key.
/// Start Over keeps this key. A switch to another Feedbin account clears it.
nonisolated let unflushedReadIDsUserDefaultsKey = "unflushedReadIDs"
/// The `SetupMarker` raw value. Start Over and a switch to another Feedbin
/// account keep this key.
nonisolated let setupMarkerUserDefaultsKey = "setupMarker"

/// The setup state of the install. No sync and no classification starts
/// before `complete`. A missing marker is not `pending`: the launch infers the
/// marker of an install that has a stored account and no marker.
nonisolated enum SetupMarker: String, Sendable {
  case pending
  case complete
}

/// Maximum age for articles, in days. Nothing older is fetched or persisted,
/// and an older row is purged.
nonisolated var articleKeepDays: Int {
  storedArticleKeepDays(in: AppDefaults.current)
}

nonisolated func storedArticleKeepDays(in defaults: UserDefaults) -> Int {
  let stored = defaults.integer(forKey: articleKeepDaysUserDefaultsKey)
  return stored > 0 ? stored : 7
}

nonisolated var maxArticleAge: TimeInterval {
  TimeInterval(articleKeepDays) * 24 * 60 * 60
}

/// Fixed 30-day ceiling for the disk purge: the largest value the keep-days
/// picker offers.
nonisolated let maxRetentionAge: TimeInterval = 30 * 24 * 60 * 60

/// Current cutoff date. An article older than this is hidden from the UI.
nonisolated func articleCutoffDate() -> Date {
  Date().addingTimeInterval(-maxArticleAge)
}

// MARK: - SyncError

/// Categorised sync failure, so a view picks a contextual recovery action
/// without parsing a free-form error string. The case discriminates the
/// action; `message` carries the localized description.
nonisolated enum SyncError: Error, Sendable, Equatable {
  /// Offline, timeout, dropped connection, or transient server failure. The
  /// user retries once the network is reachable.
  case network(String)
  /// Feedbin returned 401. The user re-enters the credentials in Settings.
  case authFailed(String)
  /// Anything else, such as a decoding failure or a non-auth HTTP error. The
  /// UI surfaces the message and the user retries manually.
  case other(String)

  /// Localized message suitable for inline secondary-styled UI.
  var message: String {
    switch self {
    case .network(let message), .authFailed(let message), .other(let message): message
    }
  }

  /// True for a connectivity or transient transport failure, so
  /// `EntryListView` shows the offline empty state instead of "No Articles".
  var isNetworkError: Bool {
    if case .network = self { return true }
    return false
  }
}

/// Map any thrown error into a `SyncError`. Pure and `nonisolated`, so any
/// actor can categorise without hopping isolation.
nonisolated func categorizeSyncError(_ error: Error) -> SyncError {
  if let urlError = error as? URLError {
    switch urlError.code {
    case .notConnectedToInternet, .timedOut, .networkConnectionLost,
      .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
      .resourceUnavailable, .internationalRoamingOff, .callIsActive,
      .dataNotAllowed:
      return .network(urlError.localizedDescription)
    default:
      break
    }
  }
  if let feedbinError = error as? FeedbinError {
    switch feedbinError {
    case .unauthorized:
      return .authFailed(feedbinError.localizedDescription)
    case .httpError(let statusCode) where (500...599).contains(statusCode):
      return .network(feedbinError.localizedDescription)
    default:
      break
    }
  }
  return .other(error.localizedDescription)
}

// MARK: - FeedbinAccountPhase

/// `unused` belongs to a launch that never reads or saves credentials:
/// headless and previews. `awaitingStart` holds a verified or stored account
/// whose setup is not complete: it is not signed in, and no Feedbin request
/// starts.
nonisolated enum FeedbinAccountPhase: Equatable, Sendable {
  case checking
  case noAccount
  case awaitingStart(username: String)
  case signedIn(username: String)
  case unreadable
  case unused

  var isSignedIn: Bool {
    if case .signedIn = self { return true }
    return false
  }

  var signedInUsername: String? {
    if case .signedIn(let username) = self { return username }
    return nil
  }

  /// The username of a stored account, also before the setup is complete.
  var storedUsername: String? {
    switch self {
    case .signedIn(let username), .awaitingStart(let username): username
    case .checking, .noAccount, .unreadable, .unused: nil
    }
  }
}

// MARK: - Extracted content

typealias ExtractedContentResult = (entryID: Int, result: Result<String, ExtractedContentFailure>)

/// Sends at most 8 requests at a time. After a cancellation it starts no new
/// request, so the result has no element for an entry that it did not send.
nonisolated func fetchExtractedContentBatch(
  requests: [(entryID: Int, url: String)],
  using client: any FeedbinClientProtocol
) async -> [ExtractedContentResult] {
  await withTaskGroup(of: ExtractedContentResult.self) { group in
    var active = 0
    var collected: [ExtractedContentResult] = []

    for request in requests {
      if active >= 8, let result = await group.next() {
        collected.append(result)
        active -= 1
      }
      let isAdded = group.addTaskUnlessCancelled {
        do throws(ExtractedContentFailure) {
          return (request.entryID, .success(try await client.fetchExtractedContent(from: request.url)))
        } catch {
          return (request.entryID, .failure(error))
        }
      }
      guard isAdded else { break }
      active += 1
    }

    for await result in group {
      collected.append(result)
    }

    return collected
  }
}

/// The summary log line is public, so it holds only the outcome names and the
/// counts.
nonisolated private struct ExtractedContentTally {
  private enum Outcome: String, CaseIterable {
    case fetched, http4xx, rateLimited, http5xx, httpOther, undecodable, noContent
    case transport, unreachable, cancelled
  }

  private var counts: [Outcome: Int] = [:]
  private var sent = 0
  private let due: Int

  init(due: Int) {
    self.due = due
  }

  mutating func add(_ results: [ExtractedContentResult]) {
    sent += results.count
    for item in results {
      counts[Self.outcome(of: item.result), default: 0] += 1
    }
  }

  var summary: String {
    let parts = Outcome.allCases.compactMap { outcome in
      counts[outcome].map { "\(outcome.rawValue) \($0)" }
    }
    return (parts + ["notSent \(due - sent)"]).joined(separator: ", ")
  }

  private static func outcome(of result: Result<String, ExtractedContentFailure>) -> Outcome {
    switch result {
    case .success: .fetched
    case .failure(.http(status: 429)): .rateLimited
    case .failure(.http(let status)) where (400...499).contains(status): .http4xx
    case .failure(.http(let status)) where (500...599).contains(status): .http5xx
    case .failure(.http): .httpOther
    case .failure(.undecodable): .undecodable
    case .failure(.noContent): .noContent
    case .failure(let failure) where failure.stopsBatch: .unreachable
    case .failure(.transport): .transport
    case .failure(.cancelled): .cancelled
    }
  }
}

// MARK: - Account switch window callbacks

private struct AccountSwitchWindowCallbacks {
  let beforeDelete: @MainActor () -> Void
  let afterDelete: @MainActor () -> Void
}

// MARK: - Entry fetch result

private nonisolated struct EntryFetchResult: Sendable {
  let changedCount: Int
  /// `nil` when the fetch returned no entry.
  let newestCreatedAt: Date?
}

// MARK: - SyncEngine

/// Orchestrates Feedbin sync. Every SwiftData write is delegated to
/// `DataWriter`; this type is `@MainActor @Observable` for progress and account
/// display only. It decodes no response and parses no article HTML on
/// MainActor.
@MainActor
@Observable
final class SyncEngine {
  /// `ContentView.body` must never read it: a phase change must not re-render
  /// the split view.
  private(set) var account: FeedbinAccountPhase

  /// Keeps `sync()` and `refetchHistory()` from overlapping: either acquires
  /// the flag at the start and releases it before returning.
  private(set) var isSyncing = false
  /// The last categorised failure, or `nil` after a successful sync. Views
  /// read it to render the inline error banner and its recovery action.
  private(set) var lastError: SyncError?

  private(set) var fetchedCount: Int = 0
  private(set) var totalToFetch: Int = 0

  /// Entries changed by the most recent sync: inserts plus cross-device
  /// read-state flips. Inserts alone are not the full signal, because a flipped
  /// row moves in and out of the predicate behind the list, and `ContentView`
  /// gates its refresh on this count.
  private(set) var lastSyncChangedEntryCount: Int = 0

  /// Monotonic counter bumped after each persisted page, after a read-state
  /// update that changed rows, after an account switch deletes the previous
  /// account's rows, and after a retention purge deletes rows. `TimelineState` routes a deferred article-list
  /// refresh from it, also when the sync fails or is cancelled later. Additive
  /// to the terminal `lastSyncChangedEntryCount` signal, never a replacement.
  private(set) var lastPersistedPageVersion: Int = 0

  /// Bumped after each committed write of downloaded feed icons. An article
  /// list that drew a row without its icon loads the icon again on a bump.
  private(set) var feedIconVersion: Int = 0

  /// Cutoff date for the read predicates. Updated when keep-days changes.
  private(set) var queryCutoffDate: Date = articleCutoffDate()

  /// Recalculate article cutoff from current keepDays setting.
  func refreshArticleCutoff() {
    queryCutoffDate = now().addingTimeInterval(-TimeInterval(storedArticleKeepDays(in: defaults)) * 86_400)
  }

  /// Last successful sync completion, shown to the user.
  private(set) var lastSyncDate: Date? {
    get { defaults.object(forKey: lastSyncDateUserDefaultsKey) as? Date }
    set { defaults.set(newValue, forKey: lastSyncDateUserDefaultsKey) }
  }

  /// Persisted so the incremental entry fetch survives a restart. Write it only
  /// after every page, every persist, and the read-state update succeed.
  private(set) var entryCoverageCursor: EntryCoverageCursor? {
    get {
      (defaults.object(forKey: entryCoverageCursorUserDefaultsKey) as? Date).map(EntryCoverageCursor.init)
    }
    set { defaults.set(newValue?.newestCreatedAt, forKey: entryCoverageCursorUserDefaultsKey) }
  }

  /// `UserDefaults` behind `lastSyncDate`, `entryCoverageCursor`, and the
  /// read-state queues. A test passes an isolated suite, or parallel suites
  /// race on the shared keys.
  private let defaults: UserDefaults
  /// The device clock behind `lastSyncDate`, the read cutoff, and the retention
  /// purge.
  private let now: @MainActor () -> Date
  /// The longest wait from a queued intent to the start of its push.
  private let readPushDelay: Duration
  private let sleep: @Sendable (Duration) async throws -> Void

  /// Call it only through the account methods, so the phase matches the store.
  let credentialStore: any FeedbinCredentialStore
  private let makeClient: @MainActor (FeedbinCredentials) -> any FeedbinClientProtocol
  // Engine-owned and never cancelled: an account read or save must finish and
  // set the phase even when the view that started it goes away.
  private var accountRead: Task<Void, Never>?
  private var accountSave: Task<Bool, any Error>?
  /// Nil in `.awaitingStart`, so every Feedbin request stops at its client
  /// guard.
  private var client: (any FeedbinClientProtocol)?
  /// The verified or stored client of `.awaitingStart`. Only
  /// `completeSetup()` moves it to `client`.
  private var pendingClient: (any FeedbinClientProtocol)?
  /// The action of `attachSetupCompletion(_:)`.
  @ObservationIgnored
  private var onSetupComplete: @MainActor () -> Void = {}
  private(set) var writer: DataWriter?
  private var periodicSyncTask: Task<Void, Never>?
  /// How the newest sync of a background run ended while no periodic sync
  /// ran, until a scene adopts it or another sync starts.
  @ObservationIgnored
  private var unadoptedBackgroundSync: Result<Void, SyncError>?
  /// The running `sync()` body. An account switch cancels it and waits for it.
  private var syncRun: Task<Void, Never>?
  /// The newest read push. Each push waits for the push before it. An account
  /// switch waits for it and does not cancel it: the queued reads belong to the
  /// previous account.
  private var readPush: Task<Void, Never>?
  /// Runs one push `readPushDelay` after the first intent that no push or armed
  /// timer covers. A later intent does not move the deadline.
  @ObservationIgnored
  private var scheduledReadPush: Task<Void, Never>?
  /// The running read-state routine (`refreshReadState()`).
  @ObservationIgnored
  private var readStateRefresh: Task<Void, Never>?
  @ObservationIgnored
  private var readStateRefreshID: UUID?
  #if DEBUG
    /// The routines that wait for the end of a cancelled routine. For tests only.
    @ObservationIgnored
    private(set) var routinesWaitingForCancelledRoutine = 0
  #endif
  /// The IDs whose intent changed while a push request runs, or `nil` while no
  /// request runs. A push does not retire or drop such an ID.
  @ObservationIgnored
  private var intentChangesDuringPushRequest: Set<Int>?
  /// The number of unread-ID pulls between their request and their apply.
  @ObservationIgnored
  private var pullsInFlight = 0
  /// IDs that a push retires or drops once no pull is in flight. Until then the
  /// queue keeps them, so a pulled list that predates the push cannot undo
  /// them. An intent change removes the ID from these sets.
  @ObservationIgnored
  private var deferredReadRetirements: Set<Int> = []
  @ObservationIgnored
  private var deferredUnreadRetirements: Set<Int> = []
  private var backfillTask: Task<Void, Never>?
  private var extractedContentTask: Task<Void, Never>?
  private var extractedContentTaskID: UUID?
  /// Kept until the pass ends, also after a cancel, so the account reset
  /// can wait for its last write.
  private var feedIconTask: Task<Void, Never>?
  private var feedIconTaskID: UUID?
  /// Changes when an account reset starts. A feed icon pass that started
  /// before writes no more icons.
  @ObservationIgnored
  private var feedIconWriteGeneration = 0
  /// `nil` in production: each icon pass then owns a `FeedIconSession`.
  private let downloadFeedIcon: (@Sendable (URL) async -> Data?)?
  /// Each start of the periodic sync runs it. A test passes its own step,
  /// so it never reaches the shared URL cache.
  private let removeCredentialResidue: @Sendable () async -> Void
  @ObservationIgnored
  private var extractedContentRetry = ExtractedContentRetrySchedule()
  private var lastProgressUpdate: ContinuousClock.Instant = .now

  private static let extractedContentChunkSize = 64

  private var pendingReadIDsToSync: Set<Int> {
    get {
      Set(defaults.array(forKey: pendingReadIDsUserDefaultsKey) as? [Int] ?? [])
    }
    set {
      defaults.set(Array(newValue), forKey: pendingReadIDsUserDefaultsKey)
    }
  }

  private var pendingUnreadIDsToSync: Set<Int> {
    get {
      Set(defaults.array(forKey: pendingUnreadIDsUserDefaultsKey) as? [Int] ?? [])
    }
    set {
      defaults.set(Array(newValue), forKey: pendingUnreadIDsUserDefaultsKey)
    }
  }

  /// The read overlay of each window. `updateReadState` keeps the stored state
  /// of these IDs, and the quit step records them for the launch.
  @ObservationIgnored
  private var pendingReadsByWindow: [UUID: Set<Int>] = [:]
  /// The window reads of the previous account at an account switch. The read
  /// queue never takes these IDs. An ID leaves the set when no window records
  /// it any more.
  @ObservationIgnored
  private var previousAccountWindowReadIDs: Set<Int> = []
  /// Called before an account switch deletes the previous account's data. It
  /// must stop the work that writes to entries and wait until that work ends.
  @ObservationIgnored
  private var pauseDependentWork: @MainActor () async -> Void = {}
  /// Called after an account switch, also after a failed switch.
  @ObservationIgnored
  private var resumeDependentWork: @MainActor (DataWriter) -> Void = { _ in }
  /// Each window clears its selection and its optimistic reads before an
  /// account switch deletes the entries, and refreshes its list after the
  /// delete commits.
  @ObservationIgnored
  private var accountSwitchResetsByWindow: [UUID: AccountSwitchWindowCallbacks] = [:]
  /// The entries that an account switch or a retention purge deleted in this
  /// launch. A list can still show their rows until it refreshes, and a live
  /// model of a deleted row must not be read.
  @ObservationIgnored
  private var deletedEntryModelIDs: Set<PersistentIdentifier> = []
  /// Changes at each account switch, so work that started before a switch can
  /// drop its result.
  @ObservationIgnored
  private var accountGeneration = 0
  private let deletePreviousAccountData: @Sendable (DataWriter) async throws -> AccountDataDeletion

  /// A test passes an isolated `defaults` suite: the standard domain holds the
  /// owner's real sync state.
  init(
    defaults: UserDefaults = AppDefaults.current,
    credentialStore: any FeedbinCredentialStore,
    account: FeedbinAccountPhase = .checking,
    makeClient: @escaping @MainActor (FeedbinCredentials) -> any FeedbinClientProtocol = {
      FeedbinClient(username: $0.username, password: $0.password)
    },
    now: @escaping @MainActor () -> Date = { Date() },
    readPushDelay: Duration = .seconds(5),
    sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
    downloadFeedIcon: (@Sendable (URL) async -> Data?)? = nil,
    removeCredentialResidue: @escaping @Sendable () async -> Void = { await CredentialResidue.removeFromSharedCache() },
    deletePreviousAccountData: @escaping @Sendable (DataWriter) async throws -> AccountDataDeletion = SyncEngine
      .deleteAccountData
  ) {
    self.defaults = defaults
    self.deletePreviousAccountData = deletePreviousAccountData
    self.now = now
    self.readPushDelay = readPushDelay
    self.sleep = sleep
    self.downloadFeedIcon = downloadFeedIcon
    self.removeCredentialResidue = removeCredentialResidue
    self.credentialStore = credentialStore
    self.account = account
    self.makeClient = makeClient
  }

  private nonisolated static func deleteAccountData(of writer: DataWriter) async throws -> AccountDataDeletion {
    try await writer.deleteAccountData()
  }

  /// Never reads the Keychain and never contacts Feedbin.
  static func preview(account: FeedbinAccountPhase = .unused) -> SyncEngine {
    SyncEngine(credentialStore: MemoryFeedbinCredentialStore(), account: account) { _ in InertFeedbinClient() }
  }

  /// Inject the pre-built `DataWriter` this engine delegates writes to. The
  /// caller owns it and has already paid the background-init cost, so this
  /// stays synchronous.
  func attachWriter(_ writer: DataWriter) {
    self.writer = writer
  }

  /// Set the work that an account switch pauses before it deletes the previous
  /// account's data, and resumes afterwards.
  func attachAccountSwitchWork(
    pause: @escaping @MainActor () async -> Void, resume: @escaping @MainActor (DataWriter) -> Void
  ) {
    pauseDependentWork = pause
    resumeDependentWork = resume
  }

  /// The window calls `unregisterAccountSwitchReset(forWindow:)` when it
  /// closes. `afterDelete` runs only after the delete commits.
  func registerAccountSwitchReset(
    forWindow window: UUID, beforeDelete: @escaping @MainActor () -> Void,
    afterDelete: @escaping @MainActor () -> Void
  ) {
    accountSwitchResetsByWindow[window] = AccountSwitchWindowCallbacks(
      beforeDelete: beforeDelete, afterDelete: afterDelete)
  }

  /// True for an entry that an account switch or a retention purge deleted.
  /// Do not resolve or read its model.
  func isDeletedEntry(_ id: PersistentIdentifier) -> Bool {
    deletedEntryModelIDs.contains(id)
  }

  func unregisterAccountSwitchReset(forWindow window: UUID) {
    accountSwitchResetsByWindow[window] = nil
  }

  /// Bypasses the account phase: attach only an inert or fake client.
  func attachClient(_ client: any FeedbinClientProtocol) {
    self.client = client
  }

  // MARK: - Feedbin account

  /// Reads only in the `.checking` phase. A call during a read waits for it.
  func loadAccountAtLaunch() async {
    await readAccount(onlyFrom: .checking)
  }

  /// Reads only in the `.unreadable` phase. A call during a read waits for it.
  func retryAccount() async {
    await readAccount(onlyFrom: .unreadable)
  }

  /// Verifies the credentials with Feedbin before any Keychain write, and
  /// returns false when Feedbin rejects them. A network or Keychain failure
  /// throws. A call during a read or another save waits for it first.
  func saveAccount(username: String, password: String) async throws -> Bool {
    guard account != .unused else { return false }
    while true {
      if let accountRead {
        await accountRead.value
      } else if let accountSave {
        _ = try? await accountSave.value
      } else {
        break
      }
    }
    let credentials = FeedbinCredentials(username: username, password: password)
    let save = Task { () async throws -> Bool in
      defer { accountSave = nil }
      return try await replaceAccount(with: credentials)
    }
    accountSave = save
    return try await save.value
  }

  private func readAccount(onlyFrom phase: FeedbinAccountPhase) async {
    if let accountRead {
      await accountRead.value
      return
    }
    guard account == phase, accountSave == nil else { return }
    let read = Task {
      await resolveAccount()
      accountRead = nil
    }
    accountRead = read
    await read.value
  }

  /// Writes the setup marker only after a successful Keychain read, and only
  /// for a stored account.
  private func resolveAccount() async {
    account = .checking
    do {
      guard let credentials = try await loadOrMigrateCredentials(), credentials.isComplete else {
        account = .noAccount
        return
      }
      let marker = setupMarker ?? inferredSetupMarker
      if marker == .pending { setupMarker = .pending }
      acceptAccount(username: credentials.username, client: makeClient(credentials), isSetupComplete: marker == .complete)
    } catch {
      account = .unreadable
    }
  }

  /// Calls `loadLegacy()` only when `load()` returns nil, and never calls
  /// `remove()`. Never contacts Feedbin, so an offline launch signs in.
  /// Calls `removeLegacy()` only after the add succeeds: a failed add signs
  /// in from the legacy values and keeps them for the next launch.
  private func loadOrMigrateCredentials() async throws(KeychainError) -> FeedbinCredentials? {
    if let stored = try await credentialStore.load() { return stored }
    guard let legacy = try await credentialStore.loadLegacy(), legacy.isComplete else { return nil }
    do {
      try await credentialStore.add(legacy)
    } catch {
      return legacy
    }
    await credentialStore.removeLegacy()
    return legacy
  }

  /// Must remove before the add: an update would keep the access list of the
  /// old Keychain item. A switch to another username resets the previous
  /// account before the Keychain changes, so a failed reset keeps the previous
  /// account signed in.
  private func replaceAccount(with credentials: FeedbinCredentials) async throws -> Bool {
    let candidate = makeClient(credentials)
    guard try await candidate.verifyCredentials() else { return false }
    if let previous = account.storedUsername, previous != credentials.username {
      try await resetPreviousAccount()
    }
    try await credentialStore.remove()
    // Write `pending` before the add, so a stored account never has a missing
    // marker that the next launch would infer. A failed add keeps the marker.
    let marker = setupMarkerForSave
    if marker == .pending { setupMarker = .pending }
    do {
      try await credentialStore.add(credentials)
    } catch {
      // The remove completed, so no account is stored.
      stopPeriodicSync()
      client = nil
      pendingClient = nil
      account = .noAccount
      throw error
    }
    await credentialStore.removeLegacy()
    acceptAccount(username: credentials.username, client: candidate, isSetupComplete: marker == .complete)
    return true
  }

  /// Stop and wait for the previous account's work, delete its feeds and
  /// entries, and clear its sync state. Folders and categories stay. The new
  /// account then syncs the full retention window.
  private func resetPreviousAccount() async throws {
    guard let writer else { return }
    feedIconWriteGeneration &+= 1
    await pauseDependentWork()
    defer { resumeDependentWork(writer) }
    syncRun?.cancel()
    backfillTask?.cancel()
    readStateRefresh?.cancel()
    cancelScheduledReadPush()
    await syncRun?.value
    await backfillTask?.value
    await readStateRefresh?.value
    extractedContentTask?.cancel()
    feedIconTask?.cancel()
    await extractedContentTask?.value
    await feedIconTask?.value
    await readPush?.value
    accountGeneration &+= 1
    for window in accountSwitchResetsByWindow.values { window.beforeDelete() }
    let deletion = try await deletePreviousAccountData(writer)
    deletedEntryModelIDs.formUnion(deletion.entryModelIDs)
    // One main-actor step after the last suspension, so no caller sees a
    // partly cleared state.
    lastSyncDate = nil
    entryCoverageCursor = nil
    defaults.removeObject(forKey: pendingReadIDsUserDefaultsKey)
    defaults.removeObject(forKey: pendingUnreadIDsUserDefaultsKey)
    defaults.removeObject(forKey: unflushedReadIDsUserDefaultsKey)
    deferredReadRetirements = []
    deferredUnreadRetirements = []
    previousAccountWindowReadIDs = Set(pendingReadsByWindow.values.joined())
    extractedContentRetry = ExtractedContentRetrySchedule()
    lastError = nil
    unadoptedBackgroundSync = nil
    lastSyncChangedEntryCount = 0
    lastPersistedPageVersion &+= 1
    for window in accountSwitchResetsByWindow.values { window.afterDelete() }
    logger.info("Account switch: the previous account's data and sync state are cleared")
  }

  // MARK: - Setup

  /// Nil until the first write.
  private var setupMarker: SetupMarker? {
    get { defaults.string(forKey: setupMarkerUserDefaultsKey).flatMap(SetupMarker.init(rawValue:)) }
    set { defaults.set(newValue?.rawValue, forKey: setupMarkerUserDefaultsKey) }
  }

  /// The marker of an install with a stored account and no marker. A
  /// completed sync leaves `lastSyncDate` or the coverage cursor.
  private var inferredSetupMarker: SetupMarker {
    lastSyncDate != nil || entryCoverageCursor != nil ? .complete : .pending
  }

  /// A signed-in account has a complete setup. A save from `.unreadable` with
  /// no marker infers the marker, as the launch does.
  private var setupMarkerForSave: SetupMarker {
    if account.isSignedIn { return .complete }
    if let setupMarker { return setupMarker }
    return account == .unreadable ? inferredSetupMarker : .pending
  }

  /// True when no setup gate applies: the marker is `complete`, or the launch
  /// uses no account.
  var isSetupComplete: Bool {
    account == .unused || setupMarker == .complete
  }

  /// `action` runs at once when the setup is complete, and otherwise when the
  /// marker becomes `complete`. A later attach replaces it.
  func attachSetupCompletion(_ action: @escaping @MainActor () -> Void) {
    onSetupComplete = action
    if isSetupComplete { action() }
  }

  /// Writes `complete`, moves the pending client to `client`, and signs in.
  /// Outside `.awaitingStart` it does nothing, so a second call is safe. It
  /// also does nothing while an account save runs: the save can still replace
  /// the pending client or fail. It starts no sync: the sign-in starts the
  /// session of each app.
  func completeSetup() {
    guard case .awaitingStart(let username) = account, accountSave == nil, let pendingClient else { return }
    signIn(username: username, client: pendingClient)
  }

  /// True while `saveAccount(username:password:)` runs.
  var isSavingAccount: Bool { accountSave != nil }

  /// An account whose setup is not complete waits in `.awaitingStart` until
  /// `completeSetup()`.
  private func acceptAccount(username: String, client: any FeedbinClientProtocol, isSetupComplete: Bool) {
    guard isSetupComplete else {
      self.client = nil
      pendingClient = client
      account = .awaitingStart(username: username)
      return
    }
    signIn(username: username, client: client)
  }

  /// The completion action runs before the phase changes, so the sign-in
  /// observers find the classification hold released.
  private func signIn(username: String, client: any FeedbinClientProtocol) {
    if setupMarker != .complete {
      setupMarker = .complete
      onSetupComplete()
    }
    pendingClient = nil
    self.client = client
    account = .signedIn(username: username)
  }

  // MARK: - Read queue

  /// The result of `markAllAsRead(scope:search:)`.
  enum MarkAllReadOutcome: Equatable {
    /// The store holds the entries as read.
    case written
    /// The scope had no unread entry, or the account changed during the call.
    case nothingToMark
    /// The fetch or the store write failed. `queuedIDs` holds the IDs that the
    /// call queued; they stay queued. A failed fetch queues none.
    case failed(queuedIDs: Set<Int>)
  }

  /// Queue entry IDs to push to Feedbin as read, and arm the push timer. The
  /// queue lives in `UserDefaults`, so it outlasts the window and the launch.
  /// Until a push retires an ID, `DataWriter.updateReadState` keeps it read,
  /// and `applyQueuedReads()` writes it to the store as read at launch. The IDs
  /// leave the unread queue.
  func queueReadIDs(_ ids: Set<Int>) {
    let signpost = perfSignposter.beginInterval(PerformanceSignpostName.readIntentQueue)
    defer { perfSignposter.endInterval(PerformanceSignpostName.readIntentQueue, signpost) }
    var read = pendingReadIDsToSync
    let changed = ids.subtracting(previousAccountWindowReadIDs).subtracting(read)
    guard !changed.isEmpty else { return }
    var unread = pendingUnreadIDsToSync
    if !unread.isDisjoint(with: changed) {
      unread.subtract(changed)
      pendingUnreadIDsToSync = unread
    }
    read.formUnion(changed)
    pendingReadIDsToSync = read
    noteIntentChange(changed)
    scheduleReadPush()
  }

  /// Queue entry IDs to push to Feedbin as unread, and arm the push timer. The
  /// IDs leave the read queue. Until a push retires or drops an ID,
  /// `DataWriter.updateReadState` keeps it unread, and `applyQueuedReads()`
  /// writes it to the store as unread at launch.
  func queueUnreadIDs(_ ids: Set<Int>) {
    let signpost = perfSignposter.beginInterval(PerformanceSignpostName.readIntentQueue)
    defer { perfSignposter.endInterval(PerformanceSignpostName.readIntentQueue, signpost) }
    var unread = pendingUnreadIDsToSync
    let changed = ids.subtracting(unread)
    guard !changed.isEmpty else { return }
    var read = pendingReadIDsToSync
    if !read.isDisjoint(with: changed) {
      read.subtract(changed)
      pendingReadIDsToSync = read
    }
    unread.formUnion(changed)
    pendingUnreadIDsToSync = unread
    noteIntentChange(changed)
    scheduleReadPush()
  }

  private func noteIntentChange(_ ids: Set<Int>) {
    intentChangesDuringPushRequest?.formUnion(ids)
    deferredReadRetirements.subtract(ids)
    deferredUnreadRetirements.subtract(ids)
  }

  /// Mark every unread entry in `scope` that matches `search` as read, and
  /// queue the IDs for the push. Returns after the store write ends. Only
  /// `.written` means that the store changed.
  func markAllAsRead(scope: EntryScope, search: ArticleSearchTerm? = nil) async -> MarkAllReadOutcome {
    guard let writer else { return .failed(queuedIDs: []) }
    let generation = accountGeneration
    let ids: Set<Int>
    do {
      ids = try await writer.fetchUnreadEntryIDs(in: scope, cutoffDate: queryCutoffDate, search: search)
    } catch {
      logger.error(
        "Mark all read: failed to fetch \(scope.logDescription, privacy: .private): \(error.localizedDescription, privacy: .private)"
      )
      return .failed(queuedIDs: [])
    }
    guard !ids.isEmpty, generation == accountGeneration else { return .nothingToMark }
    // Queue before the store write. `fetchEntriesSince` reads the queue and
    // enqueues `updateReadState` on the writer in one main-actor step, and the
    // writer runs its jobs in order. So a sync either keeps these rows read or
    // updates them before this write marks them read.
    queueReadIDs(ids)
    do {
      try await writer.markEntriesRead(feedbinEntryIDs: ids)
      logger.info("Marked \(ids.count, privacy: .public) entries as read in \(scope.logDescription, privacy: .private)")
      return .written
    } catch {
      // The IDs stay queued: the next sync or launch writes them as read.
      logger.error(
        "Mark all read: failed to write \(scope.logDescription, privacy: .private): \(error.localizedDescription, privacy: .private)"
      )
      return .failed(queuedIDs: ids)
    }
  }

  /// Keep a copy of the read overlay of one window. An empty set removes the
  /// copy. `updateReadState` keeps the stored state of these IDs, so a pull
  /// does not remove their rows from the list, and the quit step records them.
  func recordPendingReads(_ ids: Set<Int>, forWindow window: UUID) {
    pendingReadsByWindow[window] = ids.isEmpty ? nil : ids
    if !previousAccountWindowReadIDs.isEmpty {
      previousAccountWindowReadIDs.formIntersection(pendingReadsByWindow.values.joined())
    }
  }

  /// Record the read overlay of every window for the next launch. Every overlay
  /// ID is already in the read queue or retired by a push, but the store can
  /// still hold it as unread. The record is not a push intent: a second push
  /// would undo a later mark-unread on another device.
  func recordUnflushedReads() {
    // Keep this method synchronous:
    // `FeederAppDelegate.applicationWillTerminate(_:)` calls it.
    let ids = Set(pendingReadsByWindow.values.joined()).subtracting(previousAccountWindowReadIDs)
    if ids.isEmpty {
      defaults.removeObject(forKey: unflushedReadIDsUserDefaultsKey)
    } else {
      defaults.set(Array(ids), forKey: unflushedReadIDsUserDefaultsKey)
    }
    logger.info("Quit: recorded \(ids.count, privacy: .public) unflushed reads")
  }

  /// Write the queued reads and the unflushed reads of the last quit to the
  /// store as read, and the queued unreads as unread. It needs the attached
  /// writer, and it is safe to call more than once.
  func applyQueuedReads() async {
    guard let writer else { return }
    let unflushedIDs = Set(defaults.array(forKey: unflushedReadIDsUserDefaultsKey) as? [Int] ?? [])
    let ids = pendingReadIDsToSync.union(unflushedIDs)
    let unreadIDs = pendingUnreadIDsToSync
    do {
      try await writer.markEntriesRead(feedbinEntryIDs: ids)
      try await writer.markEntriesUnread(feedbinEntryIDs: unreadIDs)
    } catch {
      logger.error("Launch: failed to apply queued read state: \(error.localizedDescription, privacy: .private)")
      return
    }
    defaults.removeObject(forKey: unflushedReadIDsUserDefaultsKey)
    logger.info(
      "Launch: applied \(ids.count, privacy: .public) queued reads and \(unreadIDs.count, privacy: .public) queued unreads"
    )
  }

  /// Push the queued read and unread IDs to Feedbin. A push retires only the
  /// IDs that Feedbin reports as applied and whose intent did not change during
  /// the request. Feedbin leaves out an ID that the account cannot reach, for
  /// example an entry of a feed without a subscription. A successful answer that
  /// leaves out a queued unread ID drops the ID from the queue. A failed request
  /// keeps every ID of its queue. A call during an account save does nothing.
  func pushPendingReads() async {
    guard accountSave == nil else { return }
    await runReadPush()
  }

  /// The push runs in its own task, so a cancelled caller does not cancel it.
  /// Each push starts after the push before it ends.
  private func runReadPush() async {
    let previous = readPush
    let push = Task {
      await previous?.value
      await pushQueuedReads()
    }
    readPush = push
    await push.value
    if readPush == push { readPush = nil }
  }

  private func scheduleReadPush() {
    guard scheduledReadPush == nil else { return }
    let delay = readPushDelay
    let sleep = sleep
    scheduledReadPush = Task {
      try? await sleep(delay)
      guard !Task.isCancelled else { return }
      // Disarm before the push, so an intent that the push misses arms a new
      // timer.
      scheduledReadPush = nil
      await pushPendingReads()
    }
  }

  private func cancelScheduledReadPush() {
    scheduledReadPush?.cancel()
    scheduledReadPush = nil
  }

  private func pushQueuedReads() async {
    guard let client else { return }
    // Subtract, never clear: an ID queued during a request is not pushed yet.
    // Log only, and set no `lastError`: a failed push keeps its IDs queued for
    // the next push. A deferred retirement is applied already, and a second
    // send would undo a later change on another device.
    let ids = pendingReadIDsToSync.subtracting(deferredReadRetirements)
    if !ids.isEmpty {
      let answer = await pushAnswer(sent: ids, state: "read") { try await client.deleteUnreadEntries(Array(ids)) }
      let retired = answer.applied
      logPush(sent: ids, retired: retired, dropped: [])
      if pullsInFlight > 0 {
        deferredReadRetirements.formUnion(retired)
      } else if !retired.isEmpty {
        pendingReadIDsToSync.subtract(retired)
      }
    }
    // Read the unread queue after the read push: a read queued during that
    // request removed its ID from this queue.
    let unreadIDs = pendingUnreadIDsToSync.subtracting(deferredUnreadRetirements)
    if !unreadIDs.isEmpty {
      let answer = await pushAnswer(sent: unreadIDs, state: "unread") {
        try await client.createUnreadEntries(Array(unreadIDs))
      }
      // A left-out ID would stay queued with no limit, so it leaves the
      // queue, and the next pull decides its read state.
      let dropped = answer.answered.subtracting(answer.applied)
      logPush(sent: unreadIDs, retired: answer.applied, dropped: dropped)
      let leaving = answer.applied.union(dropped)
      if pullsInFlight > 0 {
        deferredUnreadRetirements.formUnion(leaving)
      } else if !leaving.isEmpty {
        pendingUnreadIDsToSync.subtract(leaving)
      }
    }
  }

  /// The sent IDs that Feedbin applied, and the sent IDs of the batches that it
  /// answered. Neither set holds an ID whose intent changed during the request.
  private struct PushAnswer {
    var applied: Set<Int> = []
    var answered: Set<Int> = []
  }

  /// Runs one push request. A request that fails after some batches got an
  /// answer returns the answer of those batches.
  private func pushAnswer(
    sent: Set<Int>, state: String, request: () async throws -> [Int]
  ) async -> PushAnswer {
    intentChangesDuringPushRequest = []
    defer { intentChangesDuringPushRequest = nil }
    let applied: [Int]
    let answered: Set<Int>
    do {
      applied = try await request()
      answered = sent
    } catch let partial as PartialReadStatePush {
      logger.error("Partly failed to push \(state, privacy: .public) state: \(partial.localizedDescription, privacy: .private)")
      applied = partial.appliedIDs
      answered = sent.intersection(partial.answeredIDs)
    } catch {
      logger.error("Failed to push \(state, privacy: .public) state: \(error.localizedDescription, privacy: .private)")
      return PushAnswer()
    }
    let changed = intentChangesDuringPushRequest ?? []
    return PushAnswer(
      applied: sent.intersection(applied).subtracting(changed), answered: answered.subtracting(changed))
  }

  private func logPush(sent: Set<Int>, retired: Set<Int>, dropped: Set<Int>) {
    if !dropped.isEmpty {
      logger.info("Push: dropped \(dropped.count, privacy: .public) IDs that Feedbin did not apply")
    }
    let kept = sent.count - retired.count - dropped.count
    if kept > 0 {
      logger.info("Push: \(kept, privacy: .public) IDs stay queued")
    }
  }

  // MARK: - Read-state routine

  /// Push the queued intents, fetch the unread IDs, and apply them. Every
  /// platform and trigger calls this entry point; it needs no window. A call
  /// during a routine returns that routine; after a cancel it starts a new one.
  /// It returns `nil` with no signed-in account, during a sync or an account
  /// save, or with no client or writer. Cancel the returned task to stop it; a
  /// push that started still ends.
  @discardableResult
  func refreshReadState() -> Task<Void, Never>? {
    if let readStateRefresh, !readStateRefresh.isCancelled { return readStateRefresh }
    // An inert client pulls an empty unread list, which would mark every
    // entry read: the headless launch and previews have no signed-in account.
    guard account.isSignedIn, !isSyncing, accountSave == nil, let client, let writer else { return nil }
    let cancelled = readStateRefresh
    let id = UUID()
    readStateRefreshID = id
    let run = Task {
      defer {
        if readStateRefreshID == id {
          readStateRefresh = nil
          readStateRefreshID = nil
        }
      }
      // A cancel during the apply does not stop the apply. A sync and an
      // account switch wait only for the newest routine, so the newest
      // routine must end last.
      await waitForCancelledRoutine(cancelled)
      await runReadStateRefresh(using: client, writer: writer)
    }
    readStateRefresh = run
    return run
  }

  private func waitForCancelledRoutine(_ routine: Task<Void, Never>?) async {
    guard let routine else { return }
    #if DEBUG
      routinesWaitingForCancelledRoutine += 1
      defer { routinesWaitingForCancelledRoutine -= 1 }
    #endif
    await routine.value
  }

  private func runReadStateRefresh(using client: any FeedbinClientProtocol, writer: DataWriter) async {
    let signpost = perfSignposter.beginInterval(PerformanceSignpostName.readStateRefresh)
    defer { perfSignposter.endInterval(PerformanceSignpostName.readStateRefresh, signpost) }
    let generation = accountGeneration
    await runReadPush()
    beginPull()
    defer { endPull() }
    let unreadIDs: Set<Int>
    do {
      unreadIDs = Set(try await client.fetchUnreadEntryIDs())
    } catch {
      logger.error("Read-state refresh: failed to fetch unread IDs: \(error.localizedDescription, privacy: .private)")
      return
    }
    guard !Task.isCancelled, generation == accountGeneration else { return }
    do {
      let flips = try await applyPulledReadState(unreadIDs: unreadIDs, writer: writer)
      logger.info("Read-state refresh: \(flips, privacy: .public) read-state flips")
    } catch {
      logger.error("Read-state refresh: failed to apply: \(error.localizedDescription, privacy: .private)")
    }
  }

  /// Call it before the unread-IDs request starts, and pair it with
  /// `endPull()` after the apply.
  private func beginPull() {
    pullsInFlight += 1
  }

  private func endPull() {
    pullsInFlight -= 1
    guard pullsInFlight == 0 else { return }
    if !deferredReadRetirements.isEmpty {
      pendingReadIDsToSync.subtract(deferredReadRetirements)
      deferredReadRetirements = []
    }
    if !deferredUnreadRetirements.isEmpty {
      pendingUnreadIDsToSync.subtract(deferredUnreadRetirements)
      deferredUnreadRetirements = []
    }
  }

  /// The queues are read in the same main-actor step that enqueues the write.
  private func applyPulledReadState(unreadIDs: Set<Int>, writer: DataWriter) async throws -> Int {
    let flips = try await writer.updateReadState(
      unreadIDs: unreadIDs, queuedReadIDs: pendingReadIDsToSync, queuedUnreadIDs: pendingUnreadIDsToSync,
      heldIDs: Set(pendingReadsByWindow.values.joined()))
    if flips > 0 { lastPersistedPageVersion &+= 1 }
    return flips
  }

  // MARK: - Sync

  /// True from `startPeriodicSync(interval:)` until `stopPeriodicSync()`.
  var isPeriodicSyncActive: Bool { periodicSyncTask != nil }

  /// The body of the running `sync()` or `syncInBackgroundRun()`, for a
  /// caller that waits for it instead of starting a sync. A cancel of the
  /// waiting caller does not stop it.
  var runningSync: Task<Void, Never>? { syncRun }

  /// Start periodic background sync using structured concurrency.
  /// Without a client, for example in `.awaitingStart`, it does nothing, so
  /// `isPeriodicSyncActive` stays false. With `adoptingBackgroundSync`, the
  /// sync of a running background run counts as the first sync (`STACK.md § 9`).
  func startPeriodicSync(interval: TimeInterval = 300, adoptingBackgroundSync: Bool = false) {
    guard client != nil else { return }
    stopPeriodicSync()
    periodicSyncTask = Task {
      await removeCredentialResidue()
      if Task.isCancelled { return }
      if adoptingBackgroundSync {
        adoptBackgroundSync()
      } else {
        await sync()
      }
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(interval))
        if Task.isCancelled { break }
        await sync()
      }
    }
  }

  /// Stop periodic sync by cancelling the task.
  func stopPeriodicSync() {
    periodicSyncTask?.cancel()
    periodicSyncTask = nil
    backfillTask?.cancel()
    backfillTask = nil
    extractedContentTask?.cancel()
    extractedContentTask = nil
    extractedContentTaskID = nil
    feedIconTask?.cancel()
  }

  /// Pull subscriptions, then fetch the entries that the coverage cursor does
  /// not cover (`EntryCoverageCursor`). Without a cursor the fetch covers the
  /// full keep-days window. A successful sync then starts the feed icon pass
  /// and the extracted-content fetch, which do not delay the entries. In the
  /// `.unreadable` phase the call first reads the Keychain again, which can
  /// show the access dialog.
  func sync() async {
    await sync(isBackgroundRun: false)
  }

  /// The sync of an iPhone background run (`STACK.md § 9`).
  func syncInBackgroundRun() async {
    await sync(isBackgroundRun: true)
  }

  /// Ends an unadopted background sync as a sync of the scene: a success
  /// starts the passes, and a failure sets `lastError`.
  private func adoptBackgroundSync() {
    guard let ended = unadoptedBackgroundSync else { return }
    unadoptedBackgroundSync = nil
    switch ended {
    case .success:
      startFeedIconFetch()
      startExtractedContentFetch()
    case .failure(let error):
      lastError = error
    }
  }

  private func sync(isBackgroundRun: Bool) async {
    unadoptedBackgroundSync = nil
    if account == .unreadable { await retryAccount() }
    guard accountSave == nil, let client, let writer, !isSyncing else { return }

    isSyncing = true
    let run = Task {
      // Two applies of different pulls must not interleave.
      await readStateRefresh?.value
      await runSync(using: client, writer: writer, isBackgroundRun: isBackgroundRun)
    }
    syncRun = run
    await withTaskCancellationHandler {
      await run.value
    } onCancel: {
      run.cancel()
    }
    if syncRun == run { syncRun = nil }
  }

  private func runSync(
    using client: any FeedbinClientProtocol, writer: DataWriter, isBackgroundRun: Bool
  ) async {
    let errorBeforeSync = lastError
    lastError = nil
    fetchedCount = 0
    totalToFetch = 0
    logger.info("Starting sync")

    do {
      let subscriptions = try await client.fetchSubscriptions()
      logger.info("Fetched \(subscriptions.count, privacy: .public) subscriptions")
      try await writer.syncFeeds(subscriptions)

      // Push queued local read-state changes first, so the `unreadIDs` set
      // fetched below reflects them.
      await runReadPush()

      let since = EntryCoverageCursor.since(after: entryCoverageCursor, cutoff: queryCutoffDate)
      let fetch = try await fetchEntriesSince(since, using: client, writer: writer)
      let changed = fetch.changedCount
      // A cancelled page stream ends without an error, so a cancelled sync can
      // reach this point with pages missing.
      try Task.checkCancellation()

      entryCoverageCursor = EntryCoverageCursor.advanced(entryCoverageCursor, by: fetch.newestCreatedAt)
      lastSyncDate = now()
      fetchedCount = 0
      totalToFetch = 0
      lastSyncChangedEntryCount = changed
      isSyncing = false

      if isAdopted(isBackgroundRun) {
        startFeedIconFetch()
        startExtractedContentFetch()
      } else {
        unadoptedBackgroundSync = .success(())
      }

      logger.info("Primary sync complete")
    } catch let error where error is CancellationError || Task.isCancelled {
      // A cancellation is a stop, not a failure: no banner, and the cursor and
      // `lastSyncDate` keep their earlier values. A cancelled request can throw
      // `URLError.cancelled` instead of `CancellationError`.
      logger.info("Sync cancelled")
      lastError = errorBeforeSync
      fetchedCount = 0
      totalToFetch = 0
      lastSyncChangedEntryCount = 0
      isSyncing = false
    } catch {
      let failure = categorizeSyncError(error)
      if isAdopted(isBackgroundRun) {
        lastError = failure
      } else {
        lastError = errorBeforeSync
        unadoptedBackgroundSync = .failure(failure)
      }

      logger.error("Sync failed: \(error.localizedDescription, privacy: .private)")
      lastSyncChangedEntryCount = 0
      isSyncing = false
    }
  }

  /// A sync of a background run that ends while the periodic sync runs ends
  /// as a sync of the scene.
  private func isAdopted(_ isBackgroundRun: Bool) -> Bool {
    !isBackgroundRun || isPeriodicSyncActive
  }

  // MARK: - Entry fetch

  /// The single entry-fetch path behind both `sync()` and `refetchHistory()`;
  /// the caller picks `since`. Each page persists with the server's current
  /// unread-IDs set, and the full read-state map syncs afterwards so rows
  /// outside the paged window converge too. Returns the changed-row count —
  /// inserts plus read-state flips — so a caller can gate a UI refresh on it,
  /// and the newest `created_at` of all fetched entries.
  private func fetchEntriesSince(
    _ since: Date, using client: any FeedbinClientProtocol, writer: DataWriter
  ) async throws -> EntryFetchResult {
    beginPull()
    defer { endPull() }
    let unreadIDs = try await client.fetchUnreadEntryIDs()
    let unreadIDSet = Set(unreadIDs)

    logger.info("Fetching entries since \(since.description, privacy: .private)")

    var totalNew = 0
    var totalFetched = 0
    var newestCreatedAt: Date?
    for try await page in client.fetchAllEntryPages(since: since) {
      if let total = page.totalCount { totalToFetch = total }
      let persistSignpost = perfSignposter.beginInterval(PerformanceSignpostName.writePersistPage)
      let newCount = try await writer.persistEntries(page.entries, unreadIDs: unreadIDSet)
      perfSignposter.endInterval(PerformanceSignpostName.writePersistPage, persistSignpost)
      totalNew += newCount
      totalFetched += page.entries.count
      if let pageNewest = page.entries.lazy.map(\.createdAt).max() {
        newestCreatedAt = max(newestCreatedAt ?? pageNewest, pageNewest)
      }
      // Bumped per persisted page even when the page inserted nothing. The
      // downstream deferred refresh channel coalesces the bumps.
      lastPersistedPageVersion &+= 1
      let now = ContinuousClock.now
      if now - lastProgressUpdate >= .milliseconds(200) {
        fetchedCount = totalFetched
        lastProgressUpdate = now
      }
      logger.info("Fetched page: \(page.entries.count, privacy: .public) entries (\(totalFetched, privacy: .public) total)")
    }
    fetchedCount = totalFetched

    let readStateFlips = try await applyPulledReadState(unreadIDs: unreadIDSet, writer: writer)

    if totalNew > 0 || readStateFlips > 0 {
      logger.info("Entry fetch: \(totalNew, privacy: .public) new + \(readStateFlips, privacy: .public) read-state flips")
    }

    return EntryFetchResult(changedCount: totalNew + readStateFlips, newestCreatedAt: newestCreatedAt)
  }

  // MARK: - Background: Feed icons

  /// The most feed icon downloads that run at the same time.
  static let feedIconDownloadLimit = 6
  /// The downloaded icons of one write. Each write commits, so a cancelled
  /// pass keeps the icons of its earlier writes.
  static let feedIconWriteBatchSize = 20

  /// A new pass first waits for a cancelled pass that has not ended, so the
  /// latest handle covers every pass that can still write.
  private func startFeedIconFetch() {
    guard let client, let writer else { return }
    if let feedIconTask, !feedIconTask.isCancelled { return }
    let previous = feedIconTask
    let id = UUID()
    feedIconTaskID = id
    feedIconTask = Task(priority: .utility) {
      defer { finishFeedIconFetch(id) }
      await previous?.value
      guard !Task.isCancelled else { return }
      await syncFeedIcons(using: client, writer: writer)
    }
  }

  private func finishFeedIconFetch(_ id: UUID) {
    guard feedIconTaskID == id else { return }
    feedIconTask = nil
    feedIconTaskID = nil
  }

  /// Download the icons whose URL changed or whose data is missing. A failure
  /// is logged and never fails the sync: the next pass retries each icon that
  /// this pass did not write.
  private func syncFeedIcons(using client: any FeedbinClientProtocol, writer: DataWriter) async {
    let generation = feedIconWriteGeneration
    do {
      let icons = try await client.fetchIcons()
      let needed = try await writer.iconURLsNeedingFetch(icons)
      guard !needed.isEmpty else { return }
      logger.info("Downloading \(needed.count, privacy: .public) feed icons")
      let stored = try await withFeedIconDownload { download in
        try await downloadFeedIcons(
          needed.sorted(), of: icons, writer: writer, generation: generation, download: download)
      }
      logger.info("Stored \(stored, privacy: .public) of \(needed.count, privacy: .public) feed icons")
    } catch {
      // A cancelled request can throw `URLError.cancelled`.
      if Task.isCancelled {
        logger.info("Feed icon pass cancelled")
      } else {
        logger.error("Feed icon pass failed: \(error.localizedDescription, privacy: .private)")
      }
    }
  }

  /// Without an injected download, the pass owns one session for all its
  /// requests and invalidates it at the end.
  private func withFeedIconDownload(
    _ body: (@escaping @Sendable (URL) async -> Data?) async throws -> Int
  ) async throws -> Int {
    if let downloadFeedIcon { return try await body(downloadFeedIcon) }
    let session = FeedIconSession()
    defer { session.invalidate() }
    return try await body { await session.iconData(from: $0) }
  }

  /// Runs at most `feedIconDownloadLimit` downloads at a time and writes the
  /// icons in batches. After a cancellation it starts no download, and it
  /// still writes the icons that arrived. Returns the count of written icons.
  private func downloadFeedIcons(
    _ urls: [String], of icons: [FeedbinIcon], writer: DataWriter, generation: Int,
    download: @escaping @Sendable (URL) async -> Data?
  ) async throws -> Int {
    var stored = 0
    var batch: [String: Data] = [:]
    try await withThrowingTaskGroup(of: (String, Data?).self) { group in
      var waiting = urls[...]
      for _ in 0..<Self.feedIconDownloadLimit {
        guard !Task.isCancelled, let url = waiting.popFirst() else { break }
        group.addTask { (url, await Self.downloadIcon(url, with: download)) }
      }
      while let (url, data) = try await group.next() {
        if let data { batch[url] = data }
        if batch.count >= Self.feedIconWriteBatchSize {
          stored += try await writeFeedIcons(batch, of: icons, writer: writer, generation: generation)
          batch = [:]
        }
        if !Task.isCancelled, let next = waiting.popFirst() {
          group.addTask { (next, await Self.downloadIcon(next, with: download)) }
        }
      }
    }
    if !batch.isEmpty {
      stored += try await writeFeedIcons(batch, of: icons, writer: writer, generation: generation)
    }
    return stored
  }

  private nonisolated static func downloadIcon(
    _ urlString: String, with download: @Sendable (URL) async -> Data?
  ) async -> Data? {
    guard let url = URL(string: urlString) else { return nil }
    return await download(url)
  }

  /// Keep the generation check and the `syncIcons` call in one main-actor
  /// step: the account reset waits for the write that it lets through.
  private func writeFeedIcons(
    _ data: [String: Data], of icons: [FeedbinIcon], writer: DataWriter, generation: Int
  ) async throws -> Int {
    guard generation == feedIconWriteGeneration else { throw CancellationError() }
    try await writer.syncIcons(icons, prefetchedData: data)
    feedIconVersion &+= 1
    return data.count
  }

  // MARK: - Background: Extracted content fetching

  private func startExtractedContentFetch() {
    guard extractedContentTask == nil, let client, let writer else { return }
    let id = UUID()
    extractedContentTaskID = id
    extractedContentTask = Task(priority: .utility) {
      defer { finishExtractedContentFetch(id) }
      do {
        try await fetchDueExtractedContent(using: client, writer: writer)
      } catch {
        logger.error("Extracted content fetch failed: \(error.localizedDescription, privacy: .private)")
      }
    }
  }

  private func finishExtractedContentFetch(_ id: UUID) {
    guard extractedContentTaskID == id else { return }
    extractedContentTask = nil
    extractedContentTaskID = nil
  }

  private func fetchDueExtractedContent(using client: any FeedbinClientProtocol, writer: DataWriter) async throws {
    let pending = try await writer.fetchExtractedContentRequests(cutoffDate: articleCutoffDate())
    guard !pending.isEmpty else { return }
    let now = Date()
    let due = pending.filter { extractedContentRetry.isDue($0.entryID, now: now) }
    let waiting = pending.count - due.count
    logger.info("Fetching extracted content for \(due.count, privacy: .public) entries (\(waiting, privacy: .public) wait for a retry)")

    var tally = ExtractedContentTally(due: due.count)
    defer { logger.info("Extracted content: \(tally.summary, privacy: .public)") }
    for start in stride(from: 0, to: due.count, by: Self.extractedContentChunkSize) {
      guard !Task.isCancelled else { return }
      let chunk = Array(due[start..<min(start + Self.extractedContentChunkSize, due.count)])
      let results = await fetchExtractedContentBatch(requests: chunk, using: client)
      tally.add(results)
      let recordedAt = Date()
      for item in results {
        extractedContentRetry.record(item.result.map { _ in }, for: item.entryID, now: recordedAt)
      }
      let fetched = results.compactMap { item in
        (try? item.result.get()).map { (entryID: item.entryID, content: $0) }
      }
      // Do not add a cancellation check before this write: a stopped batch
      // still writes the content that already arrived.
      let unavailable = results.compactMap { item -> Int? in
        guard case .failure(let failure) = item.result, failure.isPermanent else { return nil }
        return item.entryID
      }
      if !fetched.isEmpty || !unavailable.isEmpty {
        try await writer.applyExtractedContent(results: fetched, unavailableEntryIDs: unavailable)
      }
      let stopsBatch = results.contains { item in
        guard case .failure(let failure) = item.result else { return false }
        return failure.stopsBatch
      }
      if stopsBatch { return }
    }
  }

  // MARK: - Background backfill

  /// Full-window re-fetch, called from Settings when keep-days rises. The
  /// incremental fetch starts at the coverage cursor and never reaches the
  /// newly included older window. The backfill does not change the cursor.
  func refetchHistory() {
    backfillTask?.cancel()
    backfillTask = Task(priority: .utility) {
      guard accountSave == nil, let client, let writer else { return }
      guard !isSyncing else {
        logger.info("Backfill skipped: another sync in progress")
        return
      }

      isSyncing = true
      defer { isSyncing = false }
      await readStateRefresh?.value

      fetchedCount = 0
      totalToFetch = 0
      // Reset on entry and assign on completion, so the `isSyncing` false edge
      // reports this backfill's count. A stale value would block a legitimate
      // refresh or trigger a bogus one.
      lastSyncChangedEntryCount = 0
      var changed = 0

      logger.info("Starting keepDays-window backfill")

      do {
        changed = try await fetchEntriesSince(queryCutoffDate, using: client, writer: writer).changedCount
        logger.info("Backfill complete (\(changed, privacy: .public) changed entries)")
      } catch {
        logger.error("Backfill failed: \(error.localizedDescription, privacy: .private)")
        changed = 0
      }

      lastSyncChangedEntryCount = changed

      // The extracted-content fetch rides the same post-sync pipeline as
      // `sync()`. A cancelled backfill starts none.
      if !Task.isCancelled { startExtractedContentFetch() }
    }
  }

  // MARK: - Retention

  /// Store a new keep-days value and move the read cutoff. A longer window
  /// starts the backfill, because the incremental fetch never reaches the
  /// newly included older articles.
  func changeArticleKeepDays(to days: Int) {
    let previous = storedArticleKeepDays(in: defaults)
    defaults.set(days, forKey: articleKeepDaysUserDefaultsKey)
    refreshArticleCutoff()
    if days > previous { refetchHistory() }
  }

  /// Delete the entries older than the retention ceiling (`maxRetentionAge`),
  /// except `kept`. In the same main-actor step, the deleted entries join the
  /// `isDeletedEntry(_:)` guard and the article lists get a refresh signal,
  /// because a list can still show their rows. Returns the deleted model IDs:
  /// a caller closes an article whose model is among them.
  @discardableResult
  func purgeExpiredEntries(keeping kept: Set<Int>) async -> Set<PersistentIdentifier> {
    guard let writer else { return [] }
    let days = Int(maxRetentionAge / 86_400)
    let outcome: PurgeOutcome
    do {
      outcome = try await writer.purgeEntriesOlderThan(days, now: now(), keeping: kept)
    } catch {
      logger.error("Purge failed: \(error.localizedDescription, privacy: .private)")
      return []
    }
    guard outcome.purgedCount > 0 else { return [] }
    deletedEntryModelIDs.formUnion(outcome.entryModelIDs)
    lastPersistedPageVersion &+= 1
    return outcome.entryModelIDs
  }

  // MARK: - Preview / test seam

  /// Seed the engine's observable state for SwiftUI previews. Production never
  /// calls it; the seam lives here so `private(set)` stays tight on the real
  /// fields. Every field it does not touch keeps its init default.
  ///
  /// Not gated behind `#if DEBUG`: preview helpers reach it from types that
  /// must still type-check in Release, even though the `#Preview` body is
  /// stripped.
  func applyPreviewState(
    isSyncing: Bool = false,
    lastSyncDate: Date? = nil,
    lastError: SyncError? = nil,
    fetchedCount: Int = 0,
    totalToFetch: Int = 0
  ) {
    self.isSyncing = isSyncing
    self.lastSyncDate = lastSyncDate
    self.lastError = lastError
    self.fetchedCount = fetchedCount
    self.totalToFetch = totalToFetch
  }

  /// True while the engine holds a periodic sync, backfill, or content-fetch
  /// task, or a feed icon task that is not cancelled. For tests only: production code must not branch on it.
  var hasScheduledSyncWork: Bool {
    periodicSyncTask != nil || backfillTask != nil || extractedContentTask != nil
      || feedIconTask?.isCancelled == false
  }

  /// True while the engine holds a client for `completeSetup()`. For tests
  /// only: production code must not branch on it.
  var hasPendingClient: Bool { pendingClient != nil }

  /// Waits for the newest backfill task. For tests only.
  func waitForBackfill() async {
    await backfillTask?.value
  }

  /// Waits for the running feed icon pass. For tests only.
  func waitForFeedIcons() async {
    await feedIconTask?.value
  }
}
