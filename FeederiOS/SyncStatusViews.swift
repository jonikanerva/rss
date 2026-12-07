import SwiftUI

/// What the iPhone shows about the sync.
enum SyncStatusDisplay: Equatable {
  case syncing(fetched: Int, total: Int)
  case failed(SyncError)
  case synced(Date)
  case notSynced

  /// A running sync comes first, then the last failure, then the last success.
  static func of(
    isSyncing: Bool, fetchedCount: Int, totalToFetch: Int, lastError: SyncError?, lastSyncDate: Date?
  ) -> SyncStatusDisplay {
    if isSyncing { return .syncing(fetched: fetchedCount, total: totalToFetch) }
    if let lastError { return .failed(lastError) }
    if let lastSyncDate { return .synced(lastSyncDate) }
    return .notSynced
  }

  static func of(_ syncEngine: SyncEngine) -> SyncStatusDisplay {
    of(
      isSyncing: syncEngine.isSyncing, fetchedCount: syncEngine.fetchedCount,
      totalToFetch: syncEngine.totalToFetch, lastError: syncEngine.lastError,
      lastSyncDate: syncEngine.lastSyncDate)
  }
}

/// What the status line below the navigation title shows. The cases are in
/// priority order: the first case that matches wins.
enum StatusLine: Equatable {
  /// A running sync. A total of zero means that no count is known yet.
  case syncing(fetched: Int, total: Int)
  case categorizing(classified: Int, total: Int)
  case syncFailed(SyncError)
  /// A classification stop of any reason. The rows at the top of the scope
  /// list name the reason.
  case categorizingPaused
  case updated(Date)
  case notSynced

  /// A classification drain shows only while it reports a count.
  static func of(
    sync: SyncStatusDisplay, isClassifying: Bool, classifiedCount: Int, totalToClassify: Int,
    isClassificationStopped: Bool
  ) -> StatusLine {
    if case .syncing(let fetched, let total) = sync { return .syncing(fetched: fetched, total: total) }
    if isClassifying, totalToClassify > 0 { return .categorizing(classified: classifiedCount, total: totalToClassify) }
    if case .failed(let error) = sync { return .syncFailed(error) }
    if isClassificationStopped { return .categorizingPaused }
    if case .synced(let date) = sync { return .updated(date) }
    return .notSynced
  }

  static func of(_ syncEngine: SyncEngine, _ classificationEngine: ClassificationEngine) -> StatusLine {
    of(
      sync: .of(syncEngine), isClassifying: classificationEngine.isClassifying,
      classifiedCount: classificationEngine.classifiedCount, totalToClassify: classificationEngine.totalToClassify,
      isClassificationStopped: classificationEngine.lastAbort != nil)
  }

  /// The text of the line. `now`, `calendar`, `timeZone`, and `locale` decide
  /// only the wording of the last update.
  func text(now: Date, calendar: Calendar, timeZone: TimeZone, locale: Locale) -> String {
    let count = { (value: Int) in value.formatted(.number.locale(locale)) }
    switch self {
    case .syncing(let fetched, let total):
      return total > 0 ? "Fetching \(count(fetched)) of \(count(total))" : "Syncing"
    case .categorizing(let classified, let total):
      return "Categorizing \(count(classified)) of \(count(total))"
    case .syncFailed(let error):
      return error.isAuthFailure ? "Sign in expired" : error.isNetworkError ? "Offline" : "Sync failed"
    case .categorizingPaused:
      return "Categorizing paused"
    case .updated(let date):
      return updatedStatusText(for: date, now: now, calendar: calendar, timeZone: timeZone, locale: locale)
    case .notSynced:
      return "Not synced yet"
    }
  }
}

/// "Updated 9:41" for today, "Updated yesterday 9:41", and "Updated 3 Dec
/// 9:41" for an earlier day, seen from `now` in `calendar` with `timeZone`.
/// `locale` sets the clock format and the order of day and month.
nonisolated func updatedStatusText(
  for date: Date, now: Date, calendar: Calendar, timeZone: TimeZone, locale: Locale
) -> String {
  var calendar = calendar
  calendar.timeZone = timeZone
  let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone)
  let time = date.formatted(style.hour().minute())
  switch relativeDay(of: date, now: now, calendar: calendar) {
  case .today: return "Updated \(time)"
  case .yesterday: return "Updated yesterday \(time)"
  case nil: return "Updated \(date.formatted(style.day().month(.abbreviated))) \(time)"
  }
}

/// The status line in the large title area and in the inline title of a
/// screen. Each placement shows only in its own title mode. The large title
/// is leading aligned, so the line in its area fills the width and starts at
/// the leading edge; the inline line stays centred below the inline title.
struct StatusSubtitleToolbar: ToolbarContent {
  var body: some ToolbarContent {
    ToolbarItem(placement: .largeSubtitle) {
      StatusSubtitle()
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    ToolbarItem(placement: .subtitle) {
      StatusSubtitle()
        .font(.caption)
    }
  }
}

/// The text of `StatusLine`. Only this view reads the engines, so a progress
/// report redraws this text and not the list below the title. The text
/// changes without animation.
private struct StatusSubtitle: View {
  @Environment(SyncEngine.self)
  private var syncEngine
  @Environment(ClassificationEngine.self)
  private var classificationEngine
  @Environment(\.calendar)
  private var calendar
  @Environment(\.timeZone)
  private var timeZone
  @Environment(\.locale)
  private var locale
  @State
  private var text = ""

