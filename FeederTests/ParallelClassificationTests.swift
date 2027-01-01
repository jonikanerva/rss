import Foundation
import FoundationModels
import SwiftData
import Synchronization
import Testing

@testable import Feeder

/// Answers each request through `respond`, which gets the article title.
nonisolated private struct ScriptedProvider: ClassificationProvider {
  let name = "Scripted"
  let maximumConcurrentRequests: Int
  let respond: @Sendable (String) async throws -> ProviderClassificationResult

  var isAvailable: Bool { get async { true } }
  var supportedLanguageCodes: Set<String>? { get async { nil } }

  func classify(
    title: String, body: String, source: ClassificationSource, categories: [CategoryDefinition]
  ) async throws -> ProviderClassificationResult {
    try await respond(title)
  }
}

private actor InFlightRecorder {
  private(set) var started = 0
  private(set) var peak = 0
  private var current = 0

  func begin() {
    started += 1
    current += 1
    peak = max(peak, current)
  }

  func end() { current -= 1 }
}

/// Has no record, and runs `onSave` for each save.
private struct ScriptedSaveStore: CategoryCloudStore {
  let onSave: @Sendable (Int) async throws -> Void

  func labels(for entryIDs: [Int]) async throws -> [Int: String] { [:] }

  func save(_ record: CategoryRecord) async throws { try await onSave(record.entryID) }
}

@MainActor
@Suite("Parallel classification", .timeLimit(.minutes(1)))
struct ParallelClassificationTests {
  /// A writer with one pending article per title, newest first. The IDs start
  /// at 1001.
  private func makeWriter(_ titles: [String]) async throws -> DataWriter {
    let writer = try await DataWriterTestSupport.makeWriter()
    try await writer.addCategory(label: "tech", displayName: "Tech", description: "Technology", sortOrder: 0)
    try await writer.addCategory(label: uncategorizedLabel, displayName: "Uncategorized", description: "Fallback", sortOrder: 1)
    try await writer.syncFeeds([FeedbinFixtures.subscription()])
    let formatter = ISO8601DateFormatter()
    let newest = Date(timeIntervalSince1970: 1_800_000_000)
    let entries = try titles.indices.map { index in
      try FeedbinFixtures.entry(
        id: 1001 + index, title: titles[index], content: "<p>Some article text</p>",
        published: formatter.string(from: newest.addingTimeInterval(-60 * Double(index))))
    }
    _ = try await writer.persistEntries(entries, unreadIDs: Set(entries.map(\.id)))
    return writer
  }

  private func isClassified(_ writer: DataWriter, id: Int) async throws -> Bool {
    try #require(await writer.fetchEntrySnapshot(feedbinEntryID: id)).isClassified
  }

  @Test
  func vercelDrainKeepsTheStoredNumberOfRequestsInFlight() async throws {
    let writer = try await makeWriter((1...7).map { "Article \($0)" })
    let recorder = InFlightRecorder()
    let released = AtomicFlag()
    let provider = VercelClassificationProvider(
      apiKey: "fake", maximumConcurrentRequests: 3,
      send: { _ in
        await recorder.begin()
        try await waitUntil("the test releases the requests") { released.isSet }
        await recorder.end()
        return VercelFixture.success
      })
    let runner = ClassificationRunner(writer: writer, providerFactory: { provider }, reportProgress: { _ in })

    let batch = Task { await runner.runOneBatch(cutoffDate: .distantPast) }
    try await waitUntil("three requests are in flight") { await recorder.started == 3 }
    released.set()

    #expect(await batch.value.completedCount == 7)
    #expect(await recorder.started == 7)
    #expect(await recorder.peak == 3)
  }

  @Test
  func otherProviderKeepsOneRequestInFlight() async throws {
    let writer = try await makeWriter((1...5).map { "Article \($0)" })
    let recorder = InFlightRecorder()
    let provider = AppleFMClassificationProvider(
      availability: { .available }, languageCodes: { ["en"] },
      measureInstructions: { _ in .init(tokenCount: 1, contextSize: 4096) },
      generate: { _, _, _, _ in
        await recorder.begin()
        try await Task.sleep(for: .milliseconds(5))
        await recorder.end()
        return .generative(category: "tech", confidence: 1)
      })
    let runner = ClassificationRunner(writer: writer, providerFactory: { provider }, reportProgress: { _ in })

    #expect(await runner.runOneBatch(cutoffDate: .distantPast).completedCount == 5)
    #expect(await recorder.started == 5)
    #expect(await recorder.peak == 1)
  }

