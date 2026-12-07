import SwiftUI

/// One folder of the scope list and the categories in it, in sidebar order.
nonisolated struct ScopeFolderGroup: Equatable, Identifiable, Sendable {
  let label: String
  let displayName: String
  let categories: [ScopeCategory]

  var id: String { label }

  /// The category rows below the folder row: all categories while the folder
  /// is expanded, none while it is collapsed. It returns the stored array, so
  /// a render builds no new collection.
  func visibleCategories(isExpanded: Bool) -> [ScopeCategory] {
    isExpanded ? categories : []
  }
}

/// One category row of the scope list.
nonisolated struct ScopeCategory: Equatable, Identifiable, Sendable {
  let label: String
  let displayName: String

  var id: String { label }
}

/// The folders and categories of the scope list, in sidebar order. Only
/// folders that hold a category show, as in the Mac sidebar.
nonisolated struct ScopeTaxonomy: Equatable, Sendable {
  let folderGroups: [ScopeFolderGroup]
  let rootCategories: [ScopeCategory]
  /// The folder label of each category, in category order. A change means
  /// that a category moved, or that a category was added or removed.
  let categoryFolderLabels: [String?]
  /// A folder and a category can share a label, so each has its own map.
  let folderNames: [String: String]
  let categoryNames: [String: String]

  /// The title of the article list of a scope.
  func title(of selection: SidebarSelection) -> String {
    switch selection {
    case .allArticles: "All Articles"
    case .folder(let label): folderNames[label] ?? "Articles"
    case .category(let label): categoryNames[label] ?? "Articles"
    }
  }
}

extension ScopeTaxonomy {
  /// `folders` and `categories` must be in their sort order.
  @MainActor
  init(folders: [Folder], categories: [Category]) {
    folderGroups = folders.compactMap { folder in
      let inFolder = categories.inFolder(folder.label)
      guard !inFolder.isEmpty else { return nil }
      return ScopeFolderGroup(
        label: folder.label, displayName: folder.displayName,
        categories: inFolder.map { ScopeCategory(label: $0.label, displayName: $0.displayName) })
    }
    rootCategories = categories.compactMap {
      $0.folderLabel == nil ? ScopeCategory(label: $0.label, displayName: $0.displayName) : nil
    }
    categoryFolderLabels = categories.map(\.folderLabel)
    folderNames = Dictionary(folders.map { ($0.label, $0.displayName) }, uniquingKeysWith: { first, _ in first })
    categoryNames = Dictionary(
      categories.map { ($0.label, $0.displayName) }, uniquingKeysWith: { first, _ in first })
  }
}

/// The level of a scope row that has no caret.
nonisolated enum ScopeRowLevel: Sendable {
  /// All Articles and the categories outside a folder.
  case topLevel
  /// A category inside a folder.
  case folderChild
}

/// The geometry of the folder caret and of the rows below it.
nonisolated enum ScopeRowLayout {
  /// The smallest touch target of the caret, in points.
  static let minimumTouchTarget: CGFloat = 44

  /// The width of the caret column. It grows with Dynamic Type and never goes
  /// below the touch target. The category rows of a folder start their text
  /// at this inset, so it lines up with the folder name.
  static func caretColumnWidth(scaled: CGFloat) -> CGFloat {
    max(minimumTouchTarget, scaled)
  }

  /// The leading inset of the row text. A folder child starts its text at the
  /// caret column width, where the folder name starts; a top-level row has no
  /// inset.
  static func textInset(for level: ScopeRowLevel, caretColumnWidth: CGFloat) -> CGFloat {
    switch level {
    case .topLevel: 0
    case .folderChild: caretColumnWidth
    }
  }
}

/// The VoiceOver text of the scope rows. The caret and the folder name are
/// two elements, each with its own action.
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

/// Which scope rows show under the Read/Unread filter, and the badge of each.
/// The view asks once for each row, so no row collection is built. With
/// counts, a row shows in Unread mode exactly when its badge count is above
/// zero, so a shown row always has its count. Without counts, Unread mode
/// hides no row and shows no badge, so a missing snapshot hides no scope.
/// The filter never changes the stored collapse state of a folder.
struct ScopeRowFilter: Equatable {
  let filter: ArticleFilter
  let counts: SidebarBadgeCounts
  /// An unread snapshot of the current account is applied. Before it the
  /// counts read zero but are unknown.
  let hasCounts: Bool

