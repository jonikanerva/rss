import Foundation
import NaturalLanguage
import OSLog
import SwiftData

nonisolated func detectLanguage(_ text: String) -> String {
  let recognizer = NLLanguageRecognizer()
  recognizer.processString(text)
  return recognizer.dominantLanguage?.rawValue ?? "unknown"
}
nonisolated struct ProgressSnapshot: Sendable {
  let isClassifying: Bool
  let progress: String
  let classifiedCount: Int
  let totalToClassify: Int
  /// The batch-outcome cause, meaningful only when `ownsAbort` is true.
  let abort: ClassificationAbortReason?
  /// True only on a batch-outcome terminal. A mid-batch snapshot and the
  /// plain cancellation terminal never own the field, so they never set or
  /// overwrite a banner. A counting mid-batch snapshot clears a stale banner
  /// when a later batch reports committed progress.
  let ownsAbort: Bool

  init(
    isClassifying: Bool,
    progress: String,
    classifiedCount: Int,
    totalToClassify: Int,
    abort: ClassificationAbortReason? = nil,
    ownsAbort: Bool = false
  ) {
    self.isClassifying = isClassifying
    self.progress = progress
    self.classifiedCount = classifiedCount
    self.totalToClassify = totalToClassify
    self.abort = abort
    self.ownsAbort = ownsAbort
  }

  static let terminal = ProgressSnapshot(
    isClassifying: false, progress: "", classifiedCount: 0, totalToClassify: 0
  )

  /// Terminal snapshot that owns the batch outcome: `nil` records a clean
  /// attempt and clears a stale banner, non-nil records the abort cause.
  static func outcome(_ abort: ClassificationAbortReason?) -> ProgressSnapshot {
    ProgressSnapshot(
      isClassifying: false, progress: "", classifiedCount: 0, totalToClassify: 0,
      abort: abort, ownsAbort: true
    )
  }
}

/// An independent reason that keeps `ClassificationEngine` from starting a
/// task. Each hold has its own owner, and each owner removes only its own hold.
nonisolated enum ClassificationHold: Hashable, Sendable {
  /// The setup of the install is not complete (`SyncEngine.isSetupComplete`).
  case setupIncomplete
  /// An account switch runs.
  case accountSwitch
  /// The iPhone app is in the background (`STACK.md § 9`).
  case background
}

@MainActor
@Observable
final class ClassificationEngine {
  private(set) var isClassifying = false
  private(set) var progress = ""
  private(set) var classifiedCount = 0
  private(set) var totalToClassify = 0
  private(set) var lastBatchClassifiedCount = 0
  private(set) var lastAbort: ClassificationAbortReason?
  private(set) var lastAbortProvider: ClassificationProviderKind?
  private(set) var batchProgressVersion = 0
  /// Bumps when a cancelled batch committed results that no progress report
  /// carried. Every task bumps it, also a replaced or stopped task.
  private(set) var unreportedCommitVersion = 0

  /// Every entry point routes work through this slot, so one runner is active
  /// at a time and no two runners send the same article to a provider.
  private var classificationTask: Task<ClassificationBatchOutcome, Never>?
  private var classificationTaskID: UUID?
  private var isContinuousModeActive = false
  /// While any hold is set, no entry point starts a task, except
  /// `runBackgroundDrain(writer:)` under the background hold alone.
  private var holds: Set<ClassificationHold>
  /// The end of the current wait of the continuous loop. A past instant means
  /// that no wait runs. Each new task clears it.
  @ObservationIgnored
  private var loopWaitDeadline: ContinuousClock.Instant?
  @ObservationIgnored
  private var continuousWriter: DataWriter?
  /// Set while a Sync or background drain owns the task. Its progress can
  /// start late, so `isClassifying` alone does not show the run.
  @ObservationIgnored
  private var oneShotTaskID: UUID?
  @ObservationIgnored
  private var backgroundDrain: BackgroundDrain?
  /// Every reset must also replace the task: the task-ID guard in the reporter
  /// is what drops a late report from a replaced runner.
  @ObservationIgnored
  private var entryFailures = TransientEntryFailures()
  private let providerFactoryOverride: (@Sendable () -> any ClassificationProvider)?
  private let sleep: @Sendable (Duration) async throws -> Void
  private let categoryCloud: (any CategoryCloudStore)?

  /// A test and a preview start with no hold: their setup counts as complete.
  init(
    providerFactoryOverride: (@Sendable () -> any ClassificationProvider)? = nil,
    sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
    holds: Set<ClassificationHold> = [],
    categoryCloud: (any CategoryCloudStore)? = nil
  ) {
    self.providerFactoryOverride = providerFactoryOverride
    self.sleep = sleep
    self.holds = holds
    self.categoryCloud = categoryCloud
  }