  /// The abort arrives while one article has a committed result and a save in
  /// flight, and another article has a request in flight.
  @Test
  func abortCancelsTheRequestsInFlightAndKeepsTheCommittedResult() async throws {
    let writer = try await makeWriter(["Committed", "Stopper", "In flight", "Unsent"])
    let saveStarted = AtomicFlag()
    let requestStarted = AtomicFlag()
    let unsentStarted = AtomicFlag()
    let provider = ScriptedProvider(maximumConcurrentRequests: 3) { title in
      switch title {
      case "Stopper":
        try await waitUntil("the other articles are in flight") { saveStarted.isSet && requestStarted.isSet }
        throw VercelClassificationError.http(401, retryAfter: nil)
      case "In flight":
        requestStarted.set()
        try await ClassificationSleepRecorder().sleep(.zero)
      case "Unsent": unsentStarted.set()
      default: break
      }
      return .choice(category: "tech")
    }
    let recorder = SnapshotRecorder()
    let runner = ClassificationRunner(
      writer: writer, providerFactory: { provider }, reportProgress: { await recorder.record($0) },
      categoryCloud: ScriptedSaveStore { _ in
        saveStarted.set()
        try await ClassificationSleepRecorder().sleep(.zero)
      })

    let outcome = await runner.runOneBatch(cutoffDate: .distantPast)

    guard case .aborted(.blocked, completed: 1) = outcome else {
      Issue.record("Expected a blocked abort after one committed result, got \(outcome)")
      return
    }
    #expect(await recorder.snapshots.filter(\.ownsAbort).map(\.abort) == [.keyRejected])
    #expect(try await isClassified(writer, id: 1001))
    for id in 1002...1004 { #expect(try await !isClassified(writer, id: id)) }
    #expect(!unsentStarted.isSet)
  }

  /// Two stuck articles with a healthy article between them. The second stuck
  /// article fails as soon as `isHealthyHeld` is set.
  private func stuckHealthyStuckProvider(isHealthyHeld: AtomicFlag, onLast: @escaping @Sendable () -> Void) -> ScriptedProvider {
    let secondStuckStarted = AtomicFlag()
    return ScriptedProvider(maximumConcurrentRequests: 2) { title in
      switch title {
      case "Stuck 1": throw VercelClassificationError.network(.timedOut)
      case "Healthy":
        // The second stuck article starts only after the drain skipped the first.
        try await waitUntil("the second stuck article starts") { secondStuckStarted.isSet }
      case "Stuck 2":
        secondStuckStarted.set()
        try await waitUntil("the healthy article is held") { isHealthyHeld.isSet }
        throw VercelClassificationError.network(.timedOut)
      default: onLast()
      }
      return .choice(category: "tech")
    }
  }

  private func expectOnlyTheStuckArticlesSkipped(
    _ writer: DataWriter, provider: ScriptedProvider, cloud: ScriptedSaveStore? = nil
  ) async throws {
    let runner = ClassificationRunner(
      writer: writer, providerFactory: { provider }, reportProgress: { _ in }, categoryCloud: cloud)
    var failures = TransientEntryFailures()

    let outcome = await runner.runOneBatch(cutoffDate: .distantPast, failures: &failures)

    #expect(outcome.completedCount == 2)
    for id in [1002, 1004] { #expect(try await isClassified(writer, id: id)) }
    for id in [1001, 1003] {
      #expect(try await !isClassified(writer, id: id))
      #expect(failures.strikes(for: id) == 1)
    }
  }

  /// The second skippable failure arrives while the iCloud save of the success
  /// between the two failures is in flight.
  @Test
  func successCountsForTheSkipRuleBeforeItsSaveEnds() async throws {
    let writer = try await makeWriter(["Stuck 1", "Healthy", "Stuck 2", "Last"])
    let saveStarted = AtomicFlag()
    let lastStarted = AtomicFlag()
    try await expectOnlyTheStuckArticlesSkipped(
      writer, provider: stuckHealthyStuckProvider(isHealthyHeld: saveStarted, onLast: { lastStarted.set() }),
      cloud: ScriptedSaveStore { entryID in
        guard entryID == 1002 else { return }
        saveStarted.set()
        try await waitUntil("the last article starts") { lastStarted.isSet }
      })
  }

  /// The second skippable failure arrives while the store write of the success
  /// between the two failures is in flight.
  @Test
  func successCountsForTheSkipRuleBeforeItsStoreWriteEnds() async throws {
    let writer = try await makeWriter(["Stuck 1", "Healthy", "Stuck 2", "Last"])
    let writeStarted = AtomicFlag()
    let container = writer.modelContainer
    // The notification arrives on the thread of the write, so the sleep holds
    // the write while the second failure reaches the drain.
    let observer = NotificationCenter.default.addObserver(forName: ModelContext.willSave, object: nil, queue: nil) { note in
      guard (note.object as? ModelContext)?.container === container, !writeStarted.isSet else { return }
      writeStarted.set()
      Thread.sleep(forTimeInterval: 0.1)
    }
    defer { NotificationCenter.default.removeObserver(observer) }
    try await expectOnlyTheStuckArticlesSkipped(
      writer, provider: stuckHealthyStuckProvider(isHealthyHeld: writeStarted, onLast: {}))
    #expect(writeStarted.isSet)
  }

  // MARK: - Drain summary

  /// Runs one drain of two articles with a clock that moves four seconds after
  /// its first reading. Returns the logged summaries.
  private func summaries(cloud: FakeCategoryCloudStore) async throws -> [String] {
    let writer = try await makeWriter(["First", "Second"])
    let provider = ScriptedProvider(maximumConcurrentRequests: 2) { _ in .choice(category: "tech") }
    let start = ContinuousClock.now
    let hasStarted = AtomicFlag()
    let logged = Mutex<[String]>([])
    let runner = ClassificationRunner(
      writer: writer, providerFactory: { provider }, reportProgress: { _ in }, categoryCloud: cloud,
      now: {
        defer { hasStarted.set() }
        return hasStarted.isSet ? start.advanced(by: .seconds(4)) : start
      },
      logDrainSummary: { summary in logged.withLock { $0.append(summary) } })
    #expect(await runner.runOneBatch(cutoffDate: .distantPast).completedCount == 2)
    return logged.withLock { $0 }
  }

  /// One article takes its category from iCloud, so the summary counts only
  /// the other article.
  @Test
  func drainWithARequestLogsOneSummary() async throws {
    #expect(
      try await summaries(cloud: FakeCategoryCloudStore(records: [1001: "tech"]))
        == ["Drain ended: concurrency 2, classified 1, duration 4.0 s, 0.25 articles/s"])
  }

  @Test
  func drainWithoutARequestLogsNoSummary() async throws {
    #expect(try await summaries(cloud: FakeCategoryCloudStore(records: [1001: "tech", 1002: "tech"])).isEmpty)
  }
}
