import SwiftData
import SwiftUI

/// Mark All as Read is enabled only in Unread mode while the scope can hold
/// an unread article. The count is the scope badge count, so a row that the
/// user read and that still shows dimmed counts as read. With no unread
/// snapshot (`scopeUnreadCount` is `nil`), the resolved article list decides:
/// `listHasUnreadRow` is `nil` while the list is not resolved, and the button
/// is then disabled.
enum MarkAllReadAvailability {
  static func isEnabled(filter: ArticleFilter, scopeUnreadCount: Int?, listHasUnreadRow: Bool?) -> Bool {
    guard filter == .unread else { return false }
    if let scopeUnreadCount { return scopeUnreadCount > 0 }
    return listHasUnreadRow ?? false
  }
}

/// The article list of one sidebar scope on the iPhone, newest first and
/// grouped by day as on the Mac. `TimelineListModel` owns the loaded window;
/// this view only starts its fetches and renders its rows.
struct TimelineView: View {
  let selection: SidebarSelection
  let title: String
  let cutoffDate: Date
  /// A bump after the delete of a previous account's data reads the list again.
  let accountDataVersion: Int
  /// A bump reads the loaded window again (`TimelineState.listVersion`).
  let refreshVersion: Int
  /// The open article keeps its row whatever the filter says.
  let pinnedFeedbinEntryID: Int?
  @Binding
  var filter: ArticleFilter
  /// `nil` while no unread snapshot is available. The resolved list then
  /// decides (`MarkAllReadAvailability`).
  let scopeUnreadCount: Int?
  let onToggleRead: (EntryRowDTO) -> Void
  /// Asks to mark the scope read. The caller confirms with the user first.
  let onMarkAllRead: (SidebarSelection) -> Void
  /// The unread rows of the loaded window changed.
  let onRenderedUnreadChange: (Set<Int>) -> Void
  let onSignInAgain: () -> Void
  /// Owned by the reading stack, so the decoded favicons outlive a pop.
  let faviconStore: FaviconStore
  private let reader: DataReader

  @Environment(SyncEngine.self)
  private var syncEngine
  @Environment(ForegroundSession.self)
  private var session
  @State
  private var model: TimelineListModel

  init(
    selection: SidebarSelection, title: String, cutoffDate: Date, accountDataVersion: Int, refreshVersion: Int,
    pinnedFeedbinEntryID: Int?, filter: Binding<ArticleFilter>, scopeUnreadCount: Int?, reader: DataReader,
    faviconStore: FaviconStore, onToggleRead: @escaping (EntryRowDTO) -> Void, onMarkAllRead: @escaping (SidebarSelection) -> Void,
    onRenderedUnreadChange: @escaping (Set<Int>) -> Void, onSignInAgain: @escaping () -> Void
  ) {
    self.selection = selection
    self.title = title
    self.cutoffDate = cutoffDate
    self.accountDataVersion = accountDataVersion
    self.refreshVersion = refreshVersion
    self.pinnedFeedbinEntryID = pinnedFeedbinEntryID
    _filter = filter
    self.scopeUnreadCount = scopeUnreadCount
    self.onToggleRead = onToggleRead
    self.onMarkAllRead = onMarkAllRead
    self.onRenderedUnreadChange = onRenderedUnreadChange
    self.onSignInAgain = onSignInAgain
    self.faviconStore = faviconStore
    self.reader = reader
    _model = State(initialValue: TimelineListModel(reader: reader))
  }

  var body: some View {
    content
      .navigationTitle(title)
      .toolbar {
        StatusSubtitleToolbar()
      }
      .feederBottomBar {
        Button("Mark All as Read", systemImage: ReadStateSymbol.markRead) {
          onMarkAllRead(selection)
        }
        .disabled(!isMarkAllReadEnabled)
      } center: {
        ArticleFilterPicker(filter: $filter)
      } trailing: {
        EmptyView()
      }
      .task(id: query) {
        model.pinnedFeedbinEntryID = pinnedFeedbinEntryID
        await model.show(query, refreshVersion: refreshVersion)
      }
      .task(id: refreshVersion) {
        model.pinnedFeedbinEntryID = pinnedFeedbinEntryID
        await model.refresh(version: refreshVersion)
      }
      .task(id: model.feedIDs) {
        await faviconStore.ensureLoaded(feedIDs: model.feedIDs) { ids in
          try await reader.fetchFaviconData(feedbinFeedIDs: ids)
        }
      }
      .onChange(of: model.renderedUnreadIDs, initial: true) { _, ids in
        onRenderedUnreadChange(ids)
      }
  }

  @ViewBuilder
  private var content: some View {
    switch displayState {
    case .blank, .list:
      List {
        ForEach(model.sections) { section in
          Section(section.label) {
            ForEach(section.rows) { row in
              ArticleRowLink(
                row: row, faviconImage: faviconStore.image(for: row.feedFeedbinID), onToggleRead: onToggleRead
              )
              .onAppear {
                if row.persistentID == model.appendTriggerID { model.requestAppend() }
              }
            }
          }
        }
      }
      .listStyle(.plain)
      .refreshable { await pullToRefresh() }
    case .authFailed, .offline, .error, .noArticles:
      ScrollableUnavailableView {
        TimelineUnavailableView(
          state: displayState, emptyListMessage: emptyListMessage, onSignInAgain: onSignInAgain)
      }
      .refreshable { await pullToRefresh() }
    }
  }

