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

/// One row of a folder section of the scope list.
nonisolated enum ScopeFolderRow: Equatable, Identifiable, Sendable {
  /// The caret that expands and collapses the folder, and the link to the
  /// folder timeline.
  case folder(ScopeFolderGroup, isExpanded: Bool)
  /// A category of the folder. Its text starts below the folder name.
  case category(ScopeCategory)

  /// Unique across folders and categories, which can share a label. The
  /// expansion state is not part of it, so a toggle keeps the row identity.
  var id: String {
    switch self {
    case .folder(let group, _): "folder:\(group.label)"
    case .category(let category): "category:\(category.label)"
    }
  }

  /// The folder row comes first. Its categories follow only while the folder
  /// is expanded. No other row opens the folder timeline.
  static func rows(of group: ScopeFolderGroup, isExpanded: Bool) -> [ScopeFolderRow] {
    [.folder(group, isExpanded: isExpanded)] + (isExpanded ? group.categories.map(ScopeFolderRow.category) : [])
  }
}

/// The geometry of the folder caret.
nonisolated enum ScopeRowLayout {
  /// The smallest touch target of the caret, in points.
  static let minimumTouchTarget: CGFloat = 44

  /// The width of the caret column. It grows with Dynamic Type and never goes
  /// below the touch target. The category rows of a folder start their text
  /// at this inset, so it lines up with the folder name.
  static func caretColumnWidth(scaled: CGFloat) -> CGFloat {
    max(minimumTouchTarget, scaled)
  }
}

/// The VoiceOver text of the scope rows. The caret and the folder name are
/// two elements, so one activation either toggles the folder or opens it.
nonisolated enum ScopeRowAccessibility {
  static func caretLabel(folderName: String) -> String {
    "\(folderName) categories"
  }

  static func caretValue(isExpanded: Bool) -> String {
    isExpanded ? "Expanded" : "Collapsed"
  }

  /// Empty at zero, as the badge shows no count at zero.
  static func unreadValue(_ count: Int) -> String {
    count > 0 ? "\(count) unread" : ""
  }
}

/// The first screen of the iPhone: the Mac sidebar content as a list. All
/// Articles comes first, then each folder with its categories, then the
/// categories outside a folder. The rows show no icon and no disclosure
/// indicator. In a folder row, the leading caret only expands and collapses
/// the folder, and the rest of the row only opens the folder timeline.
struct ScopeListView: View {
  let badgeCounts: SidebarBadgeCounts
  let folderGroups: [ScopeFolderGroup]
  let rootCategories: [ScopeCategory]
  @Binding
  var collapsedFolders: SidebarCollapsedFolders
  let onSignInAgain: () -> Void
  let onShowSettings: () -> Void
  let onShowClassificationSettings: () -> Void
  @Environment(ForegroundSession.self)
  private var session
  @Environment(\.accessibilityReduceMotion)
  private var reduceMotion
  /// The caret glyph and its gap; `ScopeRowLayout` keeps the touch target.
  @ScaledMetric(relativeTo: .body)
  private var scaledCaretColumn: CGFloat = 24

  var body: some View {
    List {
      SyncFailureSection(onSignInAgain: onSignInAgain)
      ClassificationFailureSection(onOpenSettings: onShowClassificationSettings)
      Section {
        scopeRow(.allArticles, title: "All Articles", count: badgeCounts.allArticles)
      }
      ForEach(folderGroups) { group in
        Section {
          ForEach(ScopeFolderRow.rows(of: group, isExpanded: collapsedFolders[isExpanded: group.label])) { row in
            switch row {
            case .folder(let group, let isExpanded):
              folderRow(group, isExpanded: isExpanded)
            case .category(let category):
              categoryRow(category, textInset: caretColumnWidth)
            }
          }
        }
      }
      if !rootCategories.isEmpty {
        Section {
          ForEach(rootCategories) { categoryRow($0, textInset: 0) }
        }
      }
    }
    .listStyle(.insetGrouped)
    .navigationLinkIndicatorVisibility(.hidden)
    .navigationTitle("Feeder")
    .refreshable { await session.refreshReadState() }
    .toolbar {
      ToolbarItem(placement: .primaryAction) {
        Button("Settings", systemImage: "gearshape", action: onShowSettings)
      }
      StatusSubtitleToolbar()
    }
  }

  private var caretColumnWidth: CGFloat {
    ScopeRowLayout.caretColumnWidth(scaled: scaledCaretColumn)
  }