  private var canStartTask: Bool { holds.isEmpty }

  /// Ends the setup hold. `SyncEngine.attachSetupCompletion(_:)` calls it.
  /// It starts no task: the sign-in starts the session.
  func setupCompleted() {
    holds.remove(.setupIncomplete)
  }

  func startContinuousClassification(writer: DataWriter) {
    guard canStartTask else { return }
    isContinuousModeActive = true
    continuousWriter = writer
    _ = replaceTask(writer: writer, operation: .continuous(nil))
  }

  func stopContinuousClassification() {
    classificationTask?.cancel()
    classificationTaskID = nil
    isContinuousModeActive = false
    continuousWriter = nil
    apply(.terminal, provider: lastAbortProvider)
  }

  /// Stop every classification task and wait until it ends, so no result of
  /// the previous account reaches the store. No task starts until
  /// `resumeAfterAccountSwitch(writer:)`.
  func pauseForAccountSwitch() async {
    holds.insert(.accountSwitch)
    let task = classificationTask
    stopContinuousClassification()
    _ = await task?.value
  }

  /// Restart continuous classification for the new account with no strikes.
  func resumeAfterAccountSwitch(writer: DataWriter) {
    holds.remove(.accountSwitch)
    configurationChanged(writer: writer)
  }

  /// Ends the loop wait at once after a self-healing Apple Foundation Models
  /// stop (`STACK.md → Cloud classification`). Keeps the strikes. Any other
  /// state returns without work, because this runs on every app activation.
  func applicationDidBecomeActive() {
    guard canStartTask, isContinuousModeActive, !isClassifying, oneShotTaskID == nil, let writer = continuousWriter,
      endsLoopWaitOnActivation
    else { return }
    _ = replaceTask(writer: writer, operation: .continuous(nil))
  }

  private var endsLoopWaitOnActivation: Bool {
    guard let lastAbort else { return false }
    return Self.activationEndsLoopWait(after: lastAbort, from: lastAbortProvider)
  }

  /// True for a self-healing Apple Foundation Models stop (`STACK.md → Cloud
  /// classification`).
  nonisolated static func activationEndsLoopWait(
    after reason: ClassificationAbortReason, from provider: ClassificationProviderKind?
  ) -> Bool {
    provider == .appleFM && !reason.offersSettings
  }

  /// The iPhone app went to the background: stop every task, also a Sync run.
  /// Until `resumeInForeground(writer:)`, only `runBackgroundDrain(writer:)`
  /// starts a task. Keeps the strikes and the banner. A cancelled drain records
  /// no skip. `keepingBackgroundDrain` keeps a running background drain and
  /// only ends its hand-off to the loop.
  func suspendInBackground(keepingBackgroundDrain: Bool = false) {
    holds.insert(.background)
    if keepingBackgroundDrain, isBackgroundDrainRunning {
      isContinuousModeActive = false
      continuousWriter = nil
      return
    }
    stopContinuousClassification()
  }

  /// The iPhone scene became active. A nil `writer` (no signed-in account)
  /// only ends the background hold. A running loop keeps its state, as at a
  /// Mac activation. A running background drain continues, and the loop
  /// starts when it ends. A stopped loop first waits for the rest of the wait
  /// that the background stop cancelled (`STACK.md § 9`).
  func resumeInForeground(writer: DataWriter?) {
    holds.remove(.background)
    guard let writer, canStartTask else { return }
    guard !isContinuousModeActive else {
      applicationDidBecomeActive()
      return
    }
    if isBackgroundDrainRunning {
      isContinuousModeActive = true
      continuousWriter = writer
      return
    }
    let remaining = loopWaitDeadline.map { ContinuousClock.now.duration(to: $0) }
    let initialWait = endsLoopWaitOnActivation ? nil : remaining.flatMap { $0 > .zero ? $0 : nil }
    isContinuousModeActive = true
    continuousWriter = writer
    _ = replaceTask(writer: writer, operation: .continuous(nil, initialWait: initialWait))
  }

  private struct BackgroundDrain {
    let id: UUID
    let drain: Task<ClassificationBatchOutcome, Never>
    /// Ends after the drain ends and its outcome is applied.
    let completion: Task<Void, Never>
    /// True after a stop that an activation ends. The drain then keeps no
    /// loop wait.
    var stopEndsOnActivation = false
  }

  private var isBackgroundDrainRunning: Bool {
    guard let backgroundDrain else { return false }
    return classificationTaskID == backgroundDrain.id
  }

  /// One drain for an iPhone background run (`STACK.md § 9`). A second call
  /// joins the running drain. Cancelling the caller cancels the drain.
  func runBackgroundDrain(writer: DataWriter) async {
    guard let run = backgroundDrain ?? startBackgroundDrain(writer: writer) else { return }
    await withTaskCancellationHandler {
      await run.completion.value
    } onCancel: {
      run.drain.cancel()
    }
  }

