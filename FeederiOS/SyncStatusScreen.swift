import SwiftUI

/// What the signed-in screen shows about the sync.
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
}

/// The signed-in screen: the sync state and the Feedbin account of this
/// device.
struct SyncStatusScreen: View {
  @Environment(SyncEngine.self)
  private var syncEngine
  @State
  private var isSignInPresented = false

  private var status: SyncStatusDisplay {
    .of(
      isSyncing: syncEngine.isSyncing, fetchedCount: syncEngine.fetchedCount,
      totalToFetch: syncEngine.totalToFetch, lastError: syncEngine.lastError,
      lastSyncDate: syncEngine.lastSyncDate)
  }

  var body: some View {
    NavigationStack {
      List {
        Section("Sync") {
          statusRows
        }
        if let username = syncEngine.account.signedInUsername {
          Section("Feedbin") {
            LabeledContent("Account", value: username)
          }
        }
      }
      .navigationTitle("Feeder")
    }
    .sheet(isPresented: $isSignInPresented) {
      signInSheet
    }
  }

  @ViewBuilder
  private var statusRows: some View {
    switch status {
    case .syncing(let fetched, let total):
      if total > 0 {
        ProgressView("Fetching \(fetched) of \(total)", value: Double(fetched), total: Double(total))
      } else {
        HStack(spacing: 12) {
          ProgressView()
          Text("Syncing")
        }
        .accessibilityElement(children: .combine)
      }
    case .failed(let error):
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
        Button("Sign In Again") { isSignInPresented = true }
      } else {
        Button("Try Again") {
          Task { await syncEngine.sync() }
        }
      }
    case .synced(let date):
      LabeledContent("Last sync", value: date.formatted(date: .abbreviated, time: .shortened))
    case .notSynced:
      Text("Not synced yet")
        .foregroundStyle(.secondary)
    }
  }

  private var signInSheet: some View {
    NavigationStack {
      SignInView(title: "Feedbin Account", username: syncEngine.account.signedInUsername ?? "") {
        isSignInPresented = false
        Task { await syncEngine.sync() }
      }
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { isSignInPresented = false }
        }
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

@MainActor
private func syncStatusPreview(
  isSyncing: Bool = false, lastSyncDate: Date? = nil, lastError: SyncError? = nil, fetchedCount: Int = 0,
  totalToFetch: Int = 0
) -> some View {
  let engine = SyncEngine.preview(account: .signedIn(username: "reader@example.com"))
  engine.applyPreviewState(
    isSyncing: isSyncing, lastSyncDate: lastSyncDate, lastError: lastError, fetchedCount: fetchedCount,
    totalToFetch: totalToFetch)
  return SyncStatusScreen()
    .environment(engine)
}

#Preview("Not Synced Yet") {
  syncStatusPreview()
}

#Preview("Syncing") {
  syncStatusPreview(isSyncing: true)
}

#Preview("Fetching") {
  syncStatusPreview(isSyncing: true, fetchedCount: 480, totalToFetch: 1000)
}

#Preview("Synced") {
  syncStatusPreview(lastSyncDate: .now)
}

#Preview("Offline") {
  syncStatusPreview(
    lastSyncDate: .now.addingTimeInterval(-3600), lastError: .network("The Internet connection appears to be offline."))
}

#Preview("Error") {
  syncStatusPreview(lastError: .other("Feedbin returned an unexpected response."))
}

#Preview("Sign In Expired, Largest Text") {
  syncStatusPreview(lastError: .authFailed("Invalid Feedbin credentials"))
    .dynamicTypeSize(.accessibility5)
}
