import Foundation
import Testing

@testable import Feeder

/// The Sync settings of both apps: the stored schedule and the keep-days
/// change. The engine uses isolated defaults, an inert client, and a fixed
/// clock.
@MainActor
@Suite("Sync settings")
struct SyncSettingsTests {
  private let isolatedDefaults: IsolatedDefaults
  private var defaults: UserDefaults { isolatedDefaults.defaults }
  /// Whole seconds, so the millisecond wire format round-trips it exactly.
  private static let now = Date(timeIntervalSince1970: 1_700_000_000)

  init() throws {
    isolatedDefaults = try IsolatedDefaults("SyncSettings")
  }

  private func makeEngine() -> SyncEngine {
    SyncEngine(
      defaults: defaults, credentialStore: MemoryFeedbinCredentialStore(), account: .unused,
      makeClient: { _ in InertFeedbinClient() }, now: { Self.now })
  }

  // MARK: - Schedule

  @Test
  func intervalDefaultsToFiveMinutesAndStaysInTheRangeOfTheChoices() {
    #expect(SyncSchedule.interval(in: defaults) == 300)
    SyncSchedule.storeInterval(900, in: defaults)
    #expect(SyncSchedule.interval(in: defaults) == 900)
    SyncSchedule.storeInterval(10, in: defaults)
    #expect(SyncSchedule.interval(in: defaults) == 60)
    SyncSchedule.storeInterval(86_400, in: defaults)
    #expect(SyncSchedule.interval(in: defaults) == 3600)
  }

  @Test
  func choiceNamesMatchTheMacPickers() {
    #expect(
      SyncSchedule.intervalChoices.map(SyncSchedule.intervalName) == [
        "1 minute", "5 minutes", "15 minutes", "30 minutes", "1 hour",
      ])
    #expect(
      SyncSchedule.keepDaysChoices.map(SyncSchedule.keepDaysName) == [
        "1 day", "3 days", "7 days", "14 days", "30 days",
      ])
  }

  // MARK: - Keep days

  @Test
  func longerKeepDaysStoresTheValueMovesTheCutoffAndStartsTheBackfill() {
    let engine = makeEngine()
    #expect(!engine.hasScheduledSyncWork)

    engine.changeArticleKeepDays(to: 30)

    #expect(defaults.integer(forKey: articleKeepDaysUserDefaultsKey) == 30)
    #expect(engine.queryCutoffDate == Self.now.addingTimeInterval(-30 * 86_400))
    #expect(engine.hasScheduledSyncWork)
  }

  @Test
  func shorterKeepDaysMovesTheCutoffWithNoBackfill() {
    defaults.set(30, forKey: articleKeepDaysUserDefaultsKey)
    let engine = makeEngine()

    engine.changeArticleKeepDays(to: 3)

    #expect(defaults.integer(forKey: articleKeepDaysUserDefaultsKey) == 3)
    #expect(engine.queryCutoffDate == Self.now.addingTimeInterval(-3 * 86_400))
    #expect(!engine.hasScheduledSyncWork)
  }
}