  private func startBackgroundDrain(writer: DataWriter) -> BackgroundDrain? {
    guard holds.subtracting([.background]).isEmpty, !isContinuousModeActive, oneShotTaskID == nil else { return nil }
    if let loopWaitDeadline, ContinuousClock.now < loopWaitDeadline { return nil }
    let (id, drain) = replaceTask(writer: writer, operation: .background)
    oneShotTaskID = id
    let completion = Task {
      let outcome = await drain.value
      if oneShotTaskID == id { oneShotTaskID = nil }
      let stopEndsOnActivation = backgroundDrain?.id == id && backgroundDrain?.stopEndsOnActivation == true
      if backgroundDrain?.id == id { backgroundDrain = nil }
      guard classificationTaskID == id else { return }
      classificationTaskID = nil
      finishBackgroundDrain(outcome, stopEndsOnActivation: stopEndsOnActivation)
    }
    let run = BackgroundDrain(id: id, drain: drain, completion: completion)
    backgroundDrain = run
    return run
  }

  /// A scene that became active during the drain starts the loop. Otherwise a
  /// stop keeps its loop wait, as a stop of the loop does.
  private func finishBackgroundDrain(_ outcome: ClassificationBatchOutcome, stopEndsOnActivation: Bool) {
    if isContinuousModeActive, let writer = continuousWriter {
      if case .cancelled = outcome {
        _ = replaceTask(writer: writer, operation: .continuous(nil))
      } else {
        _ = replaceTask(writer: writer, operation: .continuous(stopEndsOnActivation ? nil : outcome))
      }
      return
    }
    guard case .aborted = outcome, !stopEndsOnActivation else { return }
    var retryState = ClassificationRetryState()
    loopWaitDeadline = retryState.delay(after: outcome).map { ContinuousClock.now.advanced(by: $0) }
  }

  /// Call synchronously after a committed provider, model, key, or category
  /// definition change.
  func configurationChanged(writer: DataWriter) {
    classificationTask?.cancel()
    lastAbort = nil
    lastAbortProvider = nil
    entryFailures = TransientEntryFailures()
    loopWaitDeadline = nil
    apply(.terminal, provider: nil)
    startContinuousClassification(writer: writer)
  }

  func classifyUnclassified(writer: DataWriter) async {
    guard canStartTask else { return }
    let (id, task) = replaceTask(writer: writer, operation: .once)
    oneShotTaskID = id
    let outcome = await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
    if oneShotTaskID == id { oneShotTaskID = nil }
    guard classificationTaskID == id else { return }
    classificationTaskID = nil
    if isContinuousModeActive, !Task.isCancelled {
      _ = replaceTask(writer: writer, operation: .continuous(outcome))
    }
  }

  private enum Operation: Sendable {
    case continuous(ClassificationBatchOutcome?, initialWait: Duration? = nil)
    case once
    case background

    var isBackground: Bool {
      if case .background = self { return true }
      return false
    }
  }

  private func replaceTask(
    writer: DataWriter, operation: Operation
  ) -> (UUID, Task<ClassificationBatchOutcome, Never>) {
    let previous = classificationTask
    previous?.cancel()
    let id = UUID()
    classificationTaskID = id
    loopWaitDeadline = nil
    let providerKind = ClassificationProviderKind.current
    let isBackground = operation.isBackground
    let reporter: @Sendable (ProgressSnapshot) async -> Void = { snapshot in
      await MainActor.run {
        guard self.classificationTaskID == id else { return }
        // An activation ends the wait of this stop, so a background stop
        // shows no banner and keeps no wait.
        if isBackground, snapshot.ownsAbort, let reason = snapshot.abort,
          Self.activationEndsLoopWait(after: reason, from: providerKind)
        {
          if self.backgroundDrain?.id == id { self.backgroundDrain?.stopEndsOnActivation = true }
          self.apply(.terminal, provider: providerKind)
          return
        }
        self.apply(snapshot, provider: providerKind)
      }
    }
    let failureReporter: @Sendable (TransientEntryFailures) async -> Void = { failures in
      await MainActor.run {
        guard self.classificationTaskID == id else { return }
        self.entryFailures = failures
      }
    }
    let waitReporter: @Sendable (Duration) async -> Void = { delay in
      await MainActor.run {
        guard self.classificationTaskID == id else { return }
        self.loopWaitDeadline = ContinuousClock.now.advanced(by: delay)
      }
    }
    let runner = ClassificationRunner(
      writer: writer,
      providerFactory: providerFactoryOverride ?? { Self.buildProvider() },
      reportProgress: reporter,
      sleep: sleep,
      entryFailures: entryFailures,
      reportEntryFailures: failureReporter,
      reportCommittedResults: { await MainActor.run { self.unreportedCommitVersion &+= 1 } },
      reportLoopWait: waitReporter,
      isBackgroundDrain: isBackground,
      categoryCloud: categoryCloud)
    // The engine owns this off-main task and waits for its predecessor before any work.
    let task = Task.detached(priority: .utility) {
      _ = await previous?.value
      guard !Task.isCancelled else { return ClassificationBatchOutcome.cancelled }
      switch operation {
      case .continuous(let initialOutcome, let initialWait):
        await runner.runContinuousLoop(initialOutcome: initialOutcome, initialWait: initialWait)
        return .cancelled
      case .once, .background:
        return await runner.runOneBatch(cutoffDate: articleCutoffDate())
      }
    }
    classificationTask = task
    return (id, task)
  }

