import SwiftUI

/// One folder of the scope list and the categories in it, in sidebar order.
nonisolated struct ScopeFolderGroup: Equatable, Identifiable, Sendable {
  let label: String
  let displayName: String
  let categories: [ScopeCategory]

  var id: String { label }
}

/// One category row of the scope list.
nonisolated struct ScopeCategory: Equatable, Identifiable, Sendable {
  let label: String
  let displayName: String

  var id: String { label }
}

/// The first screen of the iPhone: the Mac sidebar content as a list. All
/// Articles comes first, then each folder with its categories, then the
/// categories outside a folder. Each row shows its unread count.
struct ScopeListView: View {
  let badgeCounts: SidebarBadgeCounts
  let folderGroups: [ScopeFolderGroup]
  let rootCategories: [ScopeCategory]
  let onSignInAgain: () -> Void
  let onShowSettings: () -> Void
  let onShowClassificationSettings: () -> Void
  @Environment(ForegroundSession.self)
  private var session

  var body: some View {
    List {
      SyncFailureSection(onSignInAgain: onSignInAgain)
      ClassificationFailureSection(onOpenSettings: onShowClassificationSettings)
      Section {
        scopeRow(.allArticles, title: "All Articles", systemImage: "tray.full", count: badgeCounts.allArticles)
      }
      ForEach(folderGroups) { group in
        Section {
          scopeRow(
            .folder(group.label), title: group.displayName, systemImage: "folder",
            count: badgeCounts.byFolder[group.label, default: 0])
          ForEach(group.categories) { categoryRow($0) }
        }
      }
      if !rootCategories.isEmpty {
        Section {
          ForEach(rootCategories) { categoryRow($0) }
        }
      }
    }
    .listStyle(.insetGrouped)
    .navigationTitle("Feeder")
    .refreshable { await session.refreshReadState() }
    .toolbar {
      ToolbarItem(placement: .primaryAction) {
        Button("Settings", systemImage: "gearshape", action: onShowSettings)
      }
      StatusSubtitleToolbar()
    }
  }

  private func categoryRow(_ category: ScopeCategory) -> some View {
    scopeRow(
      .category(category.label), title: category.displayName, systemImage: "tag",
      count: badgeCounts.byCategory[category.label, default: 0])
  }

  private func scopeRow(_ selection: SidebarSelection, title: String, systemImage: String, count: Int) -> some View {
    NavigationLink(value: ReadingRoute.scope(selection)) {
      Label(title, systemImage: systemImage)
    }
    .badge(count)
    .accessibilityValue(count > 0 ? "\(count) unread" : "")
  }
}

// MARK: - Previews

@MainActor
private func scopeListPreview(
  syncEngine: SyncEngine = SyncEngine.preview(), classification: ClassificationEngine = ClassificationEngine()
) -> some View {
  let snapshot = UnreadCountsSnapshot(
    categoryCounts: ["apple": 3, "world": 12], folderCounts: ["technology": 3],
    unreadFeedbinEntryIDs: Set(1...20), unreadIDByCategory: [:], unreadIDByFolder: [:], totalUnread: 20)
  return NavigationStack {
    ScopeListView(
      badgeCounts: SidebarBadgeCounts(snapshot: snapshot, pendingReadIDs: []),
      folderGroups: [
        ScopeFolderGroup(
          label: "technology", displayName: "Technology",
          categories: [
            ScopeCategory(label: "apple", displayName: "Apple"),
            ScopeCategory(label: "ai", displayName: "AI"),
          ])
      ],
      rootCategories: [
        ScopeCategory(label: "world", displayName: "World News"),
        ScopeCategory(label: "uncategorized", displayName: "Uncategorized"),
      ],
      onSignInAgain: {}, onShowSettings: {}, onShowClassificationSettings: {})
  }
  .environment(syncEngine)
  .environment(classification)
  .environment(ForegroundSession(syncEngine: syncEngine, classificationEngine: classification))
}

