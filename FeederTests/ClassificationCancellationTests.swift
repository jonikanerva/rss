import Foundation
import Testing

@testable import Feeder

@MainActor
/// The time limit only guards against a hang: `waitForDelays(_:)` and
/// `waitForCalls(_:)` have no wall-clock limit of their own.
@Suite("Classification cancellation and retry timelines", .timeLimit(.minutes(1)))
struct ClassificationCancellationTests {
  private func fixture(entryCount: Int = 3) async throws -> DataWriter {
    let writer = try await DataWriterTestSupport.makeWriter()
    try await writer.addCategory(label: "tech", displayName: "Tech", description: "Technology", sortOrder: 0)
    try await writer.addCategory(label: uncategorizedLabel, displayName: "Uncategorized", description: "Fallback", sortOrder: 1)
    try await writer.syncFeeds([FeedbinFixtures.subscription()])
    let date = ISO8601DateFormatter().string(from: Date())
    let ids = Array(1001..<(1001 + entryCount))
    let entries = try ids.map {
      try FeedbinFixtures.entry(id: $0, title: "An article", content: "<p>Some article text</p>", published: date)
    }
    _ = try await writer.persistEntries(entries, unreadIDs: Set(ids))
    return writer
  }

  private func cloudProvider(
    _ script: [Result<ClassificationHTTPResponse, URLError>], retryClock: ClassificationSleepRecorder
  ) -> (any ClassificationProvider, ClassificationTransportRecorder) {
    let transport = ClassificationTransportRecorder(script: script)
    let provider = VercelClassificationProvider(
      apiKey: "fake", send: { try await transport.send($0) }, sleep: { try await retryClock.sleep($0) })
    return (provider, transport)
  }

  private func runOneBatch(
    _ writer: DataWriter, provider: any ClassificationProvider
  ) async -> (ClassificationBatchOutcome, [ProgressSnapshot]) {
    let recorder = SnapshotRecorder()
    let runner = ClassificationRunner(writer: writer, providerFactory: { provider }, reportProgress: { await recorder.record($0) })
    let outcome = await runner.runOneBatch(cutoffDate: .distantPast)
    return (outcome, await recorder.snapshots)
  }

  private func expectPending(_ writer: DataWriter, id: Int = 1001) async throws {
    let entry = try #require(await writer.fetchEntrySnapshot(feedbinEntryID: id))
    #expect(!entry.isClassified)
    #expect(entry.primaryCategory != uncategorizedLabel)
  }

  @Test
  func cancelledActorCallsCannotApplyOrResetAnyFields() async throws {
    let writer = try await fixture()
    // 1001 stays pending, so an uncancelled apply would change its fields.
    for id in 1002...1003 {
      try await writer.applyClassification(entryID: id, result: .init(entryID: id, categoryLabel: "tech"))
    }
    var initial: [Int: EntrySnapshot] = [:]
    for id in 1001...1003 { initial[id] = try await writer.fetchEntrySnapshot(feedbinEntryID: id) }
    let apply = Task { @MainActor in
      try await writer.applyClassification(entryID: 1001, result: .init(entryID: 1001, categoryLabel: uncategorizedLabel))
    }
    apply.cancel()
    await #expect(throws: CancellationError.self) { try await apply.value }
    let reset = Task { @MainActor in try await writer.resetClassification() }
    reset.cancel()
    await #expect(throws: CancellationError.self) { try await reset.value }
    for id in 1001...1003 {
      let entry = try #require(await writer.fetchEntrySnapshot(feedbinEntryID: id))
      #expect(entry == initial[id])
    }
  }