  #if DEBUG
    var isContinuousLoopActive: Bool { isContinuousModeActive }
    var currentClassificationTaskID: UUID? { classificationTaskID }
    var currentEntryFailures: TransientEntryFailures { entryFailures }
    var currentHolds: Set<ClassificationHold> { holds }
    private(set) var lastAbortWriteCount = 0

    /// Waits until the current classification task ends, or returns at once
    /// when there is none. Cancelling the wait cancels that task, so a test that
    /// stops waiting also stops the work.
    func waitForClassificationTask() async {
      guard let task = classificationTask else { return }
      _ = await withTaskCancellationHandler {
        await task.value
      } onCancel: {
        task.cancel()
      }
    }
  #endif

  private func apply(_ snapshot: ProgressSnapshot, provider: ClassificationProviderKind?) {
    // Capture the count before the assignments below overwrite classifiedCount.
    if isClassifying && !snapshot.isClassifying {
      lastBatchClassifiedCount = classifiedCount
    }
    if !snapshot.isClassifying, snapshot.ownsAbort {
      // Write only on change: a same-value write re-announces the banner to
      // VoiceOver on every poll tick.
      if lastAbort != snapshot.abort {
        lastAbort = snapshot.abort
        #if DEBUG
          lastAbortWriteCount += 1
        #endif
      }
      lastAbortProvider = snapshot.abort == nil ? nil : provider
    }
    if snapshot.isClassifying, snapshot.classifiedCount > 0, lastAbort != nil {
      lastAbort = nil
      lastAbortProvider = nil
      #if DEBUG
        lastAbortWriteCount += 1
      #endif
    }
    if snapshot.isClassifying { batchProgressVersion &+= 1 }
    isClassifying = snapshot.isClassifying
    progress = snapshot.progress
    classifiedCount = snapshot.classifiedCount
    totalToClassify = snapshot.totalToClassify
  }

  func applyPreviewState(
    isClassifying: Bool = false, progress: String = "", classifiedCount: Int = 0,
    totalToClassify: Int = 0, lastAbort: ClassificationAbortReason? = nil,
    provider: ClassificationProviderKind? = nil
  ) {
    self.isClassifying = isClassifying
    self.progress = progress
    self.classifiedCount = classifiedCount
    self.totalToClassify = totalToClassify
    self.lastAbort = lastAbort
    self.lastAbortProvider = provider
  }

  /// Only a cloud provider kind reads the Keychain. An Apple Foundation Models
  /// user never triggers a Keychain read.
  nonisolated static func buildProvider(
    defaults: UserDefaults = AppDefaults.current,
    keychainRead: (String) throws(KeychainError) -> String? = KeychainHelper.read(key:),
    appleFM: () -> AppleFMClassificationProvider = { AppleFMClassificationProvider() }
  ) -> any ClassificationProvider {
    let kind = ClassificationProviderKind.current(in: defaults)
    let apiKey: String
    if let account = kind.keychainKey {
      do throws(KeychainError) {
        apiKey = try keychainRead(account) ?? ""
      } catch {
        return UnreadableKeyClassificationProvider(name: kind.displayName)
      }
    } else {
      apiKey = ""
    }
    switch kind {
    case .vercel:
      return VercelClassificationProvider(
        apiKey: apiKey, model: VercelDecisionModel.current(in: defaults),
        maximumConcurrentRequests: VercelClassificationProvider.storedConcurrency(in: defaults))
    case .appleFM:
      return appleFM()
    }
  }

