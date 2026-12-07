import SwiftData
import SwiftUI

/// The reading stack of the iPhone: the scope list, the article list of a
/// scope, and one article. It owns the scene's `TimelineState` and sends it
/// the accepted selections and read intents, as `ContentView` does on the Mac.
struct ReadingRootView: View {
  /// The scene reads and writes the store only through these actors.
  let store: StoreActors
  @Environment(SyncEngine.self)
  private var syncEngine
  @Environment(\.modelContext)
  private var modelContext
  @Environment(\.scenePhase)
  private var scenePhase
  @Environment(ForegroundSession.self)
  private var session
  @Query(sort: \Folder.sortOrder)
  private var folders: [Folder]
  @Query(sort: \Category.sortOrder)
  private var allCategories: [Category]
  @Query(filter: #Predicate<Category> { $0.folderLabel == nil }, sort: \Category.sortOrder)
  private var rootCategories: [Category]
  @State
  private var timeline: TimelineState
  /// `ReadOverlayEnvironment` builds it again only when the snapshot or the
  /// read overlay changes.
  @State
  private var badgeCounts: SidebarBadgeCounts = .empty
  @State
  private var path: [ReadingRoute] = []
  /// The live model of the open article. Only the article change of `path`,
  /// the account switch reset, and the retention purge write it.
  @State
  private var selectedEntry: Entry?
  /// One filter for the scope list and every article list. It stays when the
  /// user goes back, and it is not stored. Only the lists read it, through
  /// `filterBinding`. `body` must not read it, so that a mode switch does not
  /// evaluate `body` and build the scope rows again.
  @State
  private var filter: ArticleFilter = .unread
  /// The scope whose Mark All as Read waits for the alert answer. The stack
  /// hosts the alert, so the pop after the answer does not remove its host.
  @State
  private var markAllReadTarget: SidebarSelection?
  @State
  private var isSignInPresented = false
  /// The Settings sheet and the pane that it opens on.
  @State
  private var settingsSheet: SettingsSheet?
  /// The same key as the Mac sidebar. The value does not sync to other devices.
  @AppStorage("sidebar.collapsedFolders")
  private var collapsedFolders: SidebarCollapsedFolders = .init()

  init(store: StoreActors, readQueue: SyncEngine) {
    self.store = store
    _timeline = State(initialValue: TimelineState(store: store, readQueue: readQueue))
  }

  var body: some View {
    NavigationStack(path: $path) {
      ScopeListView(
        counts: badgeCounts, hasCounts: timeline.hasUnreadSnapshot, folderGroups: folderGroups,
        rootCategories: rootCategoryRows, filter: filterBinding, collapsedFolders: $collapsedFolders,
        onSignInAgain: { isSignInPresented = true }, onShowSettings: { settingsSheet = SettingsSheet(route: nil) },
        onShowClassificationSettings: { settingsSheet = SettingsSheet(route: .classification) }
      )
      .navigationDestination(for: ReadingRoute.self) { route in
        destination(for: route)
      }
    }
    .modifier(ReadOverlayEnvironment(timeline: timeline, badgeCounts: $badgeCounts))
    .onChange(of: ReadingPath.scope(in: path)) { _, scope in
      // A new list fetches its own first page, so no list refresh.
      timeline.flushPendingReads(.sidebarChange)
      if scope == nil { timeline.articleListClosed() }
    }
    .onChange(of: ReadingPath.article(in: path)) { _, id in
      selectArticle(id)
    }
    .onChange(of: scenePhase) {
      if scenePhase == .active {
        timeline.sceneBecameActive()
      } else {
        timeline.flushPendingReads(.sceneInactive)
      }
    }
    .modifier(
      TimelineRefreshTasks(
        timeline: timeline, cutoffDate: syncEngine.queryCutoffDate, folderCount: folders.count,
        categoryCount: allCategories.count, selectedFeedbinEntryID: selectedEntry?.feedbinEntryID)
    )
    .modifier(
      AccountSwitchWindowReset(timeline: timeline, selectedEntryID: articleBinding, selectedEntry: $selectedEntry)
    )
    .modifier(TimelineSignalRouterModifier(timeline: timeline))
    .modifier(
      CategoryFolderChangeTrigger(
        categoryFolderLabels: allCategories.map(\.folderLabel), onChange: { timeline.categoryFoldersChanged() })
    )
    .alert("Mark All as Read", isPresented: isMarkAllReadAlertPresented, presenting: markAllReadTarget) { target in
      Button("Mark All as Read") { markAllAsRead(target) }
      Button("Cancel", role: .cancel) {}
    } message: { _ in
      Text("The unread articles in this list become read.")
    }
    .sheet(isPresented: $isSignInPresented) {
      SignInSheet(isPresented: $isSignInPresented)
    }
    .sheet(item: $settingsSheet) { sheet in
      SettingsScreen(initialRoute: sheet.route)
    }
    .task(id: session.sessionStartCount) {
      guard session.sessionStartCount > 0 else { return }
      await purgeExpiredEntries()
    }
    // On the stack, not on a screen in it: a push must not run it. Only the
    // account gate removes the stack.
    .onDisappear { timeline.windowClosed() }
  }

  // MARK: - Destinations

  @ViewBuilder
  private func destination(for route: ReadingRoute) -> some View {
    switch route {
    case .scope(let selection):
      TimelineView(
        selection: selection, title: title(of: selection), cutoffDate: syncEngine.queryCutoffDate,
        accountDataVersion: timeline.accountDataVersion, refreshVersion: timeline.listVersion,
        pinnedFeedbinEntryID: selectedEntry?.feedbinEntryID, filter: filterBinding,
        scopeUnreadCount: timeline.hasUnreadSnapshot ? badgeCounts.unreadCount(of: selection) : nil,
        reader: store.reader, onToggleRead: toggleRowRead, onMarkAllRead: { markAllReadTarget = $0 },
        onRenderedUnreadChange: { timeline.visibleEntriesChanged(renderedUnreadIDs: $0) },
        onSignInAgain: { isSignInPresented = true })
    case .article(let id):
      if let selectedEntry, selectedEntry.persistentModelID == id {
        ArticleReaderView(
          entry: selectedEntry,
          isRead: timeline.isRead(feedbinEntryID: selectedEntry.feedbinEntryID, storeIsRead: selectedEntry.isRead),
          onToggleRead: { toggleRead(feedbinEntryID: selectedEntry.feedbinEntryID, storeIsRead: selectedEntry.isRead) })
      } else {
        ArticleUnavailableView()
      }
    }
  }

  private func title(of selection: SidebarSelection) -> String {
    switch selection {
    case .allArticles: "All Articles"
    case .folder(let label): folders.first { $0.label == label }?.displayName ?? "Articles"
    case .category(let label): allCategories.first { $0.label == label }?.displayName ?? "Articles"
    }
  }

  // MARK: - Scope rows

  /// Only folders that hold a category show, as on the Mac.
  private var folderGroups: [ScopeFolderGroup] {
    folders.compactMap { folder in
      let categories = allCategories.inFolder(folder.label)
      guard !categories.isEmpty else { return nil }
      return ScopeFolderGroup(
        label: folder.label, displayName: folder.displayName,
        categories: categories.map { ScopeCategory(label: $0.label, displayName: $0.displayName) })
    }
  }

  private var rootCategoryRows: [ScopeCategory] {
    rootCategories.map { ScopeCategory(label: $0.label, displayName: $0.displayName) }
  }

  /// The binding of both lists. A change flushes the overlay once.
  private var filterBinding: Binding<ArticleFilter> {
    Binding(
      get: { filter },
      set: { next in
        guard next != filter else { return }
        filter = next
        timeline.flushPendingReads(.filterChange)
      })
  }

  // MARK: - Selection

  /// The article of `path` as an optional ID. Setting `nil` pops the article
  /// and keeps the scope.
  private var articleBinding: Binding<PersistentIdentifier?> {
    Binding(
      get: { ReadingPath.article(in: path) },
      set: { id in
        if id == nil { path = ReadingPath.closingArticle(path) }
      })
  }

  /// The single writer of `selectedEntry` for a path change. A row of an entry
  /// that an account switch or a retention purge deleted can stay until the
  /// list refreshes; its model must not be read.
  private func selectArticle(_ id: PersistentIdentifier?) {
    let entry = id.flatMap { syncEngine.isDeletedEntry($0) ? nil : modelContext.model(for: $0) as? Entry }
    selectedEntry = entry
    if let entry {
      timeline.entrySelected(feedbinEntryID: entry.feedbinEntryID, isRead: entry.isRead)
    }
  }

  // MARK: - Retention

  /// The purge of each start of the periodic sync. It keeps the article that
  /// is open when the purge starts. A tap while the purge runs can still open
  /// an article that the purge deletes: the guard of deleted entries covers it
  /// only after the purge returns, and the article then closes.
  private func purgeExpiredEntries() async {
    let kept = selectedEntry.map { Set([$0.feedbinEntryID]) } ?? []
    let deleted = await syncEngine.purgeExpiredEntries(keeping: kept)
    let closed = ReadingPath.closingArticle(path, deleted: deleted)
    guard closed != path else { return }
    selectedEntry = nil
    path = closed
  }

  // MARK: - Read state

  /// A row of a deleted entry belongs to the previous account or left the
  /// store, so its ID must not reach the read queues.
  private func toggleRowRead(_ row: EntryRowDTO) {
    guard !syncEngine.isDeletedEntry(row.persistentID) else { return }
    toggleRead(feedbinEntryID: row.feedbinEntryID, storeIsRead: row.isRead)
  }

  private func toggleRead(feedbinEntryID id: Int, storeIsRead: Bool) {
    if timeline.isRead(feedbinEntryID: id, storeIsRead: storeIsRead) {
      timeline.markUnread(feedbinEntryID: id)
    } else {
      timeline.markRead(feedbinEntryID: id)
    }
  }

  private var isMarkAllReadAlertPresented: Binding<Bool> {
    Binding(
      get: { markAllReadTarget != nil },
      set: { isPresented in
        if !isPresented { markAllReadTarget = nil }
      })
  }

  /// The answer of the alert. The list returns to the scope list for every
  /// outcome of the write: the write task belongs to `timeline`, so the pop
  /// does not cancel it, and the flush of the pop leaves it running.
  private func markAllAsRead(_ target: SidebarSelection) {
    guard filter == .unread else { return }
    let plan = markAllReadPlan(
      for: target, currentSelection: ReadingPath.scope(in: path), snapshot: timeline.unreadSnapshot)
    timeline.markAllAsRead(plan)
    path = []
  }
}

/// Passes the read overlays of the window to the rows, and builds the badge
/// counts again when the snapshot or the read overlay changes. These reads
/// sit here and not in `ReadingRootView.body`: an overlay change, for example
/// the flush of a mode switch, must not evaluate that body.
private struct ReadOverlayEnvironment: ViewModifier {
  let timeline: TimelineState
  @Binding
  var badgeCounts: SidebarBadgeCounts