  @Test
  func localPreflightFailureKeepsExistingAssignments() async throws {
    let writer = try await fixture()
    let provider = FakeClassificationProvider()
    let engine = ClassificationEngine(providerFactoryOverride: { provider })
    await engine.classifyUnclassified(writer: writer)
    for error in [VercelClassificationError.needsKey, .invalidCategories, .inputTooLarge] {
      await provider.configureValidation(error)
      await engine.reclassifyAll(writer: writer)
      #expect(engine.lastAbort == error.batchAbort)
      for id in 1001...1003 { #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: id)?.primaryCategory == "tech") }
    }
    #expect(await provider.callCount == 3)
  }

  @Test(arguments: [false, true])
  func missingKeyAbortsWithoutRequestsOrWrites(reclassifyAll: Bool) async throws {
    let writer = try await fixture()
    try await writer.applyClassification(entryID: 1001, result: .init(entryID: 1001, categoryLabel: "tech"))
    let transport = ClassificationTransportRecorder(data: Data())
    // Keep the real provider: this test pins the abort from its `validate(categories:)`.
    let provider = VercelClassificationProvider(apiKey: "", send: { try await transport.send($0) })
    if reclassifyAll {
      let engine = ClassificationEngine(providerFactoryOverride: { provider })
      await engine.reclassifyAll(writer: writer)
      #expect(engine.lastAbort == .needsKey)
    } else {
      let (outcome, snapshots) = await runOneBatch(writer, provider: provider)
      switch outcome {
      case .aborted(.blocked, completed: 0): break
      default: Issue.record("Expected a blocked abort with no completed entries, got \(outcome)")
      }
      #expect(snapshots.filter(\.ownsAbort).map(\.abort) == [.needsKey])
    }
    #expect(await transport.requests.isEmpty)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 1001)?.primaryCategory == "tech")
    for id in 1002...1003 { try await expectPending(writer, id: id) }
  }

  // MARK: - Committed results of a cancelled batch

  /// Run one batch with a slow provider and cancel it after `calls` provider
  /// calls started. Returns the committed-result signals and the progress
  /// snapshots.
  private func cancelBatch(afterCalls calls: Int) async throws -> (signals: Int, snapshots: [ProgressSnapshot], writer: DataWriter) {
    let writer = try await fixture()
    let provider = FakeClassificationProvider()
    await provider.configureDelay(.milliseconds(50))
    let recorder = SnapshotRecorder()
    let signals = CommitSignalCounter()
    let runner = ClassificationRunner(
      writer: writer, providerFactory: { provider }, reportProgress: { await recorder.record($0) },
      reportCommittedResults: { await signals.increment() })
    let batch = Task { await runner.runOneBatch(cutoffDate: .distantPast) }
    await provider.waitForCalls(calls)
    batch.cancel()
    _ = await batch.value
    return (await signals.count, await recorder.snapshots, writer)
  }

  /// The batch commits one result and is cancelled during the next call. No
  /// progress report or only an earlier one carried the result, so the
  /// committed-result signal reports it.
  @Test
  func cancelledBatchSignalsAResultThatNoReportCarried() async throws {
    let (signals, snapshots, writer) = try await cancelBatch(afterCalls: 2)

    var classified = 0
    for id in 1001...1003 where try await writer.fetchEntrySnapshot(feedbinEntryID: id)?.isClassified == true {
      classified += 1
    }
    #expect(classified == 1)
    let reported = snapshots.filter(\.isClassifying).map(\.classifiedCount).max() ?? 0
    #expect(signals == 1 || reported >= 1, "signals: \(signals), reported: \(reported)")
    #expect(snapshots.last?.isClassifying == false)
  }

  /// The engine drops a report that arrives after its task was replaced. A
  /// replacement during the first progress report hides that report, so the
  /// committed-result signal must carry the result.
  @Test
  func droppedProgressReportStillSignalsTheCommittedResult() async throws {
    let writer = try await fixture()
    let provider = FakeClassificationProvider()
    await provider.configureDelay(.milliseconds(300))
    let engine = ReplacingProgressReceiver()
    let signals = CommitSignalCounter()
    let runner = ClassificationRunner(
      writer: writer, providerFactory: { provider }, reportProgress: { await engine.receive($0) },
      reportCommittedResults: { await signals.increment() })
    let batch = Task { await runner.runOneBatch(cutoffDate: .distantPast) }
    await engine.attach(batch)
    _ = await batch.value

    var classified = 0
    for id in 1001...1003 where try await writer.fetchEntrySnapshot(feedbinEntryID: id)?.isClassified == true {
      classified += 1
    }
    let carried = await engine.accepted.filter(\.isClassifying).map(\.classifiedCount).max() ?? 0
    #expect(classified >= 1)
    #expect(carried == 0)
    #expect(await signals.count == 1)
  }

  @Test
  func cancelledBatchWithNoCommitSendsNoSignal() async throws {
    let (signals, _, writer) = try await cancelBatch(afterCalls: 1)

    #expect(signals == 0)
    for id in 1001...1003 { try await expectPending(writer, id: id) }
  }

  /// A cancel before the provider setup ends the batch: a cloud provider reads
  /// no key and sends no request.
  @Test
  func cancelledBatchBuildsNoProvider() async throws {
    let writer = try await fixture()
    let provider = FakeClassificationProvider()
    let built = AtomicFlag()
    let runner = ClassificationRunner(
      writer: writer,
      providerFactory: {
        built.set()
        return provider
      }, reportProgress: { _ in })

    let outcome = await Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return await runner.runOneBatch(cutoffDate: .distantPast)
    }.value

    #expect(outcome.isCancelled)
    #expect(!built.isSet)
    #expect(await provider.callCount == 0)
    for id in 1001...1003 { try await expectPending(writer, id: id) }
  }

  // MARK: - Missing keys

  @Test
  func missingKeyWaitsForTheHourlyRecheckWithoutRequests() async throws {
    let writer = try await fixture()
    let transport = ClassificationTransportRecorder(data: Data())
    let provider = VercelClassificationProvider(apiKey: "", send: { try await transport.send($0) })
    let clock = ClassificationSleepRecorder()
    let engine = ClassificationEngine(providerFactoryOverride: { provider }, sleep: { try await clock.sleep($0) })
    engine.startContinuousClassification(writer: writer)
    await clock.waitForDelays(1)
    #expect(await clock.delays == [.seconds(3600)])
    #expect(engine.lastAbort == .needsKey)
    #expect(await transport.requests.isEmpty)
    for id in 1001...1003 { try await expectPending(writer, id: id) }
    engine.stopContinuousClassification()
  }

