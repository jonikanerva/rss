import Foundation
import Testing

@testable import Feeder

/// Pins the status line below the navigation title on the iPhone: the sync
/// state, the priority of the six states, and the text of each state.
@MainActor
@Suite("iPhone status line")
struct StatusLineTests {
  private static let helsinki = TimeZone(identifier: "Europe/Helsinki")!
  private static let losAngeles = TimeZone(identifier: "America/Los_Angeles")!
  private static let utc = TimeZone(identifier: "UTC")!
  /// en_GB puts the day before the month and uses the 24-hour clock.
  private static let britishEnglish = Locale(identifier: "en_GB")
  private static let lastSync = Date(timeIntervalSince1970: 1_700_000_000)
  private static let offline = SyncError.network("The Internet connection appears to be offline.")

  private static func calendar(in timeZone: TimeZone) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    return calendar
  }

  private static func date(_ day: Int, _ hour: Int, _ minute: Int, in timeZone: TimeZone) -> Date {
    calendar(in: timeZone).date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
  }

  private static func text(_ line: StatusLine, now: Date = lastSync) -> String {
    line.text(now: now, calendar: calendar(in: helsinki), timeZone: helsinki, locale: britishEnglish)
  }

  // MARK: - Sync state

  @Test
  func runningSyncComesBeforeAnEarlierFailure() {
    let display = SyncStatusDisplay.of(
      isSyncing: true, fetchedCount: 4, totalToFetch: 10, lastError: Self.offline, lastSyncDate: Self.lastSync)

    #expect(display == .syncing(fetched: 4, total: 10))
  }

  @Test
  func failureComesBeforeTheLastSuccess() {
    let display = SyncStatusDisplay.of(
      isSyncing: false, fetchedCount: 0, totalToFetch: 0, lastError: Self.offline, lastSyncDate: Self.lastSync)

    #expect(display == .failed(Self.offline))
  }

  @Test
  func lastSuccessShowsWithoutAFailure() {
    let display = SyncStatusDisplay.of(
      isSyncing: false, fetchedCount: 0, totalToFetch: 0, lastError: nil, lastSyncDate: Self.lastSync)

    #expect(display == .synced(Self.lastSync))
  }

  @Test
  func noSyncYetShowsNotSynced() {
    let display = SyncStatusDisplay.of(
      isSyncing: false, fetchedCount: 0, totalToFetch: 0, lastError: nil, lastSyncDate: nil)

    #expect(display == .notSynced)
  }

  // MARK: - Priority

  private static func line(
    sync: SyncStatusDisplay, isClassifying: Bool = false, classified: Int = 0, total: Int = 0,
    isStopped: Bool = false
  ) -> StatusLine {
    StatusLine.of(
      sync: sync, isClassifying: isClassifying, classifiedCount: classified, totalToClassify: total,
      isClassificationStopped: isStopped)
  }

  @Test
  func runningSyncComesBeforeCategorizing() {
    let line = Self.line(
      sync: .syncing(fetched: 480, total: 1_000), isClassifying: true, classified: 120, total: 480, isStopped: true)

    #expect(line == .syncing(fetched: 480, total: 1_000))
  }

  @Test
  func categorizingComesBeforeASyncFailure() {
    let line = Self.line(sync: .failed(Self.offline), isClassifying: true, classified: 120, total: 480, isStopped: true)

    #expect(line == .categorizing(classified: 120, total: 480))
  }

  @Test
  func syncFailureComesBeforeACategorizingStop() {
    let line = Self.line(sync: .failed(Self.offline), isStopped: true)

    #expect(line == .syncFailed(Self.offline))
  }

  @Test
  func categorizingStopComesBeforeTheLastUpdate() {
    let line = Self.line(sync: .synced(Self.lastSync), isStopped: true)

    #expect(line == .categorizingPaused)
  }

  @Test
  func lastUpdateComesBeforeNotSynced() {
    #expect(Self.line(sync: .synced(Self.lastSync)) == .updated(Self.lastSync))
    #expect(Self.line(sync: .notSynced) == .notSynced)
  }

  @Test
  func categorizingStopShowsWithoutASync() {
    #expect(Self.line(sync: .notSynced, isStopped: true) == .categorizingPaused)
  }

  /// A drain that reports no count, or a count after the drain ends, shows the
  /// next state.
  @Test(arguments: [(true, 0, 0), (false, 120, 480)])
  func categorizingNeedsARunningDrainWithACount(isClassifying: Bool, classified: Int, total: Int) {
    let line = Self.line(
      sync: .synced(Self.lastSync), isClassifying: isClassifying, classified: classified, total: total)

    #expect(line == .updated(Self.lastSync))
  }

  // MARK: - Text

  @Test(
    arguments: [
      (StatusLine.syncing(fetched: 480, total: 1_000), "Fetching 480 of 1,000"),
      (.syncing(fetched: 0, total: 0), "Syncing"),
      (.syncing(fetched: 12, total: 0), "Syncing"),
      (.categorizing(classified: 120, total: 480), "Categorizing 120 of 480"),
      (.categorizing(classified: 1_200, total: 4_800), "Categorizing 1,200 of 4,800"),
      (.syncFailed(.authFailed("Invalid Feedbin credentials")), "Sign in expired"),
      (.syncFailed(.network("The Internet connection appears to be offline.")), "Offline"),
      (.syncFailed(.other("Feedbin returned an unexpected response.")), "Sync failed"),
      (.categorizingPaused, "Categorizing paused"),
      (.notSynced, "Not synced yet"),
    ])
  func textNamesTheState(line: StatusLine, text: String) {
    #expect(Self.text(line) == text)
  }

  @Test
  func updateTodayShowsTheTime() {
    let now = Self.date(6, 12, 0, in: Self.helsinki)

    #expect(Self.text(.updated(Self.date(6, 9, 41, in: Self.helsinki)), now: now) == "Updated 09:41")
  }

  @Test
  func updateYesterdayNamesTheDay() {
    let now = Self.date(6, 12, 0, in: Self.helsinki)

    #expect(Self.text(.updated(Self.date(5, 9, 41, in: Self.helsinki)), now: now) == "Updated yesterday 09:41")
  }

  /// The last minute of yesterday is yesterday; the first minute of today is
  /// today.
  @Test
  func dayBoundaryFollowsTheCalendarDay() {
    let now = Self.date(6, 0, 30, in: Self.helsinki)

    #expect(Self.text(.updated(Self.date(5, 23, 59, in: Self.helsinki)), now: now) == "Updated yesterday 23:59")
    #expect(Self.text(.updated(Self.date(6, 0, 0, in: Self.helsinki)), now: now) == "Updated 00:00")
  }

  @Test
  func earlierUpdateNamesTheDate() {
    let now = Self.date(6, 12, 0, in: Self.helsinki)

    #expect(Self.text(.updated(Self.date(3, 9, 41, in: Self.helsinki)), now: now) == "Updated 3 Dec 09:41")
  }

  /// The instant is today in UTC and in Helsinki but yesterday in Los Angeles.
  /// The calendar carries UTC, so only the time zone argument gives the
  /// expected text.
  @Test
  func timeZoneArgumentDecidesTheDayAndTheTime() {
    let updated = Self.date(6, 1, 30, in: Self.utc)
    let now = Self.date(6, 20, 0, in: Self.utc)

    let text = updatedStatusText(
      for: updated, now: now, calendar: Self.calendar(in: Self.utc), timeZone: Self.losAngeles,
      locale: Self.britishEnglish)

    #expect(text == "Updated yesterday 17:30")
  }

  /// The locale decides the clock: en_US uses the 12-hour clock.
  @Test
  func localeDecidesTheClock() {
    let now = Self.date(6, 12, 0, in: Self.helsinki)

    let text = updatedStatusText(
      for: Self.date(6, 21, 41, in: Self.helsinki), now: now, calendar: Self.calendar(in: Self.helsinki),
      timeZone: Self.helsinki, locale: Locale(identifier: "en_US"))

    #expect(text.hasPrefix("Updated 9:41"))
    #expect(text.hasSuffix("PM"))
  }
}