  func body(content: Content) -> some View {
    content
      .environment(\.pendingReadIDs, timeline.pendingReadIDs)
      .environment(\.pendingUnreadIDs, timeline.pendingUnreadIDs)
      .onChange(of: timeline.unreadSnapshot, initial: true) { updateBadgeCounts() }
      .onChange(of: timeline.pendingReadIDs) { updateBadgeCounts() }
  }

  /// The cached snapshot less the optimistic reads. Never a new aggregation.
  private func updateBadgeCounts() {
    let counts = SidebarBadgeCounts(snapshot: timeline.unreadSnapshot, pendingReadIDs: timeline.pendingReadIDs)
    if counts != badgeCounts { badgeCounts = counts }
  }
}

/// The article route of an entry that the store no longer holds.
struct ArticleUnavailableView: View {
  var body: some View {
    ContentUnavailableView("Article Unavailable", systemImage: "doc.text")
  }
}

/// The Feedbin sign-in in a sheet, for an expired sign-in and for the account
/// edit in Settings. A saved account starts one sync.
struct SignInSheet: View {
  @Binding
  var isPresented: Bool
  @Environment(SyncEngine.self)
  private var syncEngine
  @Environment(ForegroundSession.self)
  private var session

  var body: some View {
    NavigationStack {
      SignInView(title: "Feedbin Account", username: syncEngine.account.storedUsername ?? "") {
        isPresented = false
        session.requestSync()
      }
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { isPresented = false }
        }
      }
    }
  }
}