  /// A headless launch gets the no-op provider, so it never reaches
  /// `buildProvider()` or its Keychain read. A launch with the Feedbin account
  /// starts with the setup hold; the headless host and previews start with
  /// none. Only an owner build syncs the categories through iCloud.
  static func make(environment: [String: String]) -> ClassificationEngine {
    if HeadlessMode.isEnabled(in: environment) {
      return ClassificationEngine(providerFactoryOverride: { HeadlessClassificationProvider() })
    }
    let syncsCategories = TaxonomySyncGate.isOptedIn && TaxonomySyncGate.allowsLiveStore(in: environment)
    return ClassificationEngine(
      holds: HeadlessMode.usesFeedbinAccount(in: environment) ? [.setupIncomplete] : [],
      categoryCloud: syncsCategories ? CloudKitCategoryStore() : nil)
  }
}

nonisolated struct ClassificationRunner: Sendable {
  private static let logger = Logger(subsystem: "com.calmdonut.feeder", category: "Classification")
  let writer: DataWriter
  let providerFactory: @Sendable () -> any ClassificationProvider
  let reportProgress: @Sendable (ProgressSnapshot) async -> Void
  var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  var entryFailures = TransientEntryFailures()
  var reportEntryFailures: @Sendable (TransientEntryFailures) async -> Void = { _ in }
  /// Reports committed results that no progress report carried. A cancelled
  /// task's progress reports do not reach the engine, so this report must not
  /// depend on the task.
  var reportCommittedResults: @Sendable () async -> Void = {}
  /// Reports each wait of the loop before it starts.
  var reportLoopWait: @Sendable (Duration) async -> Void = { _ in }
  /// A background drain gives an article that it cannot send, or whose
  /// request fails, no fallback, no skip, and no strike.
  var isBackgroundDrain = false
  /// Nil turns the category sync off (`STACK.md § 2 → Frameworks`).
  var categoryCloud: (any CategoryCloudStore)?
  var now: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
  /// Receives the summary of a drain that sent a provider request. The text
  /// must hold no user data: the default logs it with public privacy.
  var logDrainSummary: @Sendable (String) -> Void = { logger.notice("\($0, privacy: .public)") }

  /// `initialWait` delays the first batch: the rest of a wait that a stop
  /// cancelled.
  func runContinuousLoop(initialOutcome: ClassificationBatchOutcome? = nil, initialWait: Duration? = nil) async {
    var retryState = ClassificationRetryState()
    var outcome = initialOutcome
    var failures = entryFailures
    var pendingWait = initialWait
    while !Task.isCancelled {
      if let previous = outcome {
        guard let delay = retryState.delay(after: previous) else { return }
        pendingWait = delay
      }
      if let delay = pendingWait {
        pendingWait = nil
        await reportLoopWait(delay)
        do { try await sleep(delay) } catch { break }
      }
      guard !Task.isCancelled else { break }
      let previousFailures = failures
      outcome = await runOneBatch(cutoffDate: articleCutoffDate(), failures: &failures)
      if failures != previousFailures { await reportEntryFailures(failures) }
    }
    await reportProgress(.terminal)
  }

  @discardableResult
  func runOneBatch(cutoffDate: Date, chunkSize: Int = 50) async -> ClassificationBatchOutcome {
    var failures = entryFailures
    let outcome = await runOneBatch(cutoffDate: cutoffDate, chunkSize: chunkSize, failures: &failures)
    if failures != entryFailures { await reportEntryFailures(failures) }
    return outcome
  }

  func runOneBatch(
    cutoffDate: Date, chunkSize: Int = 50, failures: inout TransientEntryFailures
  ) async -> ClassificationBatchOutcome {
    guard !Task.isCancelled else { return .cancelled }
    guard let categories = try? await writer.fetchCategoryDefinitions(), !categories.isEmpty else {
      return .completed(0)
    }
    let categoryLabels = Set(categories.map(\.label))
    // Read before each fetch, so a store between the read and the fetch only
    // causes one more fetch.
    var storedGeneration = await writer.storedEntriesGeneration
    guard let firstChunk = try? await writer.fetchUnclassifiedInputs(cutoffDate: cutoffDate, limit: chunkSize),
      !firstChunk.isEmpty
    else {
      if !Task.isCancelled { await reportProgress(.outcome(nil)) }
      return .completed(0)
    }
    // A cloud provider reads its key from the Keychain when it is built.
    guard !Task.isCancelled else { return .cancelled }
    let provider = providerFactory()
    do {
      try await provider.validate(categories: categories)
      try Task.checkCancellation()
    } catch { return await abort(error, completed: 0) }
    guard await provider.isAvailable else {
      if !Task.isCancelled { await reportProgress(.outcome(provider.unavailableAbort)) }
      return .aborted(.poll, completed: 0)
    }
    let supportedLanguages = await provider.supportedLanguageCodes
    var remaining = (try? await writer.countUnclassifiedEntries(cutoffDate: cutoffDate)) ?? firstChunk.count
    var completed = 0
    var reportedCompleted = 0
    // An entry whose write fails stays unclassified and returns in the next
    // chunk fetch. Skip attempted IDs so the drain ends and the next poll retries.
    var attemptedIDs = Set<Int>()
    var failedIDs: [Int] = []
    var hasProviderSuccess = false
    var skippedFailure: (any Error)?
    // A cancelled drain and a background drain must leave `failures` unchanged.
    defer {
      if !Task.isCancelled, !isBackgroundDrain {
        failures.record(failedIDs: failedIDs, anotherEntrySucceeded: hasProviderSuccess)
      }
    }
    let drainStart = now()
    var hasSentRequest = false
    var providerClassified = 0
    defer {
      if hasSentRequest {
        logDrainSummary(
          drainSummary(
            concurrency: provider.maximumConcurrentRequests, classified: providerClassified, duration: now() - drainStart))
      }
    }
    var lastProgress = drainStart
    await reportProgress(progressSnapshot(completed: 0, remaining: remaining, provider: provider.name))
    var chunk = firstChunk
    while !chunk.isEmpty, !Task.isCancelled {
      let pending = chunk.filter { !attemptedIDs.contains($0.entryID) }
      if pending.isEmpty { break }
      let recordLabels: [Int: String]
      do {
        recordLabels = try await categoryCloud?.labels(for: pending.map(\.entryID)) ?? [:]
      } catch {
        if !Task.isCancelled {
          let cause = error as NSError
          Self.logger.error(
            "The fetch of categories from iCloud failed: \(cause.domain, privacy: .public) \(cause.code, privacy: .public) \(String(describing: error), privacy: .private)"
          )
        }
        return await abort(CategoryCloudFetchFailure(), completed: completed, reportedCompleted: reportedCompleted)
      }
      let ordered = pending.filter { !failures.sendsLast($0.entryID) } + pending.filter { failures.sendsLast($0.entryID) }
      let drainFailures = failures
      var stopError: (any Error)?
      // A nil outcome is the end of an iCloud save.
      await withTaskGroup(of: EntryOutcome?.self) { group in
        var unsent = ordered[...]
        var inFlight = 0
        while true {
          // A sync that stores new entries stops the sends: the queue is
          // fetched again, so the newest pending entry goes next.
          while stopError == nil, !Task.isCancelled, inFlight < provider.maximumConcurrentRequests, let input = unsent.first,
            await writer.storedEntriesGeneration == storedGeneration
          {
            unsent.removeFirst()
            attemptedIDs.insert(input.entryID)
            // A record label that the device does not hold is ignored.
            let recordLabel = recordLabels[input.entryID].flatMap { categoryLabels.contains($0) ? $0 : nil }
            group.addTask {
              await classifyEntry(
                input, recordLabel: recordLabel, provider: provider, supportedLanguages: supportedLanguages,
                categories: categories, failures: drainFailures)
            }
            inFlight += 1
          }
          guard let finished = await group.next() else { break }
          guard let outcome = finished else {
            inFlight -= 1
            continue
          }
          // The save is a separate task, so a slow save does not delay the
          // skip rule. It keeps the place of its entry in the window.
          var isSaving = false
          if let record = outcome.unsavedRecord, let categoryCloud {
            isSaving = group.addTaskUnlessCancelled {
              await save(record, to: categoryCloud)
              return nil
            }
          }
          if !isSaving { inFlight -= 1 }
          if outcome.hasSentRequest { hasSentRequest = true }
          if outcome.hasProviderSuccess {
            hasProviderSuccess = true
            skippedFailure = nil
          }
          if let error = outcome.stoppingError, stopError == nil {
            if (error as? any ClassificationFailure)?.isSkippable == true {
              failedIDs.append(outcome.entryID)
              if skippedFailure == nil {
                skippedFailure = error
                Self.logger.error(
                  "Classification provider '\(provider.name, privacy: .public)' skipped entry \(outcome.entryID, privacy: .private): \(String(describing: error), privacy: .private)"
                )
                continue
              }
            }
            stopError = error
            // Keep reading the outcomes: an entry in flight can have a
            // committed result, which must count.
            group.cancelAll()
          }
          guard outcome.isCommitted else { continue }
          completed += 1
          remaining = max(0, remaining - 1)
          if outcome.hasProviderSuccess { providerClassified += 1 }
          let instant = now()
          // Report at most once per 200 ms: every report hops to MainActor.
          if !Task.isCancelled, instant - lastProgress >= .milliseconds(200) {
            await reportProgress(progressSnapshot(completed: completed, remaining: remaining, provider: provider.name))
            // The engine drops the report of a cancelled task.
            if !Task.isCancelled { reportedCompleted = completed }
            lastProgress = instant
          }
        }
      }
      if let stopError {
        if stopError is any ClassificationFailure { logBatchAbort(stopError, provider: provider.name, completed: completed) }
        return await abort(stopError, completed: completed, reportedCompleted: reportedCompleted)
      }
      guard !Task.isCancelled else { break }
      storedGeneration = await writer.storedEntriesGeneration
      chunk = (try? await writer.fetchUnclassifiedInputs(cutoffDate: cutoffDate, limit: chunkSize)) ?? []
      // Count pending entries only at a chunk boundary, never per entry: each
      // count is a SQLite query on the writer actor (STACK.md § 4).
      remaining = (try? await writer.countUnclassifiedEntries(cutoffDate: cutoffDate)) ?? chunk.count
    }
    if Task.isCancelled {
      return await cancelledBatch(completed: completed, reportedCompleted: reportedCompleted)
    }
    if let skippedFailure, !hasProviderSuccess {
      logBatchAbort(skippedFailure, provider: provider.name, completed: completed)
      return await abort(skippedFailure, completed: completed, reportedCompleted: reportedCompleted)
    }
    await reportProgress(progressSnapshot(completed: completed, remaining: remaining, provider: provider.name))
    if Task.isCancelled {
      return await cancelledBatch(completed: completed, reportedCompleted: reportedCompleted)
    }
    await reportProgress(.outcome(nil))
    return .completed(completed)
  }

  /// What one entry of the drain did.
  private struct EntryOutcome: Sendable {
    let entryID: Int
    var hasSentRequest = false
    /// The provider returned a category, also when its write then failed.
    var hasProviderSuccess = false
    var isCommitted = false
    /// The committed result, unless it came from iCloud.
    var unsavedRecord: CategoryRecord?
    /// A cancellation, or a failure with a batch abort. The entry stays pending.
    var stoppingError: (any Error)?
  }

  /// Classifies one entry and commits the result. Changes no state of the
  /// drain, because entries run in parallel.
  private func classifyEntry(
    _ input: ClassificationInput, recordLabel: String?, provider: any ClassificationProvider, supportedLanguages: Set<String>?,
    categories: [CategoryDefinition], failures: TransientEntryFailures
  ) async -> EntryOutcome {
    var outcome = EntryOutcome(entryID: input.entryID)
    let result: ClassificationResult
    if let recordLabel {
      result = ClassificationResult(entryID: input.entryID, categoryLabel: recordLabel)
    } else if failures.requiresFallback(input.entryID) {
      if isBackgroundDrain { return outcome }
      let strikes = failures.strikes(for: input.entryID)
      Self.logger.notice(
        "Entry \(input.entryID, privacy: .private) takes the uncategorized fallback after \(strikes, privacy: .public) counted drains with a transient failure from provider '\(provider.name, privacy: .public)'"
      )
      result = ClassificationResult(entryID: input.entryID, categoryLabel: uncategorizedLabel)
    } else if shouldSkipClassification(title: input.title, body: input.body) {
      result = ClassificationResult(entryID: input.entryID, categoryLabel: uncategorizedLabel)
    } else if let supportedLanguages,
      !supportedLanguages.contains(detectLanguage("\(input.title) \(input.body.prefix(500))"))
    {
      if isBackgroundDrain { return outcome }
      result = ClassificationResult(entryID: input.entryID, categoryLabel: uncategorizedLabel)
    } else {
      outcome.hasSentRequest = true
      do {
        let response = try await provider.classify(
          title: input.title, body: input.body, source: input.source, categories: categories)
        try Task.checkCancellation()
        result = try resolveClassification(response, input: input, categories: categories)
        outcome.hasProviderSuccess = true
      } catch {
        if Task.isCancelled {
          outcome.stoppingError = CancellationError()
          return outcome
        }
        let failure = error as? any ClassificationFailure
        if error is CancellationError || (error as? URLError)?.code == .cancelled || failure?.batchAbort != nil {
          outcome.stoppingError = error
          return outcome
        }
        let label = failure?.publicLogLabel ?? String(describing: type(of: error))
        if isBackgroundDrain {
          Self.logger.notice(
            "Entry \(input.entryID, privacy: .private) stays pending after a per-entry failure in a background drain: \(label, privacy: .public)"
          )
          return outcome
        }
        Self.logger.notice(
          "Entry \(input.entryID, privacy: .private) takes the uncategorized fallback after a per-entry failure from provider '\(provider.name, privacy: .public)': \(label, privacy: .public)"
        )
        result = ClassificationResult(entryID: input.entryID, categoryLabel: uncategorizedLabel)
      }
    }
    do {
      try Task.checkCancellation()
      try await writer.applyClassification(entryID: result.entryID, result: result)
    } catch {
      if Task.isCancelled || error is CancellationError { outcome.stoppingError = CancellationError() }
      return outcome
    }
    outcome.isCommitted = true
    if recordLabel == nil {
      outcome.unsavedRecord = CategoryRecord(entryID: input.entryID, publishedAt: input.publishedAt, label: result.categoryLabel)
    }
    return outcome
  }

  /// One save; a failed save is logged and never retried.
  private func save(_ record: CategoryRecord, to cloud: any CategoryCloudStore) async {
    do {
      try await cloud.save(record)
    } catch {
      guard !Task.isCancelled else { return }
      let cause = error as NSError
      Self.logger.error(
        "The save of the category of entry \(record.entryID, privacy: .private) to iCloud failed: \(cause.domain, privacy: .public) \(cause.code, privacy: .public) \(String(describing: error), privacy: .private)"
      )
    }
  }

  private func progressSnapshot(completed: Int, remaining: Int, provider: String) -> ProgressSnapshot {
    ProgressSnapshot(
      isClassifying: true, progress: "Categorizing \(completed)/\(completed + remaining) (\(provider))", classifiedCount: completed,
      totalToClassify: completed + remaining)
  }

  private func cancelledBatch(completed: Int, reportedCompleted: Int) async -> ClassificationBatchOutcome {
    if completed > reportedCompleted { await reportCommittedResults() }
    await reportProgress(.terminal)
    return .cancelled
  }

  private func logBatchAbort(_ error: any Error, provider: String, completed: Int) {
    Self.logger.error(
      "Classification provider '\(provider, privacy: .public)' aborted the batch after \(completed, privacy: .public) entries: \(String(describing: error), privacy: .private)"
    )
  }

  private func abort(_ error: any Error, completed: Int, reportedCompleted: Int = 0) async -> ClassificationBatchOutcome {
    if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
      return await cancelledBatch(completed: completed, reportedCompleted: reportedCompleted)
    }
    let failure = error as? any ClassificationFailure
    if completed > 0 {
      await reportProgress(
        ProgressSnapshot(
          isClassifying: true, progress: "Categorized \(completed) articles",
          classifiedCount: completed, totalToClassify: completed))
      if Task.isCancelled {
        return await cancelledBatch(completed: completed, reportedCompleted: reportedCompleted)
      }
    }
    await reportProgress(.outcome(failure?.batchAbort ?? .providerUnavailable))
    return .aborted(failure?.retryDisposition ?? .poll, completed: completed)
  }
}