  @Test
  func configurationChangeEndsTheMissingKeyWait() async throws {
    let writer = try await fixture()
    let provider = FakeClassificationProvider()
    await provider.configureValidation(.needsKey)
    let clock = ClassificationSleepRecorder()
    let engine = ClassificationEngine(providerFactoryOverride: { provider }, sleep: { try await clock.sleep($0) })
    engine.startContinuousClassification(writer: writer)
    await clock.waitForDelays(1)
    #expect(await clock.delays == [.seconds(3600)])
    #expect(engine.lastAbort == .needsKey)
    #expect(await provider.callCount == 0)
    await provider.configureValidation(nil)
    engine.configurationChanged(writer: writer)
    await clock.waitForDelays(2)
    #expect(await clock.delays == [.seconds(3600), .seconds(2)])
    #expect(engine.lastAbort == nil)
    for id in 1001...1003 { #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: id)?.primaryCategory == "tech") }
    engine.stopContinuousClassification()
  }

  enum BrokenDefinition: CaseIterable {
    case blankLabel
    case oversizedDescription

    var abort: ClassificationAbortReason {
      switch self {
      case .blankLabel: .invalidCategories
      case .oversizedDescription: .inputTooLarge
      }
    }

    func apply(_ writer: DataWriter) async throws {
      switch self {
      case .blankLabel:
        try await writer.addCategory(label: " ", displayName: "Blank", description: "Blank label", sortOrder: 2)
      case .oversizedDescription:
        try await writer.updateCategoryFields(
          label: "tech", displayName: "Tech", description: String(repeating: "x", count: 30_000))
      }
    }

    func fix(_ writer: DataWriter) async throws {
      switch self {
      case .blankLabel: try await writer.deleteCategory(label: " ")
      case .oversizedDescription:
        try await writer.updateCategoryFields(label: "tech", displayName: "Tech", description: "Technology")
      }
    }
  }

  @Test(arguments: BrokenDefinition.allCases)
  func categoryFixEndsTheBlockedDefinitionWait(_ broken: BrokenDefinition) async throws {
    let writer = try await fixture()
    try await broken.apply(writer)
    let answer =
      #"{"answers":[{"type":"choice","name":"category","choice":"tech","probabilities":[{"value":"tech","probability":0.9},{"value":"uncategorized","probability":0.1}]}]}"#
    let transport = ClassificationTransportRecorder(data: Data(answer.utf8))
    let provider = VercelClassificationProvider(apiKey: "fake", send: { try await transport.send($0) })
    let clock = ClassificationSleepRecorder()
    let engine = ClassificationEngine(providerFactoryOverride: { provider }, sleep: { try await clock.sleep($0) })
    engine.startContinuousClassification(writer: writer)
    await clock.waitForDelays(1)
    #expect(await clock.delays == [.seconds(3600)])
    #expect(engine.lastAbort == broken.abort)
    #expect(await transport.requests.isEmpty)
    for id in 1001...1003 { try await expectPending(writer, id: id) }
    try await broken.fix(writer)
    engine.configurationChanged(writer: writer)
    await clock.waitForDelays(2)
    #expect(await clock.delays == [.seconds(3600), .seconds(2)])
    #expect(engine.lastAbort == nil)
    #expect(await transport.requests.count == 3)
    for id in 1001...1003 { #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: id)?.primaryCategory == "tech") }
    engine.stopContinuousClassification()
  }

  // MARK: - Unreadable keys

  @Test
  func unreadableKeyBlocksTheBatchBeforeAnyProgress() async throws {
    let writer = try await fixture()
    let (outcome, snapshots) = await runOneBatch(writer, provider: UnreadableKeyClassificationProvider(name: "Vercel AI Gateway"))
    switch outcome {
    case .aborted(.blocked, completed: 0): break
    default: Issue.record("Expected a blocked abort with no completed entries, got \(outcome)")
    }
    #expect(snapshots.filter(\.ownsAbort).map(\.abort) == [.keyUnreadable])
    let reportedProgress = snapshots.contains(where: \.isClassifying)
    #expect(!reportedProgress)
    for id in 1001...1003 { try await expectPending(writer, id: id) }
  }

  @Test
  func unreadableKeyWaitsForTheHourlyRecheck() async throws {
    let writer = try await fixture()
    let clock = ClassificationSleepRecorder()
    let engine = ClassificationEngine(
      providerFactoryOverride: { UnreadableKeyClassificationProvider(name: "Vercel AI Gateway") }, sleep: { try await clock.sleep($0) })
    engine.startContinuousClassification(writer: writer)
    await clock.waitForDelays(1)
    #expect(await clock.delays == [.seconds(3600)])
    #expect(engine.lastAbort == .keyUnreadable)
    for id in 1001...1003 { try await expectPending(writer, id: id) }
    engine.stopContinuousClassification()
  }

  @Test
  func unreadableKeyKeepsExistingAssignmentsOnReclassify() async throws {
    let writer = try await fixture()
    for id in 1001...1003 {
      try await writer.applyClassification(entryID: id, result: .init(entryID: id, categoryLabel: "tech"))
    }
    let engine = ClassificationEngine(providerFactoryOverride: { UnreadableKeyClassificationProvider(name: "Vercel AI Gateway") })
    await engine.reclassifyAll(writer: writer)
    #expect(engine.lastAbort == .keyUnreadable)
    for id in 1001...1003 { #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: id)?.primaryCategory == "tech") }
  }

  @Test
  func cancelledProviderResultNeverPersists() async throws {
    let writer = try await fixture()
    let provider = FakeClassificationProvider()
    await provider.configureDelay(.seconds(5))
    let engine = ClassificationEngine(providerFactoryOverride: { provider })
    engine.startContinuousClassification(writer: writer)
    await provider.waitForCalls(1)
    engine.stopContinuousClassification()
    await engine.waitForClassificationTask()
    for id in 1001...1003 { #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: id)?.isClassified == false) }
    #expect(!engine.isClassifying)
  }

  /// While classification waits on a missing key, an exhausted budget, or a
  /// service failure, every new article shows in All Articles newest first and
  /// in no category. The fixed provider then assigns each article, and All
  /// Articles keeps its order.
  @Test(arguments: [
    VercelClassificationError.needsKey, .http(402, retryAfter: nil), .http(503, retryAfter: nil),
  ])
  func newArticlesStayReadableInAllArticlesWhileClassificationWaits(_ failure: VercelClassificationError) async throws {
    let writer = try await fixture()
    let reader = await DataWriterTestSupport.makeReader(sharing: writer)
    let provider = FakeClassificationProvider()
    if case .needsKey = failure {
      await provider.configureValidation(failure)
    } else {
      await provider.configureErrors(failure, count: Int.max)
    }
    let engine = ClassificationEngine(providerFactoryOverride: { provider })
    await engine.classifyUnclassified(writer: writer)
    #expect(engine.lastAbort == failure.batchAbort)
    let timeline = { (scope: EntryScope) in
      try await reader.fetchEntrySections(
        scope: scope, showRead: false, cutoffDate: .distantPast, window: .firstPage(limit: 100)
      ).sections.flatMap(\.rows).map(\.feedbinEntryID)
    }
    #expect(try await timeline(.all) == [1003, 1002, 1001])
    #expect(try await timeline(.category("tech")).isEmpty)
    #expect(try await reader.fetchUnreadCountsSnapshot(cutoffDate: .distantPast).totalUnread == 3)

    await provider.configureValidation(nil)
    await provider.configureErrors(failure, count: 0)
    await engine.classifyUnclassified(writer: writer)
    #expect(try await timeline(.category("tech")) == [1003, 1002, 1001])
    #expect(try await timeline(.all) == [1003, 1002, 1001])
  }

  /// A cancelled reclassification keeps every previous category, so the
  /// category timeline stays readable. The next drain replaces the results.
  @Test
  func cancelledReclassificationKeepsPreviousCategoriesReadable() async throws {
    let writer = try await fixture()
    let reader = await DataWriterTestSupport.makeReader(sharing: writer)
    let provider = FakeClassificationProvider()
    let engine = ClassificationEngine(providerFactoryOverride: { provider })
    await engine.classifyUnclassified(writer: writer)
    let timeline = {
      try await reader.fetchEntrySections(
        scope: .category("tech"), showRead: false, cutoffDate: .distantPast,
        window: .firstPage(limit: 100)
      ).allEntryIDs
    }
    let before = try await timeline()
    #expect(before.count == 3)

    await provider.configureDelay(.seconds(5))
    let reclassify = Task { await engine.reclassifyAll(writer: writer) }
    await provider.waitForCalls(4)
    reclassify.cancel()
    await reclassify.value

    for id in 1001...1003 {
      let entry = try #require(await writer.fetchEntrySnapshot(feedbinEntryID: id))
      #expect(!entry.isClassified)
      #expect(entry.primaryCategory == "tech")
    }
    #expect(try await timeline() == before)

    await provider.configureDelay(.zero)
    await engine.classifyUnclassified(writer: writer)
    for id in 1001...1003 { #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: id)?.isClassified == true) }
    #expect(try await timeline() == before)
  }

  @Test
  func rapidConfigurationChangesOnlyRunTheLatestReplacement() async throws {
    let writer = try await fixture()
    let provider = FakeClassificationProvider()
    await provider.configureDelay(.seconds(5))
    let clock = ClassificationSleepRecorder()
    let engine = ClassificationEngine(providerFactoryOverride: { provider }, sleep: { try await clock.sleep($0) })
    engine.startContinuousClassification(writer: writer)
    await provider.waitForCalls(1)
    await provider.configureDelay(.zero)
    engine.configurationChanged(writer: writer)
    engine.configurationChanged(writer: writer)
    engine.configurationChanged(writer: writer)
    // The loop records its wait only after the drain reports its last snapshot.
    await clock.waitForDelays(1)
    #expect(await clock.delays == [.seconds(2)])
    #expect(await provider.callCount == 4)
    #expect(!engine.isClassifying)
    for id in 1001...1003 { #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: id)?.isClassified == true) }
    engine.stopContinuousClassification()
    #expect(engine.lastAbort == nil)
  }

  @Test
  func malformedResponseLeavesTheWholeDrainPending() async throws {
    let writer = try await fixture()
    let recorder = ClassificationTransportRecorder(data: Data("{}".utf8))
    let provider = VercelClassificationProvider(apiKey: "fake", send: { try await recorder.send($0) })
    let engine = ClassificationEngine(providerFactoryOverride: { provider })
    await engine.classifyUnclassified(writer: writer)
    #expect(await recorder.requests.count == 1)
    #expect(engine.lastAbort == .invalidResponse)
    for id in 1001...1003 { #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: id)?.isClassified == false) }
  }

  @Test
  func exhaustedBudgetPausesWithoutPersistingFallback() async throws {
    let writer = try await fixture()
    let recorder = ClassificationTransportRecorder(data: Data(), status: 402)
    let provider = VercelClassificationProvider(apiKey: "fake", send: { try await recorder.send($0) })
    let engine = ClassificationEngine(providerFactoryOverride: { provider })
    await engine.classifyUnclassified(writer: writer)
    #expect(await recorder.requests.count == 1)
    #expect(engine.lastAbort == .quotaExhausted)
    #expect(engine.lastAbortProvider != nil)
    #expect(VercelClassificationError.http(402, retryAfter: nil).retryDisposition == .blocked)
    for id in 1001...1003 { #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: id)?.isClassified == false) }
  }

  @Test
  func deterministicFailureWaitsUntilManualRetryWithoutReset() async throws {
    let writer = try await fixture()
    let provider = FakeClassificationProvider()
    await provider.configureErrors(VercelClassificationError.http(401, retryAfter: nil), count: 1, afterSuccesses: 1)
    let clock = ClassificationSleepRecorder()
    let engine = ClassificationEngine(providerFactoryOverride: { provider }, sleep: { try await clock.sleep($0) })
    engine.startContinuousClassification(writer: writer)
    await clock.waitForDelays(1)
    #expect(await provider.callCount == 2)
    #expect(await clock.delays == [.seconds(3600)])
    #expect(engine.lastAbort == .keyRejected)
    #expect(engine.lastBatchClassifiedCount == 1)
    await engine.classifyUnclassified(writer: writer)
    #expect(await provider.callCount == 4)
    for id in 1001...1003 { #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: id)?.isClassified == true) }
    engine.stopContinuousClassification()
  }

  @Test
  func keyRejectionKeepsEarlierResultsAndWaitsForManualRetry() async throws {
    let writer = try await fixture()
    let provider = FakeClassificationProvider()
    await provider.configureErrors(VercelClassificationError.http(401, retryAfter: nil), count: 1, afterSuccesses: 1)
    let clock = ClassificationSleepRecorder()
    let engine = ClassificationEngine(providerFactoryOverride: { provider }, sleep: { try await clock.sleep($0) })
    engine.startContinuousClassification(writer: writer)
    await clock.waitForDelays(1)
    #expect(await clock.delays == [.seconds(3600)])
    #expect(await provider.callCount == 2)
    #expect(engine.lastAbort == .keyRejected)
    #expect(engine.lastBatchClassifiedCount == 1)
    var classified = 0
    for id in 1001...1003 where try await writer.fetchEntrySnapshot(feedbinEntryID: id)?.isClassified == true {
      classified += 1
    }
    #expect(classified == 1)
    await engine.classifyUnclassified(writer: writer)
    for id in 1001...1003 { #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: id)?.isClassified == true) }
    engine.stopContinuousClassification()
  }

  @Test
  func perArticleRejectionKeepsTheDrainMoving() async throws {
    let writer = try await fixture()
    let provider = FakeClassificationProvider()
    await provider.configureErrors(AppleFMClassificationError.contextSizeExceeded, count: 1, afterSuccesses: 1)
    let clock = ClassificationSleepRecorder()
    let engine = ClassificationEngine(providerFactoryOverride: { provider }, sleep: { try await clock.sleep($0) })
    engine.startContinuousClassification(writer: writer)
    await clock.waitForDelays(1)
    #expect(await provider.callCount == 3)
    #expect(await clock.delays == [.seconds(2)])
    #expect(engine.lastAbort == nil)
    var uncategorized = 0
    var tech = 0
    for id in 1001...1003 {
      let entry = try #require(await writer.fetchEntrySnapshot(feedbinEntryID: id))
      #expect(entry.isClassified == true)
      if entry.primaryCategory == uncategorizedLabel { uncategorized += 1 }
      if entry.primaryCategory == "tech" { tech += 1 }
    }
    #expect(uncategorized == 1)
    #expect(tech == 2)
    engine.stopContinuousClassification()
  }

  @Test
  func continuousLoopKeepsBackoffAcrossFailedBatches() async throws {
    let writer = try await fixture()
    let provider = FakeClassificationProvider()
    // Each failed batch skips one article and stops at the second failure.
    await provider.configureErrors(VercelClassificationError.network(.notConnectedToInternet), count: 14)
    let clock = ClassificationSleepRecorder(immediateDelays: 7)
    let engine = ClassificationEngine(providerFactoryOverride: { provider }, sleep: { try await clock.sleep($0) })
    engine.startContinuousClassification(writer: writer)
    // The eighth sleep blocks, so the loop stays parked while the test asserts.
    await clock.waitForDelays(8)
    let expected: [Duration] = [
      .seconds(10), .seconds(20), .seconds(40), .seconds(80), .seconds(160), .seconds(300), .seconds(300), .seconds(2),
    ]
    #expect(await clock.delays == expected)
    #expect(await provider.callCount == 17)
    #expect(engine.lastAbort == nil)
    engine.stopContinuousClassification()
  }

  @Test
  func configurationChangeInterruptsBackoff() async throws {
    let writer = try await fixture()
    let provider = FakeClassificationProvider()
    await provider.configureErrors(VercelClassificationError.network(.notConnectedToInternet), count: 2)
    let clock = ClassificationSleepRecorder()
    let engine = ClassificationEngine(providerFactoryOverride: { provider }, sleep: { try await clock.sleep($0) })
    engine.startContinuousClassification(writer: writer)
    await clock.waitForDelays(1)
    #expect(await clock.delays == [.seconds(10)])
    #expect(await provider.callCount == 2)
    engine.configurationChanged(writer: writer)
    await clock.waitForDelays(2)
    #expect(await clock.delays == [.seconds(10), .seconds(2)])
    #expect(await provider.callCount == 5)
    #expect(!engine.isClassifying)
    #expect(engine.lastAbort == nil)
    engine.stopContinuousClassification()
  }

  // MARK: - Request retry

  nonisolated private static let healableFailures: [Result<ClassificationHTTPResponse, URLError>] = [
    .success(.status(503)), .success(.status(408)), .success(.status(429)),
    .failure(URLError(.timedOut)), .failure(URLError(.networkConnectionLost)),
  ]

  @Test(arguments: ClassificationCancellationTests.healableFailures)
  func healedRequestFailureClassifiesWithoutABanner(_ failure: Result<ClassificationHTTPResponse, URLError>) async throws {
    let writer = try await fixture(entryCount: 1)
    let retryClock = ClassificationSleepRecorder(immediateDelays: .max)
    let loopClock = ClassificationSleepRecorder()
    let (provider, transport) = cloudProvider([failure, .success(VercelFixture.success)], retryClock: retryClock)
    let engine = ClassificationEngine(providerFactoryOverride: { provider }, sleep: { try await loopClock.sleep($0) })
    await engine.classifyUnclassified(writer: writer)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 1001)?.primaryCategory == "tech")
    #expect(engine.lastAbort == nil)
    #expect(engine.lastAbortWriteCount == 0)
    let requests = await transport.requests
    #expect(requests.count == 2)
    #expect(requests.first?.httpBody == requests.last?.httpBody)
    #expect(await retryClock.delays == [.seconds(2)])
    #expect(await loopClock.delays.isEmpty)
  }

  @Test(arguments: ClassificationCancellationTests.healableFailures)
  func requestRetryReportsNoSnapshotBetweenAttempts(_ failure: Result<ClassificationHTTPResponse, URLError>) async throws {
    let writer = try await fixture(entryCount: 1)
    let retryClock = ClassificationSleepRecorder(immediateDelays: .max)
    let (provider, _) = cloudProvider([failure, .success(VercelFixture.success)], retryClock: retryClock)
    let (outcome, snapshots) = await runOneBatch(writer, provider: provider)
    #expect(outcome.completedCount == 1)
    #expect(snapshots.filter(\.ownsAbort).map(\.abort) == [nil])
    let stopsOnlyAtTheEnd = snapshots.dropLast().allSatisfy(\.isClassifying)
    #expect(stopsOnlyAtTheEnd)
  }

  @Test
  func persistentServerErrorAbortsAfterThreeRequests() async throws {
    let writer = try await fixture(entryCount: 1)
    let retryClock = ClassificationSleepRecorder(immediateDelays: .max)
    let (provider, transport) = cloudProvider([.success(.status(503))], retryClock: retryClock)
    let (outcome, snapshots) = await runOneBatch(writer, provider: provider)
    #expect(outcome.abortDisposition == .transient(retryAfter: nil))
    #expect(snapshots.last?.ownsAbort == true)
    #expect(snapshots.last?.abort == .providerUnavailable)
    #expect(await transport.requests.count == 3)
    #expect(await retryClock.delays == [.seconds(2), .seconds(4)])
    try await expectPending(writer)
  }

  @Test
  func lostConnectionOnEveryAttemptKeepsTheEntryPending() async throws {
    let writer = try await fixture(entryCount: 1)
    let retryClock = ClassificationSleepRecorder(immediateDelays: .max)
    let (provider, transport) = cloudProvider([.failure(URLError(.networkConnectionLost))], retryClock: retryClock)
    let (outcome, snapshots) = await runOneBatch(writer, provider: provider)
    #expect(outcome.abortDisposition == .transient(retryAfter: nil))
    #expect(snapshots.last?.abort == .offline)
    #expect(await transport.requests.count == 3)
    #expect(await retryClock.delays == [.seconds(2), .seconds(4)])
    try await expectPending(writer)
  }

  @Test
  func repeatedTimeoutStopsAfterTwoRequests() async throws {
    let writer = try await fixture(entryCount: 1)
    let retryClock = ClassificationSleepRecorder(immediateDelays: .max)
    let (provider, transport) = cloudProvider([.failure(URLError(.timedOut))], retryClock: retryClock)
    let (outcome, snapshots) = await runOneBatch(writer, provider: provider)
    #expect(outcome.abortDisposition == .transient(retryAfter: nil))
    #expect(snapshots.last?.abort == .providerUnavailable)
    #expect(await transport.requests.count == 2)
    #expect(await retryClock.delays == [.seconds(2)])
    try await expectPending(writer)
  }

  nonisolated private static let longRetryAfters: [(Int, Int)] = [(429, 120), (503, 30)]

  @Test(arguments: ClassificationCancellationTests.longRetryAfters)
  func longRetryAfterStopsTheDrainAndSetsTheLoopWait(status: Int, retryAfter: Int) async throws {
    let writer = try await fixture(entryCount: 1)
    let retryClock = ClassificationSleepRecorder(immediateDelays: .max)
    let loopClock = ClassificationSleepRecorder()
    let (provider, transport) = cloudProvider(
      [.success(.status(status, retryAfter: String(retryAfter)))], retryClock: retryClock)
    let engine = ClassificationEngine(providerFactoryOverride: { provider }, sleep: { try await loopClock.sleep($0) })
    engine.startContinuousClassification(writer: writer)
    await loopClock.waitForDelays(1)
    #expect(await loopClock.delays == [.seconds(retryAfter)])
    #expect(await transport.requests.count == 1)
    #expect(await retryClock.delays.isEmpty)
    let expectedAbort: ClassificationAbortReason = status == 429 ? .rateLimited : .providerUnavailable
    #expect(engine.lastAbort == expectedAbort)
    try await expectPending(writer)
    engine.stopContinuousClassification()
  }

  @Test
  func billingFailureWaitsForRetryOrTheHourlyRecheck() async throws {
    let failure = ClassificationHTTPResponse.status(402, retryAfter: "120", data: Data(VercelErrorBodies.budgetExceeded.utf8))
    let writer = try await fixture(entryCount: 1)
    let retryClock = ClassificationSleepRecorder(immediateDelays: .max)
    let loopClock = ClassificationSleepRecorder()
    let (provider, transport) = cloudProvider([.success(failure), .success(VercelFixture.success)], retryClock: retryClock)
    let engine = ClassificationEngine(providerFactoryOverride: { provider }, sleep: { try await loopClock.sleep($0) })
    engine.startContinuousClassification(writer: writer)
    await loopClock.waitForDelays(1)
    #expect(await loopClock.delays == [.seconds(3600)])
    #expect(await transport.requests.count == 1)
    #expect(await retryClock.delays.isEmpty)
    #expect(engine.lastAbort == .quotaExhausted)
    #expect(engine.lastAbortProvider != nil)
    try await expectPending(writer)
    await engine.classifyUnclassified(writer: writer)
    #expect(await transport.requests.count == 2)
    #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: 1001)?.primaryCategory == "tech")
    #expect(engine.lastAbort == nil)
    #expect(engine.lastAbortProvider == nil)
    engine.stopContinuousClassification()
  }

  @Test
  func serverErrorThenMalformedResultStopsWithoutAnotherRequest() async throws {
    let writer = try await fixture(entryCount: 1)
    let retryClock = ClassificationSleepRecorder(immediateDelays: .max)
    let (provider, transport) = cloudProvider(
      [.success(.status(503)), .success(.status(200, data: Data("{}".utf8)))], retryClock: retryClock)
    let (outcome, snapshots) = await runOneBatch(writer, provider: provider)
    #expect(outcome.abortDisposition == .blocked)
    #expect(snapshots.last?.abort == .invalidResponse)
    #expect(await transport.requests.count == 2)
    #expect(await retryClock.delays == [.seconds(2)])
    try await expectPending(writer)
  }

  @Test
  func cancelledRetryWaitEndsTheBatchAsCancelled() async throws {
    let writer = try await fixture(entryCount: 1)
    let retryClock = ClassificationSleepRecorder()
    let (provider, transport) = cloudProvider([.success(.status(503)), .success(VercelFixture.success)], retryClock: retryClock)
    let recorder = SnapshotRecorder()
    let runner = ClassificationRunner(writer: writer, providerFactory: { provider }, reportProgress: { await recorder.record($0) })
    let batch = Task { await runner.runOneBatch(cutoffDate: .distantPast) }
    await retryClock.waitForDelays(1)
    batch.cancel()
    #expect(await batch.value.isCancelled)
    #expect(await transport.requests.count == 1)
    try await expectPending(writer)
    let snapshots = await recorder.snapshots
    #expect(snapshots.last?.isClassifying == false)
    let owningSnapshots = snapshots.filter(\.ownsAbort)
    #expect(owningSnapshots.isEmpty)
  }

  @Test
  func configurationChangeCancelsARetryWaitAtOnce() async throws {
    let writer = try await fixture()
    let retryClock = ClassificationSleepRecorder()
    let loopClock = ClassificationSleepRecorder()
    let (provider, transport) = cloudProvider(
      [.success(.status(503)), .success(VercelFixture.success)], retryClock: retryClock)
    let engine = ClassificationEngine(providerFactoryOverride: { provider }, sleep: { try await loopClock.sleep($0) })
    engine.startContinuousClassification(writer: writer)
    await retryClock.waitForDelays(1)
    let writes = engine.lastAbortWriteCount
    engine.configurationChanged(writer: writer)
    await loopClock.waitForDelays(1)
    #expect(await loopClock.delays == [.seconds(2)])
    #expect(await retryClock.delays == [.seconds(2)])
    #expect(await transport.requests.count == 4)
    #expect(engine.lastAbort == nil)
    #expect(engine.lastAbortWriteCount == writes)
    for id in 1001...1003 { #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: id)?.primaryCategory == "tech") }
    engine.stopContinuousClassification()
  }

  nonisolated private static let nonHealableStatuses: [(Int, ClassificationAbortReason, ClassificationRetry)] = [
    (401, .keyRejected, .blocked),
    (402, .quotaExhausted, .blocked),
    (403, .keyRejected, .blocked),
    (400, .modelRejected, .blocked),
  ]

  @Test(arguments: ClassificationCancellationTests.nonHealableStatuses)
  func nonHealableStatusSendsOneRequest(status: Int, abort: ClassificationAbortReason, disposition: ClassificationRetry) async throws {
    let writer = try await fixture(entryCount: 1)
    let retryClock = ClassificationSleepRecorder(immediateDelays: .max)
    let (provider, transport) = cloudProvider([.success(.status(status))], retryClock: retryClock)
    let (outcome, snapshots) = await runOneBatch(writer, provider: provider)
    #expect(outcome.abortDisposition == disposition)
    #expect(snapshots.last?.abort == abort)
    #expect(await transport.requests.count == 1)
    #expect(await retryClock.delays.isEmpty)
    try await expectPending(writer)
  }

  @Test
  func offlineTransportFailureSendsOneRequest() async throws {
    let writer = try await fixture(entryCount: 1)
    let retryClock = ClassificationSleepRecorder(immediateDelays: .max)
    let (provider, transport) = cloudProvider([.failure(URLError(.notConnectedToInternet))], retryClock: retryClock)
    let (outcome, snapshots) = await runOneBatch(writer, provider: provider)
    #expect(outcome.abortDisposition == .transient(retryAfter: nil))
    #expect(snapshots.last?.abort == .offline)
    #expect(await transport.requests.count == 1)
    #expect(await retryClock.delays.isEmpty)
    try await expectPending(writer)
  }
}

enum VercelFixture {
  static let success = ClassificationHTTPResponse.status(
    200,
    data: Data(
      #"{"answers":[{"type":"choice","name":"category","choice":"tech","probabilities":[{"value":"tech","probability":0.9},{"value":"uncategorized","probability":0.1}]}]}"#
        .utf8))
}

extension ClassificationBatchOutcome {
  var abortDisposition: ClassificationRetry? {
    guard case .aborted(let retry, _) = self else { return nil }
    return retry
  }

  var completedCount: Int? {
    guard case .completed(let count) = self else { return nil }
    return count
  }

  var isCancelled: Bool {
    guard case .cancelled = self else { return false }
    return true
  }
}

actor ClassificationSleepRecorder {
  private(set) var delays: [Duration] = []
  /// Yields each delay as soon as it is recorded, also a delay whose sleep
  /// then blocks. Only `waitForDelays(_:)` reads it.
  private let recordedDelays: AsyncStream<Duration>
  private let recordedContinuation: AsyncStream<Duration>.Continuation
  private let immediateDelays: Int

  init(immediateDelays: Int = 0) {
    self.immediateDelays = immediateDelays
    (recordedDelays, recordedContinuation) = AsyncStream<Duration>.makeStream()
  }

  /// Returns when at least `count` delays are recorded. It has no wall-clock
  /// limit: one caller at a time.
  func waitForDelays(_ count: Int) async {
    if delays.count >= count { return }
    for await _ in recordedDelays where delays.count >= count { return }
  }

  func sleep(_ delay: Duration) async throws {
    delays.append(delay)
    recordedContinuation.yield(delay)
    try Task.checkCancellation()
    if delays.count <= immediateDelays { return }
    let (stream, continuation) = AsyncStream<Void>.makeStream()
    defer { continuation.finish() }
    for await _ in stream { break }
    try Task.checkCancellation()
  }
}