  /// All Articles shows in both modes.
  var allArticlesBadge: Int {
    badge(counts.allArticles)
  }

  /// Unread mode with no unread article after the first snapshot.
  var showsNothingUnread: Bool {
    filter == .unread && hasCounts && counts.allArticles == 0
  }

  /// The folder count includes every unread article of the categories in
  /// the folder, so a folder with an unread child always shows.
  func showsFolder(_ label: String) -> Bool {
    !hidesRowsWithoutUnread || counts.byFolder[label, default: 0] > 0
  }

  func showsCategory(_ label: String) -> Bool {
    !hidesRowsWithoutUnread || counts.byCategory[label, default: 0] > 0
  }

  func folderBadge(_ label: String) -> Int {
    badge(counts.byFolder[label, default: 0])
  }

  func categoryBadge(_ label: String) -> Int {
    badge(counts.byCategory[label, default: 0])
  }

  private var hidesRowsWithoutUnread: Bool {
    filter == .unread && hasCounts
  }

  /// Read mode shows every row, so an unread count would not explain why a
  /// row shows. `.badge(0)` shows no badge.
  private func badge(_ count: Int) -> Int {
    hidesRowsWithoutUnread ? count : 0
  }
}

extension SidebarBadgeCounts {
  static let empty = SidebarBadgeCounts(snapshot: .empty, pendingReadIDs: [])

  /// The unread count of one scope: the snapshot less the optimistic reads.
  func unreadCount(of selection: SidebarSelection) -> Int {
    switch selection {
    case .allArticles: allArticles
    case .folder(let label): byFolder[label, default: 0]
    case .category(let label): byCategory[label, default: 0]
    }
  }
}

/// The segmented Read/Unread control of the bottom bar. The scope list and
/// the article list bind it to the same value.
struct ArticleFilterPicker: View {
  @Binding
  var filter: ArticleFilter

  var body: some View {
    Picker("Filter", selection: $filter) {
      ForEach(ArticleFilter.allCases, id: \.self) { filter in
        Text(filter.rawValue).tag(filter)
      }
    }
    .pickerStyle(.segmented)
  }
}

/// The first screen of the iPhone: the Mac sidebar content as a list. All
/// Articles comes first, then each folder with its categories, then the
/// categories outside a folder. The rows show no icon and no disclosure
/// indicator. In a folder row, the leading caret expands and collapses the
/// folder, and the folder name opens the folder timeline.
struct ScopeListView: View {
  let counts: SidebarBadgeCounts
  let hasCounts: Bool
  let folderGroups: [ScopeFolderGroup]
  let rootCategories: [ScopeCategory]
  @Binding
  var filter: ArticleFilter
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
        scopeRow(.allArticles, title: "All Articles", count: rowFilter.allArticlesBadge, level: .topLevel)
      }
      if rowFilter.showsNothingUnread {
        Section {
          ContentUnavailableView(
            "No Unread Articles", systemImage: "checkmark.circle",
            description: Text("Choose Read to see every category."))
        }
        .listRowBackground(Color.clear)
      }
      ForEach(folderGroups) { group in
        if rowFilter.showsFolder(group.label) {
          let isExpanded = collapsedFolders[isExpanded: group.label]
          Section {
            folderRow(group, isExpanded: isExpanded)
            ForEach(group.visibleCategories(isExpanded: isExpanded)) { category in
              if rowFilter.showsCategory(category.label) { categoryRow(category, level: .folderChild) }
            }
          }
        }
      }
      if !rootCategories.isEmpty && !rowFilter.showsNothingUnread {
        Section {
          ForEach(rootCategories) { category in
            if rowFilter.showsCategory(category.label) { categoryRow(category, level: .topLevel) }
          }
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
      ToolbarSpacer(.flexible, placement: .bottomBar)
      ToolbarItem(placement: .bottomBar) {
        ArticleFilterPicker(filter: $filter)
      }
      ToolbarSpacer(.flexible, placement: .bottomBar)
    }
  }

  private var rowFilter: ScopeRowFilter {
    ScopeRowFilter(filter: filter, counts: counts, hasCounts: hasCounts)
  }

  private var caretColumnWidth: CGFloat {
    ScopeRowLayout.caretColumnWidth(scaled: scaledCaretColumn)
  }

  /// The caret and the link must stay separate controls and separate
  /// accessibility elements: no single control toggles and opens the folder.
  /// The caret uses the borderless style, because a default-style button in a
  /// list row can take the tap of the whole row.
  private func folderRow(_ group: ScopeFolderGroup, isExpanded: Bool) -> some View {
    let count = rowFilter.folderBadge(group.label)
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

  private func categoryRow(_ category: ScopeCategory, level: ScopeRowLevel) -> some View {
    scopeRow(
      .category(category.label), title: category.displayName,
      count: rowFilter.categoryBadge(category.label), level: level)
  }

  private func scopeRow(_ selection: SidebarSelection, title: String, count: Int, level: ScopeRowLevel) -> some View {
    NavigationLink(value: ReadingRoute.scope(selection)) {
      Text(title)
        .padding(.leading, ScopeRowLayout.textInset(for: level, caretColumnWidth: caretColumnWidth))
    }
    .badge(count)
    .accessibilityValue(ScopeRowAccessibility.unreadValue(count))
  }
}