  var body: some View {
    let input = StatusLineInput(
      line: .of(syncEngine, classificationEngine), calendar: calendar, timeZone: timeZone, locale: locale)
    Text(text)
      .foregroundStyle(.secondary)
      .lineLimit(1)
      .onChange(of: input, initial: true) { _, input in
        text = input.text(now: .now)
      }
      .task(id: input) {
        await refreshAtEachDayStart(input)
      }
  }

  /// "Updated" names the day relative to today, so the text changes when a
  /// new day starts in the time zone of the device.
  private func refreshAtEachDayStart(_ input: StatusLineInput) async {
    guard case .updated = input.line else { return }
    var calendar = input.calendar
    calendar.timeZone = input.timeZone
    while let dayStart = calendar.dateInterval(of: .day, for: .now)?.end {
      do {
        try await Task.sleep(for: .seconds(max(dayStart.timeIntervalSinceNow, 1)))
      } catch {
        return
      }
      text = input.text(now: .now)
    }
  }
}

/// Every input of the status text, so a change of any of them sets the text
/// again.
private struct StatusLineInput: Equatable {
  let line: StatusLine
  let calendar: Calendar
  let timeZone: TimeZone
  let locale: Locale

  func text(now: Date) -> String {
    line.text(now: now, calendar: calendar, timeZone: timeZone, locale: locale)
  }
}

/// The last sync failure and its fix, at the top of the scope list. It shows
/// nothing while no failure is current.
struct SyncFailureSection: View {
  @Environment(SyncEngine.self)
  private var syncEngine
  @Environment(ForegroundSession.self)
  private var session
  let onSignInAgain: () -> Void

  var body: some View {
    if case .failed(let error) = SyncStatusDisplay.of(syncEngine) {
      SyncFailureRows(error: error, onTryAgain: session.requestSync, onSignInAgain: onSignInAgain)
    }
  }
}

/// The rows of `SyncFailureSection`. An expired sign-in offers Sign In Again;
/// every other failure offers Try Again.
private struct SyncFailureRows: View {
  let error: SyncError
  let onTryAgain: () -> Void
  let onSignInAgain: () -> Void

  var body: some View {
    Section {
      VStack(alignment: .leading, spacing: 4) {
        Label {
          Text(error.isAuthFailure ? "Sign in expired" : "Sync failed")
        } icon: {
          Image(systemName: error.isNetworkError ? "wifi.slash" : "exclamationmark.triangle")
            .foregroundStyle(.orange)
        }
        Text(error.message)
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      .accessibilityElement(children: .combine)
      if error.isAuthFailure {
        Button("Sign In Again", action: onSignInAgain)
      } else {
        Button("Try Again", action: onTryAgain)
      }
    }
  }
}

/// The last classification stop, at the top of the scope list. A cause that
/// the user can fix in Settings offers Open Settings; a self-healing cause
/// offers no button, as the Mac banner does. It shows nothing without a stop.
struct ClassificationFailureSection: View {
  @Environment(ClassificationEngine.self)
  private var classificationEngine
  let onOpenSettings: () -> Void

  var body: some View {
    if let abort = classificationEngine.lastAbort {
      ClassificationFailureRows(
        abort: abort, provider: classificationEngine.lastAbortProvider, onOpenSettings: onOpenSettings)
    }
  }
}

/// The rows of `ClassificationFailureSection`. The words carry the meaning,
/// never the color alone.
private struct ClassificationFailureRows: View {
  let abort: ClassificationAbortReason
  let provider: ClassificationProviderKind?
  let onOpenSettings: () -> Void

  var body: some View {
    Section {
      Label {
        Text(abort.displayLabel(reportedBy: provider))
      } icon: {
        Image(systemName: abort.symbolName)
          .foregroundStyle(.orange)
      }
      if abort.offersSettings {
        Button("Open Settings", action: onOpenSettings)
      }
    }
  }
}

extension SyncError {
  fileprivate var isAuthFailure: Bool {
    if case .authFailed = self { return true }
    return false
  }
}

// MARK: - Previews

#Preview("Sync Failure - Offline") {
  List {
    SyncFailureRows(
      error: .network("The Internet connection appears to be offline."), onTryAgain: {}, onSignInAgain: {})
  }
}

#Preview("Sync Failure - Error") {
  List {
    SyncFailureRows(error: .other("Feedbin returned an unexpected response."), onTryAgain: {}, onSignInAgain: {})
  }
}

#Preview("Sync Failure - Sign In Expired, Largest Text") {
  List {
    SyncFailureRows(error: .authFailed("Invalid Feedbin credentials"), onTryAgain: {}, onSignInAgain: {})
  }
  .dynamicTypeSize(.accessibility5)
}

#Preview("Classification Stop - Needs Key") {
  List {
    ClassificationFailureRows(abort: .needsKey, provider: .vercel, onOpenSettings: {})
  }
}

#Preview("Classification Stop - Quota, Largest Text") {
  List {
    ClassificationFailureRows(abort: .quotaExhausted, provider: .vercel, onOpenSettings: {})
  }
  .dynamicTypeSize(.accessibility5)
}

#Preview("Classification Stop - Apple Intelligence Unavailable, Largest Text") {
  List {
    ClassificationFailureRows(abort: .appleIntelligenceUnavailable, provider: .appleFM, onOpenSettings: {})
  }
  .dynamicTypeSize(.accessibility5)
}

#Preview("Classification Stop - Categories Declined") {
  List {
    ClassificationFailureRows(abort: .categoriesDeclined, provider: .appleFM, onOpenSettings: {})
  }
}

#Preview("Classification Stop - Offline, Dark") {
  List {
    ClassificationFailureRows(abort: .offline, provider: .vercel, onOpenSettings: {})
  }
  .preferredColorScheme(.dark)
}