  private var query: TimelineQuery {
    TimelineQuery(
      scope: selection.entryScope, showRead: filter == .read, cutoffDate: cutoffDate,
      accountDataVersion: accountDataVersion)
  }

  /// Pull to refresh runs the read-state routine. A list whose fetch failed
  /// also loads again.
  private func pullToRefresh() async {
    await session.refreshReadState()
    if model.phase == .failed {
      await model.show(query, refreshVersion: refreshVersion)
    }
  }

  private var isMarkAllReadEnabled: Bool {
    MarkAllReadAvailability.isEnabled(
      filter: filter, scopeUnreadCount: scopeUnreadCount,
      listHasUnreadRow: model.phase == .resolved ? !model.renderedUnreadIDs.isEmpty : nil)
  }

  private var displayState: EntryListDisplayState {
    entryListDisplayState(
      phase: model.phase, hasSections: !model.sections.isEmpty, isAuthFailed: isAuthFailed,
      isOffline: syncEngine.lastError?.isNetworkError == true)
  }

  private var isAuthFailed: Bool {
    if case .authFailed = syncEngine.lastError { return true }
    return false
  }

  private var emptyListMessage: String {
    let place = selection == .allArticles ? "" : " in this category"
    return filter == .unread ? "No unread articles\(place)." : "No read articles\(place)."
  }
}

/// The article list states with no row: an expired sign-in, offline, a failed
/// fetch, and a list with no article.
private struct TimelineUnavailableView: View {
  let state: EntryListDisplayState
  let emptyListMessage: String
  let onSignInAgain: () -> Void

  var body: some View {
    switch state {
    case .authFailed:
      ContentUnavailableView {
        Label("Signed out of Feedbin", systemImage: "person.crop.circle.badge.exclamationmark")
      } description: {
        Text("Sign in again to resume syncing your feeds.")
      } actions: {
        Button("Sign In Again", action: onSignInAgain)
          .buttonStyle(.borderedProminent)
      }
    case .offline:
      ContentUnavailableView(
        "Offline", systemImage: "wifi.slash",
        description: Text("Connect to the internet to sync new articles."))
    case .error:
      ContentUnavailableView {
        Label("Couldn't Load Articles", systemImage: "exclamationmark.triangle")
      } description: {
        Text("Pull down to try again.")
      }
    case .noArticles, .blank, .list:
      ContentUnavailableView {
        Label("No Articles", systemImage: "newspaper")
      } description: {
        Text(emptyListMessage)
      }
    }
  }
}

// MARK: - Previews

/// Builds the reader for a preview container before the list exists.
private struct TimelinePreviewHost: View {
  var seed = true
  var filter: ArticleFilter = .unread
  /// False passes no unread snapshot, so the resolved list decides Mark All
  /// as Read.
  var hasSnapshot = true
  var syncEngine = SyncEngine.preview()
  var classificationEngine = ClassificationEngine()
  @State
  private var container = PreviewSupport.makeContainer()
  @State
  private var reader: DataReader?
  @State
  private var selectedFilter: ArticleFilter = .unread

  var body: some View {
    NavigationStack {
      if let reader {
        TimelineView(
          selection: .allArticles, title: "All Articles", cutoffDate: .distantPast, accountDataVersion: 0,
          refreshVersion: 0, pinnedFeedbinEntryID: nil, filter: $selectedFilter, scopeUnreadCount: hasSnapshot ? (seed ? 3 : 0) : nil,
          reader: reader, faviconStore: FaviconStore(),
          onToggleRead: { _ in }, onMarkAllRead: { _ in }, onRenderedUnreadChange: { _ in }, onSignInAgain: {})
      } else {
        ProgressView()
      }
    }
    .task {
      selectedFilter = filter
      if seed { seedRows(in: container.mainContext) }
      reader = await DataReader.makeDetached(modelContainer: container)
    }
    .environment(syncEngine)
    .environment(classificationEngine)
    .environment(ForegroundSession(syncEngine: syncEngine, classificationEngine: classificationEngine))
    .modelContainer(container)
  }

  private func seedRows(in context: ModelContext) {
    let feed = Feed(
      feedbinSubscriptionID: 1, feedbinFeedID: 1, title: "Preview Feed", feedURL: "https://preview.example.com/feed",
      siteURL: "https://preview.example.com", createdAt: .now)
    context.insert(feed)
    for index in 1...6 {
      let published = Date.now.addingTimeInterval(-Double(index) * 5_400)
      let entry = Entry(
        feedbinEntryID: index, title: "Article \(index) with a title that can wrap onto a second line",
        author: "Bot", url: "https://preview.example.com/\(index)", content: "<p>Excerpt.</p>",
        summary: "Excerpt", extractedContentURL: nil, publishedAt: published, createdAt: published)
      entry.feed = feed
      entry.isRead = index.isMultiple(of: 2)
      entry.formattedPublishedTime = formatEntryTime(published)
      entry.displayDomain = "preview.example.com"
      entry.plainText = "A short excerpt that fits the summary lines of the row."
      entry.summaryPlainText = "A short excerpt that fits the summary lines of the row."
      context.insert(entry)
    }
    try? context.save()
  }
}