  /// The caret and the link are separate touch targets and separate
  /// accessibility elements. A default-style button would fire with every tap
  /// on the row, so the caret uses the borderless style.
  private func folderRow(_ group: ScopeFolderGroup, isExpanded: Bool) -> some View {
    let count = badgeCounts.byFolder[group.label, default: 0]
    return HStack(spacing: 0) {
      Button {
        withAnimation(reduceMotion ? nil : .default) {
          collapsedFolders[isExpanded: group.label].toggle()
        }
      } label: {
        Image(systemName: isExpanded ? "chevron.down" : "chevron.forward")
          .foregroundStyle(.secondary)
          .frame(width: caretColumnWidth, alignment: .leading)
          .frame(minHeight: ScopeRowLayout.minimumTouchTarget)
          .contentShape(.rect)
      }
      .buttonStyle(.borderless)
      .accessibilityLabel(ScopeRowAccessibility.caretLabel(folderName: group.displayName))
      .accessibilityValue(ScopeRowAccessibility.caretValue(isExpanded: isExpanded))
      NavigationLink(value: ReadingRoute.scope(.folder(group.label))) {
        Text(group.displayName)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      .accessibilityValue(ScopeRowAccessibility.unreadValue(count))
    }
    .accessibilityElement(children: .contain)
    .badge(count)
  }

  private func categoryRow(_ category: ScopeCategory, textInset: CGFloat) -> some View {
    scopeRow(
      .category(category.label), title: category.displayName,
      count: badgeCounts.byCategory[category.label, default: 0], textInset: textInset)
  }

  private func scopeRow(_ selection: SidebarSelection, title: String, count: Int, textInset: CGFloat = 0) -> some View {
    NavigationLink(value: ReadingRoute.scope(selection)) {
      Text(title)
        .padding(.leading, textInset)
    }
    .badge(count)
    .accessibilityValue(ScopeRowAccessibility.unreadValue(count))
  }
}

// MARK: - Previews

@MainActor
private func scopeListPreview(
  syncEngine: SyncEngine = SyncEngine.preview(), classification: ClassificationEngine = ClassificationEngine(),
  collapsedFolderLabels: Set<String> = [], technologyName: String = "Technology"
) -> some View {
  let snapshot = UnreadCountsSnapshot(
    categoryCounts: ["apple": 3, "world": 12, "movies": 4], folderCounts: ["technology": 3, "media": 4],
    unreadFeedbinEntryIDs: Set(1...20), unreadIDByCategory: [:], unreadIDByFolder: [:], totalUnread: 20)
  return NavigationStack {
    ScopeListPreviewHost(
      badgeCounts: SidebarBadgeCounts(snapshot: snapshot, pendingReadIDs: []),
      folderGroups: [
        ScopeFolderGroup(
          label: "technology", displayName: technologyName,
          categories: [
            ScopeCategory(label: "apple", displayName: "Apple"),
            ScopeCategory(label: "ai", displayName: "AI"),
          ]),
        ScopeFolderGroup(
          label: "media", displayName: "Media",
          categories: [ScopeCategory(label: "movies", displayName: "Movies")]),
      ],
      collapsedFolders: SidebarCollapsedFolders(labels: collapsedFolderLabels))
  }
  .environment(syncEngine)
  .environment(classification)
  .environment(ForegroundSession(syncEngine: syncEngine, classificationEngine: classification))
}

/// Holds the collapse state, so a folder expands and collapses in the canvas.
private struct ScopeListPreviewHost: View {
  let badgeCounts: SidebarBadgeCounts
  let folderGroups: [ScopeFolderGroup]
  @State
  var collapsedFolders: SidebarCollapsedFolders

  var body: some View {
    ScopeListView(
      badgeCounts: badgeCounts, folderGroups: folderGroups,
      rootCategories: [
        ScopeCategory(label: "world", displayName: "World News"),
        ScopeCategory(label: "uncategorized", displayName: "Uncategorized"),
      ],
      collapsedFolders: $collapsedFolders, onSignInAgain: {}, onShowSettings: {}, onShowClassificationSettings: {})
  }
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

#Preview("Scopes - Folders Expanded") {
  scopeListPreview(syncEngine: syncedEngine())
}

#Preview("Scopes - Folders Collapsed") {
  scopeListPreview(syncEngine: syncedEngine(), collapsedFolderLabels: ["technology", "media"])
}

#Preview("Scopes - Long Folder Name") {
  scopeListPreview(
    syncEngine: syncedEngine(), technologyName: "Technology, Science, and the Business of Consumer Electronics")
}

#Preview("Scopes - One Folder Collapsed, Largest Text") {
  scopeListPreview(
    syncEngine: syncedEngine(), collapsedFolderLabels: ["media"],
    technologyName: "Technology, Science, and the Business of Consumer Electronics"
  )
  .dynamicTypeSize(.accessibility5)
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
