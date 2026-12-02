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

  /// The one-line text of the bottom bar.
  var statusText: String {
    switch self {
    case .syncing(let fetched, let total):
      total > 0 ? "Fetching \(fetched) of \(total)" : "Syncing"
    case .failed(let error):
      error.isAuthFailure ? "Sign in expired" : error.isNetworkError ? "Offline" : "Sync failed"
    case .synced(let date):
      "Updated \(date.formatted(date: .omitted, time: .shortened))"
    case .notSynced:
      "Not synced yet"
    }
  }
}

/// The text of the classification progress, or nil while no drain reports a
/// count.
nonisolated func categorizingStatusText(isClassifying: Bool, classifiedCount: Int, totalToClassify: Int) -> String? {
  guard isClassifying, totalToClassify > 0 else { return nil }
  return "Categorizing \(classifiedCount) of \(totalToClassify)"
}

/// The sync state in the bottom bar of the scope list, and below it the
/// classification progress while a drain runs.
struct SyncStatusLabel: View {
  @Environment(SyncEngine.self)
  private var syncEngine
  @Environment(ClassificationEngine.self)
  private var classificationEngine

  var body: some View {
    VStack(spacing: 0) {
      Text(SyncStatusDisplay.of(syncEngine).statusText)
      if let categorizing = categorizingStatusText(
        isClassifying: classificationEngine.isClassifying, classifiedCount: classificationEngine.classifiedCount,
        totalToClassify: classificationEngine.totalToClassify)
      {
        Text(categorizing)
      }
    }
    .font(.caption)
    .foregroundStyle(.secondary)
    .lineLimit(1)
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