@MainActor
private func failedSyncEngine(_ error: SyncError) -> SyncEngine {
  previewSyncEngine(lastError: error)
}

@MainActor
private func previewSyncEngine(
  isSyncing: Bool = false, fetched: Int = 0, total: Int = 0, daysSinceSync: Int? = nil, lastError: SyncError? = nil
) -> SyncEngine {
  let engine = SyncEngine.preview()
  engine.applyPreviewState(
    isSyncing: isSyncing, lastSyncDate: daysSinceSync.map { .now.addingTimeInterval(-Double($0) * 86_400) },
    lastError: lastError, fetchedCount: fetched, totalToFetch: total)
  return engine
}

@MainActor
private func previewClassificationEngine(
  classified: Int = 0, total: Int = 0, abort: ClassificationAbortReason? = nil
) -> ClassificationEngine {
  let engine = ClassificationEngine()
  engine.applyPreviewState(
    isClassifying: total > 0, classifiedCount: classified, totalToClassify: total, lastAbort: abort,
    provider: abort == nil ? nil : .vercel)
  return engine
}

#Preview("Timeline - Unread") {
  TimelinePreviewHost()
}

#Preview("Timeline - Read") {
  TimelinePreviewHost(filter: .read)
}

#Preview("Timeline - Bar, Largest Text") {
  TimelinePreviewHost()
    .dynamicTypeSize(.accessibility5)
}

#Preview("Timeline - No Articles, Mark All Disabled") {
  TimelinePreviewHost(seed: false)
}

#Preview("Timeline - No Snapshot, Unread Row") {
  TimelinePreviewHost(hasSnapshot: false)
}

#Preview("Timeline - No Snapshot, No Articles") {
  TimelinePreviewHost(seed: false, hasSnapshot: false)
}

#Preview("Timeline - Offline") {
  TimelinePreviewHost(
    seed: false, syncEngine: failedSyncEngine(.network("The Internet connection appears to be offline.")))
}

#Preview("Timeline - Signed Out") {
  TimelinePreviewHost(seed: false, syncEngine: failedSyncEngine(.authFailed("Invalid Feedbin credentials")))
}

#Preview("Timeline - Couldn't Load") {
  TimelineUnavailableView(state: .error, emptyListMessage: "", onSignInAgain: {})
}

#Preview("Timeline - Syncing") {
  TimelinePreviewHost(syncEngine: previewSyncEngine(isSyncing: true))
}

#Preview("Timeline - Fetching") {
  TimelinePreviewHost(syncEngine: previewSyncEngine(isSyncing: true, fetched: 480, total: 1_000))
}

#Preview("Timeline - Categorizing") {
  TimelinePreviewHost(
    syncEngine: previewSyncEngine(daysSinceSync: 0),
    classificationEngine: previewClassificationEngine(classified: 120, total: 480))
}

#Preview("Timeline - Sync Failed") {
  TimelinePreviewHost(syncEngine: failedSyncEngine(.other("Feedbin returned an unexpected response.")))
}

#Preview("Timeline - Categorizing Paused") {
  TimelinePreviewHost(
    syncEngine: previewSyncEngine(daysSinceSync: 0), classificationEngine: previewClassificationEngine(abort: .needsKey))
}

#Preview("Timeline - Updated Today") {
  TimelinePreviewHost(syncEngine: previewSyncEngine(daysSinceSync: 0))
}

#Preview("Timeline - Updated Yesterday") {
  TimelinePreviewHost(syncEngine: previewSyncEngine(daysSinceSync: 1))
}

#Preview("Timeline - Updated Earlier") {
  TimelinePreviewHost(syncEngine: previewSyncEngine(daysSinceSync: 5))
}

#Preview("Timeline - Categorizing, Largest Text") {
  TimelinePreviewHost(
    syncEngine: previewSyncEngine(daysSinceSync: 0),
    classificationEngine: previewClassificationEngine(classified: 9_999, total: 10_000)
  )
  .dynamicTypeSize(.accessibility5)
}

#Preview("Timeline - Updated Yesterday, Largest Text") {
  TimelinePreviewHost(syncEngine: previewSyncEngine(daysSinceSync: 1))
    .dynamicTypeSize(.accessibility5)
}

#Preview("Timeline - Fetching, Dark") {
  TimelinePreviewHost(syncEngine: previewSyncEngine(isSyncing: true, fetched: 480, total: 1_000))
    .preferredColorScheme(.dark)
}

#Preview("Timeline - Updated Today, Dark") {
  TimelinePreviewHost(syncEngine: previewSyncEngine(daysSinceSync: 0))
    .preferredColorScheme(.dark)
}