// MARK: - Previews

#Preview("Reading - Seeded") {
  ReadingRootPreviewHost(seed: true)
}

#Preview("Reading - Empty Store") {
  ReadingRootPreviewHost(seed: false)
}

#Preview("Article Unavailable") {
  NavigationStack {
    ArticleUnavailableView()
  }
}

/// Builds the store actors for a preview container before the stack exists,
/// as the app does after its bootstrap.
private struct ReadingRootPreviewHost: View {
  let seed: Bool
  @State
  private var container = PreviewSupport.makeContainer()
  @State
  private var syncEngine = SyncEngine.preview()
  @State
  private var classificationEngine = ClassificationEngine()
  @State
  private var store: StoreActors?

  var body: some View {
    Group {
      if let store {
        ReadingRootView(store: store, readQueue: syncEngine)
      } else {
        ProgressView()
      }
    }
    .task {
      if seed { seedPreviewData(in: container.mainContext) }
      let writer = await DataWriter.makeDetached(modelContainer: container)
      let reader = await DataReader.makeDetached(modelContainer: container)
      syncEngine.attachWriter(writer)
      store = StoreActors(writer: writer, reader: reader)
    }
    .environment(syncEngine)
    .environment(classificationEngine)
    .environment(ForegroundSession(syncEngine: syncEngine, classificationEngine: classificationEngine))
    .modelContainer(container)
  }