// MARK: - Previews

private let previewUnreadSnapshot = UnreadCountsSnapshot(
  categoryCounts: ["apple": 3, "world": 12, "movies": 4], folderCounts: ["technology": 3, "media": 4],
  unreadFeedbinEntryIDs: Set(1...20), unreadIDByCategory: [:], unreadIDByFolder: [:], totalUnread: 20)

/// The default shows Unread mode with unread articles in Apple, Movies, and
/// World News, so AI and Uncategorized do not show.
@MainActor
private func scopeListPreview(
  syncEngine: SyncEngine = SyncEngine.preview(), classification: ClassificationEngine = ClassificationEngine(),
  collapsedFolderLabels: Set<String> = [], technologyName: String = "Technology", filter: ArticleFilter = .unread,
  snapshot: UnreadCountsSnapshot = previewUnreadSnapshot, hasCounts: Bool = true
) -> some View {
  NavigationStack {
    ScopeListPreviewHost(
      badgeCounts: SidebarBadgeCounts(snapshot: snapshot, pendingReadIDs: []), hasCounts: hasCounts, filter: filter,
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
      collapsedFolders: SidebarCollapsedFolders(labels: collapsedFolderLabels)
    )
    .navigationDestination(for: ReadingRoute.self) { route in
      Text(String(describing: route))
    }
  }
  .environment(syncEngine)
  .environment(classification)
  .environment(ForegroundSession(syncEngine: syncEngine, classificationEngine: classification))
}

/// Holds the filter and the collapse state, so the filter switches and a
/// folder expands and collapses in the canvas.
private struct ScopeListPreviewHost: View {
  let badgeCounts: SidebarBadgeCounts
  let hasCounts: Bool
  @State
  var filter: ArticleFilter
  let folderGroups: [ScopeFolderGroup]
  @State
  var collapsedFolders: SidebarCollapsedFolders

  var body: some View {
    ScopeListView(
      counts: badgeCounts, hasCounts: hasCounts, folderGroups: folderGroups,
      rootCategories: [
        ScopeCategory(label: "world", displayName: "World News"),
        ScopeCategory(label: "uncategorized", displayName: "Uncategorized"),
      ],
      filter: $filter, collapsedFolders: $collapsedFolders, onSignInAgain: {}, onShowSettings: {},
      onShowClassificationSettings: {})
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

#Preview("Scopes - Read") {
  scopeListPreview(syncEngine: syncedEngine(), filter: .read)
}

#Preview("Scopes - Unread, Nothing Unread") {
  scopeListPreview(syncEngine: syncedEngine(), snapshot: .empty)
}

#Preview("Scopes - Unread, No Snapshot") {
  scopeListPreview(syncEngine: syncedEngine(), snapshot: .empty, hasCounts: false)
}

#Preview("Scopes - Unread, Nothing Unread, Largest Text") {
  scopeListPreview(syncEngine: syncedEngine(), snapshot: .empty)
    .dynamicTypeSize(.accessibility5)
}

#Preview("Scopes - Read, Largest Text") {
  scopeListPreview(syncEngine: syncedEngine(), filter: .read)
    .dynamicTypeSize(.accessibility5)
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

#Preview("Scopes - Synced, Unread") {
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
