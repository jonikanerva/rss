import Foundation
import FoundationModels
import Testing

@testable import Feeder

/// The background hold of the iPhone and the provider rule of an unavailable
/// Apple Foundation Models (`STACK.md → Cloud classification`, `STACK.md § 9`).
/// The engine runs end to end on an in-memory store. Every loop wait blocks
/// until the test cancels it, so no wait depends on the wall clock.
@MainActor
@Suite("Classification background hold", .timeLimit(.minutes(1)))
struct ClassificationBackgroundTests {
  private func fixture(entryCount: Int = 2) async throws -> DataWriter {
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

  private func expectPending(_ writer: DataWriter, ids: ClosedRange<Int>) async throws {
    for id in ids {
      let entry = try #require(await writer.fetchEntrySnapshot(feedbinEntryID: id))
      #expect(!entry.isClassified)
    }
  }

  // MARK: - Background hold

  @Test
  func backgroundStopsARunningReclassifyAllAndBlocksEveryStart() async throws {
    let writer = try await fixture()
    let provider = FakeClassificationProvider()
    await provider.configureHold(true)
    let clock = ClassificationSleepRecorder()
    let engine = ClassificationEngine(providerFactoryOverride: { provider }, sleep: { try await clock.sleep($0) })
    let run = Task { await engine.reclassifyAll(writer: writer) }
    await provider.waitForCalls(1)

    engine.suspendInBackground()
    await run.value
    await provider.configureHold(false)

    #expect(engine.currentClassificationTaskID == nil)
    #expect(!engine.isClassifying)
    engine.startContinuousClassification(writer: writer)
    engine.configurationChanged(writer: writer)
    await engine.classifyUnclassified(writer: writer)
    engine.applicationDidBecomeActive()
    #expect(engine.currentClassificationTaskID == nil)
    #expect(!engine.isContinuousLoopActive)
    #expect(await provider.callCount == 1)
    try await expectPending(writer, ids: 1001...1002)
  }

  /// A blocked stop waits one hour. The background stop cancels the wait, and
  /// the return to the foreground waits for the rest of it before any request.
  @Test
  func foregroundKeepsTheRestOfABlockedWait() async throws {
    let writer = try await fixture()
    let provider = FakeClassificationProvider()
    await provider.configureValidation(.needsKey)
    let clock = ClassificationSleepRecorder()
    let engine = ClassificationEngine(providerFactoryOverride: { provider }, sleep: { try await clock.sleep($0) })
    engine.startContinuousClassification(writer: writer)
    await clock.waitForDelays(1)
    #expect(engine.lastAbort == .needsKey)

    engine.suspendInBackground()
    // A batch before the wait would now classify the articles.
    await provider.configureValidation(nil)
    engine.resumeInForeground(writer: writer)
    await clock.waitForDelays(2)

    let delays = await clock.delays
    #expect(delays.first == .seconds(3600))
    #expect(delays[1] > .seconds(3500) && delays[1] < .seconds(3600), "rest of the wait: \(delays[1])")
    #expect(engine.lastAbort == .needsKey)
    #expect(await provider.callCount == 0)
    try await expectPending(writer, ids: 1001...1002)
    engine.stopContinuousClassification()
  }

  /// A key save or a category change in the background ends the wait: the
  /// return to the foreground sends at once.
  @Test
  func configurationChangeInTheBackgroundEndsTheWait() async throws {
    let writer = try await fixture()
    let provider = FakeClassificationProvider()
    await provider.configureValidation(.needsKey)
    let clock = ClassificationSleepRecorder()
    let engine = ClassificationEngine(providerFactoryOverride: { provider }, sleep: { try await clock.sleep($0) })
    engine.startContinuousClassification(writer: writer)
    await clock.waitForDelays(1)
    engine.suspendInBackground()

    await provider.configureValidation(nil)
    engine.configurationChanged(writer: writer)
    #expect(engine.currentClassificationTaskID == nil)
    engine.resumeInForeground(writer: writer)
    await clock.waitForDelays(2)

    #expect(await clock.delays == [.seconds(3600), .seconds(2)])
    #expect(await provider.callCount == 2)
    for id in 1001...1002 { #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: id)?.primaryCategory == "tech") }
    engine.stopContinuousClassification()
  }

  /// A self-healing Apple Foundation Models stop ends its wait at the return,
  /// as a Mac activation does.
  @Test
  func foregroundEndsTheWaitOfASelfHealingAppleFMStop() async throws {
    let writer = try await fixture()
    let provider = FakeClassificationProvider()
    await provider.configureErrors(FakeClassificationFailure(batchAbort: .rateLimited), count: 1)
    let clock = ClassificationSleepRecorder()
    let engine = ClassificationEngine(providerFactoryOverride: { provider }, sleep: { try await clock.sleep($0) })
    engine.startContinuousClassification(writer: writer)
    await clock.waitForDelays(1)
    engine.applyPreviewState(lastAbort: .rateLimited, provider: .appleFM)

    engine.suspendInBackground()
    engine.resumeInForeground(writer: writer)
    await clock.waitForDelays(2)

    #expect(await clock.delays.last == .seconds(2))
    for id in 1001...1002 { #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: id)?.primaryCategory == "tech") }
    engine.stopContinuousClassification()
  }

  /// Retry ends the loop wait. A background stop during the Retry run leaves
  /// no wait, so the return to the foreground sends at once.
  @Test
  func retryEndsTheWaitAlsoAcrossABackgroundStop() async throws {
    let writer = try await fixture()
    let provider = FakeClassificationProvider()
    await provider.configureValidation(.needsKey)
    let clock = ClassificationSleepRecorder()
    let engine = ClassificationEngine(providerFactoryOverride: { provider }, sleep: { try await clock.sleep($0) })
    engine.startContinuousClassification(writer: writer)
    await clock.waitForDelays(1)
    await provider.configureValidation(nil)
    await provider.configureHold(true)
    let retry = Task { await engine.classifyUnclassified(writer: writer) }
    await provider.waitForCalls(1)

    engine.suspendInBackground()
    await retry.value
    await provider.configureHold(false)
    engine.resumeInForeground(writer: writer)
    await clock.waitForDelays(2)

    #expect(await clock.delays == [.seconds(3600), .seconds(2)])
    for id in 1001...1002 { #expect(try await writer.fetchEntrySnapshot(feedbinEntryID: id)?.primaryCategory == "tech") }
    engine.stopContinuousClassification()
  }

  /// The account switch keeps its own pause: a return to the foreground during
  /// the switch starts nothing, and the end of the switch starts the loop.
  @Test
  func foregroundDuringAnAccountSwitchStartsNothing() async throws {
    let writer = try await fixture()
    let provider = FakeClassificationProvider()
    let clock = ClassificationSleepRecorder()
    let engine = ClassificationEngine(providerFactoryOverride: { provider }, sleep: { try await clock.sleep($0) })
    await engine.pauseForAccountSwitch()
    engine.suspendInBackground()

    engine.resumeInForeground(writer: writer)
    #expect(engine.currentClassificationTaskID == nil)
    #expect(!engine.isContinuousLoopActive)

    engine.resumeAfterAccountSwitch(writer: writer)
    #expect(engine.isContinuousLoopActive)
    await clock.waitForDelays(1)
    #expect(await provider.callCount == 2)
    engine.stopContinuousClassification()
  }

  @Test
  func foregroundWithoutAnAccountStartsNothing() async throws {
    let writer = try await fixture()
    let provider = FakeClassificationProvider()
    let engine = ClassificationEngine(providerFactoryOverride: { provider })
    engine.suspendInBackground()
    engine.resumeInForeground(writer: nil)

    #expect(engine.currentClassificationTaskID == nil)
    engine.startContinuousClassification(writer: writer)
    #expect(engine.isContinuousLoopActive)
    engine.stopContinuousClassification()
  }

  // MARK: - No provider fallback

  /// Apple Foundation Models is selected and unavailable, and a Vercel key is
  /// stored. The provider stays Apple Foundation Models, the drain stops with
  /// the Apple Intelligence banner, and no article goes to any provider.
  @Test
  func unavailableAppleFMStopsWithItsBannerAndSwitchesNoProvider() async throws {
    let writer = try await fixture()
    let isolatedDefaults = try IsolatedDefaults("ClassificationBackground")
    ClassificationProviderKind.persist(.appleFM, in: isolatedDefaults.defaults)
    let generated = CommitSignalCounter()
    let unavailable: @Sendable () -> AppleFMClassificationProvider = {
      AppleFMClassificationProvider(
        availability: { .unavailable(.modelNotReady) }, languageCodes: { ["en"] },
        measureInstructions: { _ in .init(tokenCount: 1, contextSize: 4096) },
        generate: { _, _, _, _ in
          await generated.increment()
          return .generative(category: "tech", confidence: 1)
        })
    }
    var keyReads = 0
    let built = ClassificationEngine.buildProvider(
      defaults: isolatedDefaults.defaults,
      keychainRead: { _ in
        keyReads += 1
        return "stored-vercel-key"
      }, appleFM: unavailable)
    #expect(built is AppleFMClassificationProvider)
    #expect(keyReads == 0)
    #expect(!(await built.isAvailable))
    let engine = ClassificationEngine(providerFactoryOverride: { unavailable() })

    await engine.classifyUnclassified(writer: writer)
    await engine.reclassifyAll(writer: writer)

    #expect(engine.lastAbort == .appleIntelligenceUnavailable)
    #expect(await generated.count == 0)
    try await expectPending(writer, ids: 1001...1002)
  }
}