  private func seedPreviewData(in context: ModelContext) {
    let folder = Folder(label: "technology", displayName: "Technology", sortOrder: 0)
    let apple = Category(
      label: "apple", displayName: "Apple", categoryDescription: "Apple", sortOrder: 0, folderLabel: "technology")
    let world = Category(label: "world_news", displayName: "World News", categoryDescription: "World", sortOrder: 1)
    let feed = Feed(
      feedbinSubscriptionID: 1, feedbinFeedID: 1, title: "The Verge", feedURL: "https://theverge.com/rss",
      siteURL: "https://theverge.com", createdAt: .now)
    context.insert(folder)
    context.insert(apple)
    context.insert(world)
    context.insert(feed)
    for index in 1...5 {
      let published = Date.now.addingTimeInterval(-Double(index) * 900)
      let entry = Entry(
        feedbinEntryID: index, title: "Sample story \(index)", author: "Feeder Bot",
        url: "https://example.com/\(index)", content: "<p>Sample article \(index).</p>", summary: "Sample \(index)",
        extractedContentURL: nil, publishedAt: published, createdAt: published)
      entry.feed = feed
      entry.primaryCategory = "apple"
      entry.primaryFolder = "technology"
      entry.isClassified = true
      entry.isRead = index > 3
      entry.formattedPublishedTime = formatEntryTime(published)
      entry.displayDomain = "theverge.com"
      entry.plainText = "Sample article \(index)."
      entry.summaryPlainText = "Sample article \(index)."
      context.insert(entry)
    }
    try? context.save()
  }
}