nonisolated func resolveClassification(
  _ result: ProviderClassificationResult, input: ClassificationInput, categories: [CategoryDefinition]
) throws -> ClassificationResult {
  let validLabels = Set(categories.map(\.label))
  switch result {
  case .choice(let category):
    guard validLabels.contains(category) || category == uncategorizedLabel else {
      throw VercelClassificationError.invalidResponse
    }
    return ClassificationResult(entryID: input.entryID, categoryLabel: category)
  case .generative(let category, let confidence):
    let label = validLabels.contains(category) ? category : uncategorizedLabel
    let gatedLabel = applyConfidenceGate(label: label, llmConfidence: confidence)
    return ClassificationResult(entryID: input.entryID, categoryLabel: gatedLabel)
  }
}

// MARK: - Pure classification helpers (nonisolated, testable)

/// `classified` counts only the entries that the provider classified.
nonisolated func drainSummary(concurrency: Int, classified: Int, duration: Duration) -> String {
  let seconds = duration / .seconds(1)
  let rate = String(format: "%.2f", Double(classified) / seconds)
  return
    "Drain ended: concurrency \(concurrency), classified \(classified), duration \(String(format: "%.1f", seconds)) s, \(rate) articles/s"
}

/// Build LLM system instructions from category definitions.
nonisolated func buildClassificationInstructions(from categories: [CategoryDefinition]) -> String {
  var lines: [String] = []
  for category in categories {
    lines.append("- \(category.label): \(category.description)")
  }
  lines.append(
    "- \(uncategorizedLabel): Use only when no other category clearly matches."
  )
  let categoryDescriptions = lines.joined(separator: "\n")

  return """
    Assign the single best matching category to this article. \
    Choose exactly one category — the most specific match with clear evidence. \
    Only use uncategorized when no other category fits.

    Categories:
    \(categoryDescriptions)
    """
}

/// Returns true when an article has no meaningful content to classify.
nonisolated func shouldSkipClassification(title: String, body: String) -> Bool {
  title == "Untitled" && body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
}

/// Minimum confidence threshold for accepting a classification. Below this, assign "Uncategorized".
nonisolated let confidenceThreshold = 0.3

/// Apply the confidence gate: a category below the threshold falls back to
/// uncategorized.
nonisolated func applyConfidenceGate(label: String, llmConfidence: Double) -> String {
  llmConfidence < confidenceThreshold ? uncategorizedLabel : label
}