@MainActor
private func classificationEngine(
  abort: ClassificationAbortReason? = nil, provider: ClassificationProviderKind = .vercel, classified: Int? = nil
) -> ClassificationEngine {
  let engine = ClassificationEngine()
  if let classified {
    engine.applyPreviewState(isClassifying: true, classifiedCount: classified, totalToClassify: 480)
  } else {
    engine.applyPreviewState(lastAbort: abort, provider: provider)
  }
  return engine
}

@MainActor
private func failedSyncEngine(_ error: SyncError) -> SyncEngine {
  let engine = SyncEngine.preview()
  engine.applyPreviewState(lastError: error)
  return engine
}

@MainActor
private func syncingEngine(fetched: Int = 0, total: Int = 0) -> SyncEngine {
  let engine = SyncEngine.preview()
  engine.applyPreviewState(isSyncing: true, fetchedCount: fetched, totalToFetch: total)
  return engine
}

@MainActor
private func syncedEngine(daysAgo: Int = 0) -> SyncEngine {
  let engine = SyncEngine.preview()
  engine.applyPreviewState(lastSyncDate: .now.addingTimeInterval(-Double(daysAgo) * 86_400))
  return engine
}

#Preview("Scopes - Not Synced Yet") {
  scopeListPreview()
}

#Preview("Scopes - Syncing") {
  scopeListPreview(syncEngine: syncingEngine())
}

#Preview("Scopes - Fetching") {
  scopeListPreview(syncEngine: syncingEngine(fetched: 480, total: 1000))
}

#Preview("Scopes - Synced") {
  scopeListPreview(syncEngine: syncedEngine())
}

#Preview("Scopes - Error") {
  scopeListPreview(syncEngine: failedSyncEngine(.other("Feedbin returned an unexpected response.")))
}

#Preview("Scopes - Offline") {
  scopeListPreview(syncEngine: failedSyncEngine(.network("The Internet connection appears to be offline.")))
}

#Preview("Scopes - Syncing and Categorizing") {
  scopeListPreview(syncEngine: syncingEngine(fetched: 480, total: 1000), classification: classificationEngine(classified: 120))
}

#Preview("Scopes - Categorizing, Largest Text") {
  scopeListPreview(syncEngine: syncedEngine(), classification: classificationEngine(classified: 999))
    .dynamicTypeSize(.accessibility5)
}

#Preview("Scopes - Classification Needs Key") {
  scopeListPreview(syncEngine: syncedEngine(), classification: classificationEngine(abort: .needsKey))
}

#Preview("Scopes - Apple Intelligence Unavailable") {
  scopeListPreview(
    syncEngine: syncedEngine(), classification: classificationEngine(abort: .appleIntelligenceUnavailable, provider: .appleFM))
}

#Preview("Scopes - Sync and Classification Failed, Largest Text") {
  scopeListPreview(
    syncEngine: failedSyncEngine(.network("The Internet connection appears to be offline.")),
    classification: classificationEngine(abort: .offline)
  )
  .dynamicTypeSize(.accessibility5)
}

#Preview("Scopes - Sign In Expired, Largest Text") {
  scopeListPreview(syncEngine: failedSyncEngine(.authFailed("Invalid Feedbin credentials")))
    .dynamicTypeSize(.accessibility5)
}

#Preview("Scopes - Updated Yesterday") {
  scopeListPreview(syncEngine: syncedEngine(daysAgo: 1))
}

#Preview("Scopes - Updated Earlier") {
  scopeListPreview(syncEngine: syncedEngine(daysAgo: 5))
}

#Preview("Scopes - Fetching, Largest Text") {
  scopeListPreview(syncEngine: syncingEngine(fetched: 99_999, total: 100_000))
    .dynamicTypeSize(.accessibility5)
}

#Preview("Scopes - Updated Yesterday, Largest Text") {
  scopeListPreview(syncEngine: syncedEngine(daysAgo: 1))
    .dynamicTypeSize(.accessibility5)
}

#Preview("Scopes - Categorizing, Dark") {
  scopeListPreview(syncEngine: syncedEngine(), classification: classificationEngine(classified: 120))
    .preferredColorScheme(.dark)
}

#Preview("Scopes - Categorizing Paused, Dark") {
  scopeListPreview(syncEngine: syncedEngine(), classification: classificationEngine(abort: .offline))
    .preferredColorScheme(.dark)
}
