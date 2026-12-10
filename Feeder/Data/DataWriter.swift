import Foundation
import OSLog
import SwiftData

// MARK: - Bootstrap

/// Outcome of `DataWriter.bootstrap()`. The action discriminates the two
/// legitimate startup paths: steady-state no-op, and first-launch seed of the
/// default taxonomy. Schema migration runs inside the `ModelContainer` open
/// via `FeederMigrationPlan`, never through bootstrap.
nonisolated struct BootstrapOutcome: Sendable, Equatable {
  enum Action: Sendable, Equatable {
    case skipped
    case seeded
  }
  let action: Action
  let feedCount: Int
  let entryCount: Int
  let categoryCount: Int
  let folderCount: Int
}

// MARK: - DataWriter Actor

/// `UserDefaults` key that marks the default taxonomy as seeded for this
/// install. It lives outside the SwiftData store so a custom migration stage
/// that empties the categories table cannot drop or hide it. Only Start Over
/// (`StoreRecovery.startOver`) clears it.
nonisolated let defaultsSeededUserDefaultsKey = "feeder.defaultsSeeded"

/// Minimal `Sendable` flag store behind the seeded-defaults sentinel.
/// `UserDefaults` is not `Sendable`, so it cannot cross the actor boundary
/// that `makeDetached` requires. Tests inject an isolated in-memory store, so
/// the flag from one test cannot suppress seeding in another.
nonisolated protocol SeededDefaultsFlagStore: Sendable {
  func isSeeded(forKey key: String) -> Bool
  func setSeeded(_ value: Bool, forKey key: String)
}

/// Production implementation over `AppDefaults.current`. Every call
/// re-resolves the suite instead of capturing the non-`Sendable` reference,
/// which keeps the wrapper itself `Sendable`.
nonisolated struct AppDefaultsFlagStore: SeededDefaultsFlagStore {
  func isSeeded(forKey key: String) -> Bool {
    AppDefaults.current.bool(forKey: key)
  }
  func setSeeded(_ value: Bool, forKey key: String) {
    AppDefaults.current.set(value, forKey: key)
  }
}

/// Background actor that owns every SwiftData write. All data pre-computation
/// — HTML stripping, date formatting — happens here, never on MainActor.
///
/// Off-main execution comes from the custom `BackgroundSerialModelExecutor`
/// binding, not from the `ModelActor` conformance: `DefaultSerialModelExecutor`
/// only serialises context access and runs on the awaiting caller's thread,
/// which is main for every MainActor call site (`STACK.md § 14`). Every
/// actor-isolated method asserts the off-main invariant.
actor DataWriter: ModelActor {
  nonisolated let modelExecutor: any ModelExecutor
  nonisolated let modelContainer: ModelContainer
  /// Flag store behind the seeded-defaults sentinel. `Sendable`, so it crosses
  /// the `Task.detached` boundary in `makeDetached`.
  nonisolated let defaultsFlagStore: any SeededDefaultsFlagStore
  /// Set only when the taxonomy sync is live (`TaxonomySync.attach`).
  private var taxonomyEditLink: TaxonomyEditLink?
  /// In memory only. An edit can commit, and its write to iCloud can wait,
  /// while a read of iCloud runs. A read that sees a write in flight applies
  /// nothing, and an older value never overwrites a newer one in iCloud.
  private var taxonomyEditSequence = 0
  private var taxonomyEditWritesInFlight = 0
  /// Set only while `CategoryAssignmentSync` holds a cloud engine.
  private(set) var categoryAssignmentLink: CategoryAssignmentLink?

  init(
    modelContainer: ModelContainer,
    defaultsFlagStore: any SeededDefaultsFlagStore = AppDefaultsFlagStore()
  ) {
    self.modelContainer = modelContainer
    self.defaultsFlagStore = defaultsFlagStore
    let context = ModelContext(modelContainer)
    context.autosaveEnabled = false
    // Own executor instance: `DefaultSerialModelExecutor` would run a write on
    // the caller's thread, and sharing the reader's instance would re-serialise
    // reads behind writes (`STACK.md § 14`).
    self.modelExecutor = BackgroundSerialModelExecutor(
      modelContext: context, queueLabel: "com.calmdonut.feeder.datawriter")
  }

  private static let logger = Logger(subsystem: "com.calmdonut.feeder", category: "DataWriter")

  // MARK: - Commit

  /// Save for a write operation of this actor. A failed save discards all
  /// pending changes, so a later save cannot commit them. An operation must
  /// finish every throwing fetch before its first mutation: a throw before
  /// `commit()` does not roll back.
  func commit() throws {
    do {
      try modelContext.save()
    } catch {
      discardPendingChanges()
      throw error
    }
  }

  /// `rollback()` alone leaves a changed model's new value in place, and the
  /// next save writes it. Any fetch after `rollback()` prevents that; the
  /// cause is unknown (`STACK.md § 14`). Keep the fetch after `rollback()`.
  private func discardPendingChanges() {
    modelContext.rollback()
    do {
      _ = try modelContext.fetchCount(FetchDescriptor<Folder>())
    } catch {
      Self.logger.error(
        "Fetch after a failed save failed: \(error.localizedDescription, privacy: .public)")
    }
  }

  // MARK: - Taxonomy sync

  func attachTaxonomyEditLink(_ link: TaxonomyEditLink) {
    taxonomyEditLink = link
  }

  func attachCategoryAssignmentLink(_ link: CategoryAssignmentLink?) {
    categoryAssignmentLink = link
  }

  /// Saves a user edit of a folder or a category, then writes the taxonomy to
  /// iCloud when the synced value changed from `before`. The bootstrap seed
  /// and a received taxonomy never write.
  private func commitTaxonomyEdit(from before: TaxonomyValue) async throws {
    try commit()
    applyPendingLabelsAfterTaxonomyCommit()
    guard let taxonomyEditLink else { return }
    let after: TaxonomyValue
    do {
      after = try currentTaxonomyValue()
    } catch {
      Self.logger.error("The read of the taxonomy after an edit failed")
      return
    }
    guard after != before else { return }
    taxonomyEditSequence += 1
    taxonomyEditWritesInFlight += 1
    defer { taxonomyEditWritesInFlight -= 1 }
    await taxonomyEditLink.editCommitted(after, taxonomyEditSequence)
  }

  /// Each user edit of the taxonomy reads it before and after the edit, and
  /// each read of iCloud reads it once (`STACK.md § 4 → Signposts`).
  private func currentTaxonomyValue() throws -> TaxonomyValue {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let signpost = perfSignposter.beginInterval(PerformanceSignpostName.taxonomySnapshot)
    defer { perfSignposter.endInterval(PerformanceSignpostName.taxonomySnapshot, signpost) }
    let folders = try modelContext.fetch(FetchDescriptor<Folder>())
    let categories = try modelContext.fetch(FetchDescriptor<Category>())
    return Self.taxonomyValue(folders: folders, categories: categories)
  }

  /// A category can join only a folder that the store holds.
  private static func requireFolder(_ folderLabel: String?, in value: TaxonomyValue) throws {
    guard let folderLabel, !value.folders.contains(where: { $0.label == folderLabel }) else { return }
    throw TaxonomyEditError.folderMissing
  }

  /// The taxonomy of the store, and whether the write of an edit to iCloud
  /// has not ended yet.
  func taxonomySnapshot() throws -> TaxonomySnapshot {
    TaxonomySnapshot(value: try currentTaxonomyValue(), isEditWriteInFlight: taxonomyEditWritesInFlight > 0)
  }

  private static func taxonomyValue(folders: [Folder], categories: [Category]) -> TaxonomyValue {
    let fallback = categories.first { $0.label == uncategorizedLabel }
    return TaxonomyValue(
      folders: folders.map {
        TaxonomyValue.Folder(label: $0.label, displayName: $0.displayName, sortOrder: $0.sortOrder)
      },
      categories: categories.filter { $0.label != uncategorizedLabel }.map {
        TaxonomyValue.Category(
          label: $0.label, displayName: $0.displayName, description: $0.categoryDescription,
          sortOrder: $0.sortOrder, folderLabel: $0.folderLabel)
      },
      fallback: TaxonomyValue.Fallback(description: fallback?.categoryDescription ?? fallbackSeedDescription))
  }

  /// Replace the folders and categories with a received taxonomy, in one
  /// commit. The articles of a removed category go to the fallback and keep
  /// their classified state. The articles of a moved category, and of a
  /// removed folder, get the new folder. A system category stays. The apply
  /// changes nothing when the store no longer holds `baseline`, the taxonomy
  /// that the caller read before it read `value`.
  func applyTaxonomy(_ value: TaxonomyValue, replacing baseline: TaxonomyValue) throws -> TaxonomyApplyOutcome {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let signpost = perfSignposter.beginInterval(PerformanceSignpostName.taxonomyApply)
    defer { perfSignposter.endInterval(PerformanceSignpostName.taxonomyApply, signpost) }
    let folders = try modelContext.fetch(FetchDescriptor<Folder>())
    let categories = try modelContext.fetch(FetchDescriptor<Category>())
    let current = Self.taxonomyValue(folders: folders, categories: categories)
    guard current != value else { return .unchanged }
    guard current == baseline else { return .localChanged }

    let targetFolders = Dictionary(uniqueKeysWithValues: value.folders.map { ($0.label, $0) })
    let targetCategories = Dictionary(uniqueKeysWithValues: value.categories.map { ($0.label, $0) })
    let fallback = categories.first { $0.label == uncategorizedLabel }
    let removedCategories = categories.filter {
      $0.label != uncategorizedLabel && !$0.isSystem && targetCategories[$0.label] == nil
    }
    let removedCategoryLabels = Set(removedCategories.map(\.label))
    let movedCategoryLabels = categories.compactMap { category -> String? in
      guard let target = targetCategories[category.label], target.folderLabel != category.folderLabel else {
        return nil
      }
      return category.label
    }
    let removedFolders = folders.filter { targetFolders[$0.label] == nil }
    let removedFolderLabels = removedFolders.map(\.label)
    let affectedCategoryLabels = Array(removedCategoryLabels) + movedCategoryLabels
    let entries = try modelContext.fetch(
      FetchDescriptor<Entry>(
        predicate: #Predicate<Entry> {
          affectedCategoryLabels.contains($0.primaryCategory) || removedFolderLabels.contains($0.primaryFolder)
        }))
    let pendingLabelRows = try pendingLabelAssignmentRows(knownLabels: Set(targetCategories.keys))
    let pendingLabelEntries = try entriesByID(pendingLabelRows.map(\.entryID))

    for folder in folders {
      guard let target = targetFolders[folder.label] else { continue }
      folder.displayName = target.displayName
      folder.sortOrder = target.sortOrder
    }
    let existingFolderLabels = Set(folders.map(\.label))
    for target in value.folders where !existingFolderLabels.contains(target.label) {
      modelContext.insert(Folder(label: target.label, displayName: target.displayName, sortOrder: target.sortOrder))
    }
    for folder in removedFolders { modelContext.delete(folder) }

    for category in categories {
      guard let target = targetCategories[category.label] else { continue }
      category.displayName = target.displayName
      category.categoryDescription = target.description
      category.sortOrder = target.sortOrder
      category.folderLabel = target.folderLabel
    }
    let existingCategoryLabels = Set(categories.map(\.label))
    for target in value.categories where !existingCategoryLabels.contains(target.label) {
      modelContext.insert(
        Category(
          label: target.label, displayName: target.displayName, categoryDescription: target.description,
          sortOrder: target.sortOrder, folderLabel: target.folderLabel))
    }
    if let fallback {
      fallback.categoryDescription = value.fallback.description
    } else {
      modelContext.insert(
        Category(
          label: uncategorizedLabel, displayName: "Uncategorized", categoryDescription: value.fallback.description,
          sortOrder: Int.max, isSystem: true))
    }
    for category in removedCategories { modelContext.delete(category) }

    let removedEntries = entries.filter { removedCategoryLabels.contains($0.primaryCategory) }
    for entry in entries where !removedCategoryLabels.contains(entry.primaryCategory) {
      entry.primaryFolder = targetCategories[entry.primaryCategory]?.folderLabel ?? ""
    }
    Self.reassign(removedEntries, toCategory: uncategorizedLabel, folder: fallback?.folderLabel ?? "")
    Self.applyPendingLabels(
      pendingLabelRows, to: pendingLabelEntries,
      folders: targetCategories.mapValues { $0.folderLabel ?? "" })
    try commit()
    Self.logger.info(
      "Applied a received taxonomy: \(removedCategories.count) categories removed, \(entries.count) entries updated")
    return .applied(categoriesChanged: current.categories != value.categories || current.fallback != value.fallback)
  }

  /// The removal paths change no `isClassified`: a classified article stays
  /// classified in its new category, and a pending article stays pending.
  private static func reassign(_ entries: [Entry], toCategory label: String, folder: String) {
    for entry in entries {
      entry.primaryCategory = label
      entry.primaryFolder = folder
    }
  }

  // MARK: - Bootstrap

  /// Construct a `DataWriter` on a detached background task: the init must
  /// happen off the main thread (`STACK.md § 0 → Actor boundaries`).
  static func makeDetached(
    modelContainer: ModelContainer,
    defaultsFlagStore: any SeededDefaultsFlagStore = AppDefaultsFlagStore()
  ) async -> DataWriter {
    await Task.detached(priority: .utility) {
      DataWriter(modelContainer: modelContainer, defaultsFlagStore: defaultsFlagStore)
    }.value
  }

  /// Reconcile the persistent store on launch.
  ///
  /// Three legitimate paths:
  /// - Seeded flag present → `.skipped`, whether or not the user has since
  ///   deleted default categories.
  /// - Seeded flag absent but `Category` rows exist → set the flag, then
  ///   `.skipped`. Re-seeding would let the `@Attribute(.unique) label` upsert
  ///   overwrite the user's edits on every default-labelled row.
  /// - Seeded flag absent and the categories table empty → seed the default
  ///   folders, categories, and the system `uncategorized` fallback, set the
  ///   flag, then `.seeded`.
  ///
  /// Every ingested article must keep its category assignment across schema
  /// bumps (`VISION.md → Core Principles`), so the flag lives outside the
  /// store and a migration that empties the categories table cannot trigger a
  /// re-seed.
  func bootstrap() throws -> BootstrapOutcome {
    // `BackgroundSerialModelExecutor` must keep every write off the main
    // thread. Asserted at the top of every actor-isolated method here
    // (`STACK.md § 5`).
    dispatchPrecondition(condition: .notOnQueue(.main))
    let action: BootstrapOutcome.Action

    if defaultsFlagStore.isSeeded(forKey: defaultsSeededUserDefaultsKey) {
      action = .skipped
    } else if try modelContext.fetchCount(FetchDescriptor<Category>()) > 0 {
      // A store written without the sentinel reaches this branch with the
      // flag absent and taxonomy present. Infer "already seeded" from the
      // `Category` rows and set the flag, or the `@Attribute(.unique) label`
      // upsert would overwrite the user's edits on every default-labelled
      // row. A new install hits neither branch and seeds below.
      defaultsFlagStore.setSeeded(true, forKey: defaultsSeededUserDefaultsKey)
      action = .skipped
    } else {
      try seedDefaultTaxonomy()
      try commit()
      defaultsFlagStore.setSeeded(true, forKey: defaultsSeededUserDefaultsKey)
      action = .seeded
    }

    return BootstrapOutcome(
      action: action,
      feedCount: try modelContext.fetchCount(FetchDescriptor<Feed>()),
      entryCount: try modelContext.fetchCount(FetchDescriptor<Entry>()),
      categoryCount: try modelContext.fetchCount(FetchDescriptor<Category>()),
      folderCount: try modelContext.fetchCount(FetchDescriptor<Folder>())
    )
  }

  /// Insert default folders, categories, and the system `uncategorized`
  /// fallback. Does not save — callers control the transaction boundary.
  private func seedDefaultTaxonomy() throws {
    for folder in DefaultCategoryData.folders {
      modelContext.insert(
        Folder(label: folder.label, displayName: folder.displayName, sortOrder: folder.sortOrder)
      )
    }
    for category in DefaultCategoryData.categories {
      modelContext.insert(
        Category(
          label: category.label,
          displayName: category.displayName,
          categoryDescription: category.description,
          sortOrder: category.sortOrder,
          folderLabel: category.folderLabel
        )
      )
    }
    modelContext.insert(
      Category(
        label: uncategorizedLabel,
        displayName: "Uncategorized",
        categoryDescription: Self.fallbackSeedDescription,
        sortOrder: Int.max,
        isSystem: true
      )
    )
  }

  static let fallbackSeedDescription = "Use only when no other category clearly matches."

  // MARK: - Feed persistence

  func syncFeeds(_ subscriptions: [FeedbinSubscription]) throws {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let descriptor = FetchDescriptor<Feed>()
    let existingFeeds = try modelContext.fetch(descriptor)
    let existingByID = Dictionary(uniqueKeysWithValues: existingFeeds.map { ($0.feedbinSubscriptionID, $0) })

    for sub in subscriptions {
      if let existing = existingByID[sub.id] {
        existing.title = sub.title
        existing.feedURL = sub.feedUrl
        existing.siteURL = sub.siteUrl
      } else {
        let feed = Feed(
          feedbinSubscriptionID: sub.id,
          feedbinFeedID: sub.feedId,
          title: sub.title,
          feedURL: sub.feedUrl,
          siteURL: sub.siteUrl,
          createdAt: sub.createdAt
        )
        modelContext.insert(feed)
      }
    }
    try commit()
  }

  // MARK: - Icon persistence

  /// Identify icon URLs that need downloading — URL changed or cached data is missing.
  /// Returns the set of distinct icon URLs that need fetching, without modifying any feeds.
  func iconURLsNeedingFetch(_ icons: [FeedbinIcon]) throws -> Set<String> {
    dispatchPrecondition(condition: .notOnQueue(.main))
    guard !icons.isEmpty else { return [] }
    let (iconsByHost, feeds) = try resolveIconMapping(icons)

    var needed: Set<String> = []
    for feed in feeds {
      if let iconURL = matchIconURL(feed: feed, iconsByHost: iconsByHost),
        feed.faviconURL != iconURL || feed.faviconData == nil
      {
        needed.insert(iconURL)
      }
    }
    return needed
  }

  /// Store the icon URL and the downloaded data of each feed whose icon URL
  /// changed or whose data is missing. Pass the full Feedbin list, so each
  /// feed resolves to the same icon URL as in `iconURLsNeedingFetch`. A feed
  /// whose icon has no data in `prefetchedData` keeps its URL and data.
  func syncIcons(_ icons: [FeedbinIcon], prefetchedData: [String: Data]) throws {
    dispatchPrecondition(condition: .notOnQueue(.main))
    guard !icons.isEmpty, !prefetchedData.isEmpty else { return }
    let signpost = perfSignposter.beginInterval(PerformanceSignpostName.feedIconWrite)
    defer { perfSignposter.endInterval(PerformanceSignpostName.feedIconWrite, signpost) }
    let (iconsByHost, feeds) = try resolveIconMapping(icons)

    var updated = 0
    for feed in feeds {
      if let iconURL = matchIconURL(feed: feed, iconsByHost: iconsByHost),
        feed.faviconURL != iconURL || feed.faviconData == nil,
        let data = prefetchedData[iconURL]
      {
        feed.faviconURL = iconURL
        feed.faviconData = data
        updated += 1
      }
    }

    if updated > 0 {
      try commit()
      Self.logger.info("Updated favicon URLs for \(updated) feeds")
    }
  }

  private func resolveIconMapping(_ icons: [FeedbinIcon]) throws -> ([String: String], [Feed]) {
    let iconsByHost = Dictionary(icons.map { ($0.host, $0.url) }, uniquingKeysWith: { first, _ in first })
    let feeds = try modelContext.fetch(FetchDescriptor<Feed>())
    return (iconsByHost, feeds)
  }

  private func matchIconURL(feed: Feed, iconsByHost: [String: String]) -> String? {
    guard let host = URL(string: feed.siteURL)?.host() else { return nil }
    let lookupHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    return iconsByHost[lookupHost] ?? iconsByHost[host]
  }

  // MARK: - Entry persistence

  /// Insert newly synced entries. An existing row is skipped, never
  /// re-written. While a category assignment link is attached, a new entry
  /// with a copy row gets its category at once and needs no classification.
  ///
  /// IMMUTABILITY INVARIANT: because existing rows are skipped, a persisted
  /// row's `(publishedAt, feedbinEntryID)` pair — the `EntryListCursor` sort
  /// key — never mutates, and keyset pages tile exactly only under that
  /// invariant. If this method ever starts updating existing rows, it must not
  /// touch `publishedAt` or `feedbinEntryID`.
  func persistEntries(_ entries: [FeedbinEntry], unreadIDs: Set<Int>) throws -> Int {
    dispatchPrecondition(condition: .notOnQueue(.main))
    guard !entries.isEmpty else { return 0 }

    let entryIDs = entries.map(\.id)
    let existingDescriptor = FetchDescriptor<Entry>(
      predicate: #Predicate<Entry> { entry in entryIDs.contains(entry.feedbinEntryID) }
    )
    let existingIDs = Set(try modelContext.fetch(existingDescriptor).map(\.feedbinEntryID))

    let feedDescriptor = FetchDescriptor<Feed>()
    let feedsByFeedbinID = Dictionary(
      uniqueKeysWithValues: try modelContext.fetch(feedDescriptor).map { ($0.feedbinFeedID, $0) }
    )
    let storedAssignments =
      categoryAssignmentLink == nil ? [:] : try liveAssignmentRows(entryIDs: entryIDs.filter { !existingIDs.contains($0) })
    let folders = storedAssignments.isEmpty ? [:] : try categoryFolders()

    var newCount = 0
    for dto in entries {
      if existingIDs.contains(dto.id) { continue }

      let entry = Entry(
        feedbinEntryID: dto.id,
        title: dto.title,
        author: dto.author,
        url: dto.url,
        content: dto.content,
        summary: dto.summary,
        extractedContentURL: dto.extractedContentUrl,
        publishedAt: dto.published,
        createdAt: dto.createdAt
      )
      entry.feed = feedsByFeedbinID[dto.feedId]
      entry.isRead = !unreadIDs.contains(dto.id)
      let rawHTML = dto.content ?? dto.summary ?? ""
      let blocks = parseHTMLToBlocks(replaceVideoIframes(rawHTML))
      entry.articleBlocksData = blocks.toJSONData()
      entry.plainText = parseHTMLToBlocks(rawHTML).classificationText
      entry.summaryPlainText = stripHTMLToPlainText(dto.summary ?? "")
      entry.formattedPublishedTime = formatEntryTime(dto.published)

      entry.displayDomain = extractDomain(from: feedsByFeedbinID[dto.feedId]?.siteURL ?? dto.url)
      if let assignment = storedAssignments[dto.id] {
        assignment.labelPending = !Self.applyAssignment(assignment.label, to: entry, folders: folders)
      }
      modelContext.insert(entry)
      newCount += 1
    }

    try commit()
    return newCount
  }

  // MARK: - Read state

  /// Set `isRead` on every entry in the store: an ID in `queuedReadIDs` is
  /// read, an ID in `queuedUnreadIDs` is unread, and any other ID is read
  /// unless `unreadIDs` lists it. The two queues hold disjoint IDs, and an ID
  /// in `heldIDs` keeps its stored state. Returns the number of rows that
  /// actually flipped so callers can tell whether a sync changed anything
  /// (cross-device read-state propagation), not just whether new entries were
  /// inserted.
  func updateReadState(
    unreadIDs: Set<Int>, queuedReadIDs: Set<Int>, queuedUnreadIDs: Set<Int>, heldIDs: Set<Int>
  ) throws -> Int {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let descriptor = FetchDescriptor<Entry>()
    let allEntries = try modelContext.fetch(descriptor)

    var updatedCount = 0
    for entry in allEntries {
      let id = entry.feedbinEntryID
      // A window shows a held ID as read and writes it at its next flush. An
      // earlier write would remove its row from the list that the user reads.
      if heldIDs.contains(id) { continue }
      let shouldBeRead = queuedReadIDs.contains(id) || (!unreadIDs.contains(id) && !queuedUnreadIDs.contains(id))
      if entry.isRead != shouldBeRead {
        entry.isRead = shouldBeRead
        updatedCount += 1
      }
    }

    if updatedCount > 0 {
      try commit()
      Self.logger.info("Updated read state for \(updatedCount) entries")
    }
    return updatedCount
  }

  /// Batch mark multiple entries as read in a single save.
  func markEntriesRead(feedbinEntryIDs ids: Set<Int>) throws {
    dispatchPrecondition(condition: .notOnQueue(.main))
    guard !ids.isEmpty else { return }
    let idArray = Array(ids)
    let descriptor = FetchDescriptor<Entry>(
      predicate: #Predicate<Entry> { idArray.contains($0.feedbinEntryID) && !$0.isRead }
    )
    let entries = try modelContext.fetch(descriptor)
    guard !entries.isEmpty else { return }
    for entry in entries {
      entry.isRead = true
    }
    try commit()
  }

  /// Batch mark multiple entries as unread in a single save.
  func markEntriesUnread(feedbinEntryIDs ids: Set<Int>) throws {
    dispatchPrecondition(condition: .notOnQueue(.main))
    guard !ids.isEmpty else { return }
    let signpost = perfSignposter.beginInterval(PerformanceSignpostName.markUnread)
    defer { perfSignposter.endInterval(PerformanceSignpostName.markUnread, signpost) }
    let idArray = Array(ids)
    let descriptor = FetchDescriptor<Entry>(
      predicate: #Predicate<Entry> { idArray.contains($0.feedbinEntryID) && $0.isRead }
    )
    let entries = try modelContext.fetch(descriptor)
    guard !entries.isEmpty else { return }
    for entry in entries {
      entry.isRead = false
    }
    try commit()
  }

  /// The feedbin entry IDs of the unread entries in `scope` that match
  /// `search`. The read has no side effects;
  /// `SyncEngine.markAllAsRead(scope:search:)` queues these IDs before it marks
  /// them read.
  func fetchUnreadEntryIDs(
    in scope: EntryScope, cutoffDate: Date, search: ArticleSearchTerm? = nil
  ) throws -> Set<Int> {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let scopePredicate: Predicate<Entry>
    switch scope {
    case .all:
      scopePredicate = #Predicate<Entry> { !$0.isRead && $0.publishedAt >= cutoffDate }
    case .folder(let label):
      scopePredicate = #Predicate<Entry> {
        $0.primaryFolder == label && !$0.isRead
          && $0.publishedAt >= cutoffDate
      }
    case .category(let label):
      scopePredicate = #Predicate<Entry> {
        $0.primaryCategory == label && !$0.isRead
          && $0.publishedAt >= cutoffDate
      }
    }
    let descriptor = FetchDescriptor<Entry>(
      predicate: ArticleSearchTerm.narrowing(scopePredicate, to: search))
    return Set(try modelContext.fetch(descriptor).map(\.feedbinEntryID))
  }

  // MARK: - Extracted content

  /// Entries inside the keep-days window that still need extracted content,
  /// newest first. Pass `articleCutoffDate()`, the window of the article list
  /// and the classification queue.
  func fetchExtractedContentRequests(cutoffDate: Date) throws -> [(entryID: Int, url: String)] {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let descriptor = FetchDescriptor<Entry>(
      predicate: #Predicate<Entry> {
        $0.extractedContentURL != nil && $0.extractedContent == nil && $0.publishedAt >= cutoffDate
      },
      sortBy: [
        SortDescriptor(\Entry.publishedAt, order: .reverse),
        SortDescriptor(\Entry.feedbinEntryID, order: .reverse),
      ]
    )
    return try modelContext.fetch(descriptor).compactMap { entry in
      guard let url = entry.extractedContentURL else { return nil }
      return (entryID: entry.feedbinEntryID, url: url)
    }
  }

  /// `unavailableEntryIDs` lose their `extractedContentURL`, so
  /// `fetchExtractedContentRequests` never returns them again. The one save
  /// covers both lists.
  func applyExtractedContent(results: [(entryID: Int, content: String)], unavailableEntryIDs: [Int] = []) throws {
    dispatchPrecondition(condition: .notOnQueue(.main))
    guard !results.isEmpty || !unavailableEntryIDs.isEmpty else { return }
    let resultsByID = Dictionary(uniqueKeysWithValues: results.map { ($0.entryID, $0.content) })
    let unavailableIDs = Set(unavailableEntryIDs)
    let ids = results.map(\.entryID) + unavailableEntryIDs

    let descriptor = FetchDescriptor<Entry>(
      predicate: #Predicate<Entry> { entry in ids.contains(entry.feedbinEntryID) }
    )
    let entries = try modelContext.fetch(descriptor)

    for entry in entries {
      if let content = resultsByID[entry.feedbinEntryID] {
        entry.extractedContent = content
        let blocks = parseHTMLToBlocks(replaceVideoIframes(content))
        entry.articleBlocksData = blocks.toJSONData()
        entry.plainText = parseHTMLToBlocks(content).classificationText
        // `EntryDetailView` decodes via `.task(id: entry.articleBlocksData)`,
        // so this write needs no view-level cache invalidation.
      } else if unavailableIDs.contains(entry.feedbinEntryID) {
        entry.extractedContentURL = nil
      }
    }
    try commit()
  }

  // `DataWriter` keeps only writes and the intra-write reads that must see
  // pending changes. The article-list and unread-aggregation reads live on
  // `DataReader`, so they never queue behind a long write here.

  // MARK: - Classification

  /// Shared predicate for "not yet classified, inside the retention window".
  /// `countUnclassifiedEntries` and `fetchUnclassifiedInputs` compose it
  /// verbatim, so the progress denominator and the work the runner drains can
  /// never disagree about which rows are pending.
  static func unclassifiedPredicate(cutoffDate: Date) -> Predicate<Entry> {
    #Predicate<Entry> { !$0.isClassified && $0.publishedAt >= cutoffDate }
  }

  /// SQLite-level count of pending-classification rows, behind the live
  /// "Categorizing Y/X" denominator. `fetchCount` runs the aggregate in
  /// SQLite, so no `Entry` is materialised and the call stays cheap enough for
  /// chunk-boundary cadence (`STACK.md § 4`).
  func countUnclassifiedEntries(cutoffDate: Date) throws -> Int {
    dispatchPrecondition(condition: .notOnQueue(.main))
    return try modelContext.fetchCount(
      FetchDescriptor<Entry>(predicate: Self.unclassifiedPredicate(cutoffDate: cutoffDate))
    )
  }

  /// Fetch up to `limit` pending-classification inputs, newest first. `limit`
  /// is required: materialising the whole backlog hydrates every pending row's
  /// `plainText` at once, which risks the memory ceiling on a large first sync
  /// (`STACK.md § 4`). The `createdAt`-descending sort classifies the most
  /// recently ingested entries first.
  func fetchUnclassifiedInputs(cutoffDate: Date, limit: Int) throws -> [ClassificationInput] {
    dispatchPrecondition(condition: .notOnQueue(.main))
    var descriptor = FetchDescriptor<Entry>(
      predicate: Self.unclassifiedPredicate(cutoffDate: cutoffDate),
      sortBy: [SortDescriptor(\Entry.createdAt, order: .reverse)]
    )
    descriptor.fetchLimit = limit
    return try modelContext.fetch(descriptor).map { entry in
      ClassificationInput(
        entryID: entry.feedbinEntryID,
        title: entry.title ?? "Untitled",
        body: entry.plainText,
        url: entry.url
      )
    }
  }

  func fetchCategoryDefinitions() throws -> [CategoryDefinition] {
    dispatchPrecondition(condition: .notOnQueue(.main))
    var descriptor = FetchDescriptor<Category>()
    descriptor.sortBy = [SortDescriptor(\Category.sortOrder)]
    return try modelContext.fetch(descriptor).map { cat in
      CategoryDefinition(
        label: cat.label,
        description: cat.categoryDescription,
        folderLabel: cat.folderLabel
      )
    }
  }

  /// Applies `result` only to an entry that is still pending, and returns
  /// whether it applied. While the link records results, a shareable result
  /// of an entry with no copy row becomes a row that waits for its upload, in
  /// the same commit (`STACK.md § 5 → Category assignment sync`).
  @discardableResult
  func applyClassification(entryID: Int, result: ClassificationResult) async throws -> Bool {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let descriptor = FetchDescriptor<Entry>(
      predicate: #Predicate<Entry> { entry in entry.feedbinEntryID == entryID }
    )
    guard let entry = try modelContext.fetch(descriptor).first, !entry.isClassified else { return false }
    let folders = try categoryFolders()
    let link = categoryAssignmentLink
    let mayRecord = result.isShareable && link?.recordsResults == true
    let signpost = mayRecord ? perfSignposter.beginInterval(PerformanceSignpostName.categoryAssignmentWrite) : nil
    defer { if let signpost { perfSignposter.endInterval(PerformanceSignpostName.categoryAssignmentWrite, signpost) } }
    let records = try mayRecord && assignmentRowsByID([entryID]).isEmpty
    let label = folders[result.categoryLabel] == nil ? uncategorizedLabel : result.categoryLabel

    try Task.checkCancellation()
    Self.applyAssignment(label, to: entry, folders: folders)
    if records {
      modelContext.insert(
        CategoryAssignmentRecord(entryID: entryID, publishedAt: entry.publishedAt, label: label, needsUpload: true))
    }
    try commit()
    if records, let link { await link.queueChanged(.recorded(entryID)) }
    return true
  }

  /// True while the entry waits for a classification result.
  func isEntryPending(_ entryID: Int) throws -> Bool {
    dispatchPrecondition(condition: .notOnQueue(.main))
    return try modelContext.fetchCount(
      FetchDescriptor<Entry>(predicate: #Predicate<Entry> { $0.feedbinEntryID == entryID && !$0.isClassified })) > 0
  }

  /// Mark every entry as pending a new result. Must keep `primaryCategory`
  /// and `primaryFolder` until `applyClassification` replaces them
  /// (`STACK.md § 2 → Cloud classification`). The same commit clears the
  /// upload and label flags of each copy row (`STACK.md § 5 → Category
  /// assignment sync`).
  func resetClassification() throws {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let signpost = perfSignposter.beginInterval(PerformanceSignpostName.categoryAssignmentWrite)
    defer { perfSignposter.endInterval(PerformanceSignpostName.categoryAssignmentWrite, signpost) }
    let descriptor = FetchDescriptor<Entry>(predicate: #Predicate<Entry> { $0.isClassified })
    let entries = try modelContext.fetch(descriptor)
    let flaggedRows = try modelContext.fetch(
      FetchDescriptor<CategoryAssignmentRecord>(
        predicate: #Predicate<CategoryAssignmentRecord> { $0.needsUpload || $0.labelPending }))
    // The reset is atomic with respect to cancellation once mutations start.
    try Task.checkCancellation()
    for entry in entries {
      entry.isClassified = false
    }
    for row in flaggedRows {
      row.needsUpload = false
      row.labelPending = false
    }
    try commit()
  }

  // MARK: - Entry folder backfill

  /// Update primaryFolder on all entries assigned to a category when that category's folder changes.
  private func updatePrimaryFolderOnEntries(categoryLabel: String, newFolder: String) throws {
    let descriptor = FetchDescriptor<Entry>(
      predicate: #Predicate<Entry> { $0.primaryCategory == categoryLabel }
    )
    let entries = try modelContext.fetch(descriptor)
    for entry in entries {
      entry.primaryFolder = newFolder
    }
  }

  // MARK: - Folder management

  func addFolder(label: String, displayName: String, sortOrder: Int) async throws {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let before = try currentTaxonomyValue()
    let folder = Folder(label: label, displayName: displayName, sortOrder: sortOrder)
    modelContext.insert(folder)
    try await commitTaxonomyEdit(from: before)
  }

  func deleteFolder(label: String) async throws {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let before = try currentTaxonomyValue()
    let folderDescriptor = FetchDescriptor<Folder>(
      predicate: #Predicate<Folder> { $0.label == label }
    )
    guard let folder = try modelContext.fetch(folderDescriptor).first else { return }

    // Move categories in this folder to root level with fresh sort orders
    let catDescriptor = FetchDescriptor<Category>(
      predicate: #Predicate<Category> { $0.folderLabel == label }
    )
    let categories = try modelContext.fetch(catDescriptor)
    let existingRootCount = try modelContext.fetchCount(
      FetchDescriptor<Category>(predicate: #Predicate<Category> { $0.folderLabel == nil })
    )
    // Cover the folder's current categories and the orphaned entries left by
    // deleted ones.
    let entryDescriptor = FetchDescriptor<Entry>(
      predicate: #Predicate<Entry> { $0.primaryFolder == label }
    )
    let entries = try modelContext.fetch(entryDescriptor)

    for (index, category) in categories.enumerated() {
      category.folderLabel = nil
      category.sortOrder = existingRootCount + index
    }
    for entry in entries {
      entry.primaryFolder = ""
    }

    modelContext.delete(folder)
    try await commitTaxonomyEdit(from: before)
  }

  func updateFolderFields(label: String, displayName: String) async throws {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let before = try currentTaxonomyValue()
    let descriptor = FetchDescriptor<Folder>(
      predicate: #Predicate<Folder> { $0.label == label }
    )
    guard let folder = try modelContext.fetch(descriptor).first else { return }
    folder.displayName = displayName
    try await commitTaxonomyEdit(from: before)
  }

  func fetchFolderSortOrder(label: String) throws -> Int? {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let descriptor = FetchDescriptor<Folder>(
      predicate: #Predicate<Folder> { $0.label == label }
    )
    return try modelContext.fetch(descriptor).first?.sortOrder
  }

  /// Re-assign `sortOrder` for top-level folders to match each label's
  /// position in `orderedLabels`. A label missing from the store is skipped, so
  /// the writer tolerates a stale UI snapshot. `[String]` is `Sendable`; no
  /// `Folder` crosses the actor boundary.
  func reorderFolders(orderedLabels: [String]) async throws {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let before = try currentTaxonomyValue()
    let descriptor = FetchDescriptor<Folder>(
      predicate: #Predicate<Folder> { orderedLabels.contains($0.label) }
    )
    let foldersByLabel = Dictionary(
      uniqueKeysWithValues: try modelContext.fetch(descriptor).map { ($0.label, $0) })
    for (index, label) in orderedLabels.enumerated() {
      guard let folder = foldersByLabel[label] else { continue }
      folder.sortOrder = index
    }
    try await commitTaxonomyEdit(from: before)
  }

  // MARK: - Category management

  func addCategory(label: String, displayName: String, description: String, sortOrder: Int, folderLabel: String? = nil) async throws {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let before = try currentTaxonomyValue()
    try Self.requireFolder(folderLabel, in: before)
    let category = Category(
      label: label,
      displayName: displayName,
      categoryDescription: description,
      sortOrder: sortOrder,
      folderLabel: folderLabel
    )
    modelContext.insert(category)
    try await commitTaxonomyEdit(from: before)
  }

  func deleteCategory(label: String) async throws {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let before = try currentTaxonomyValue()
    let descriptor = FetchDescriptor<Category>(
      predicate: #Predicate<Category> { $0.label == label }
    )
    guard let category = try modelContext.fetch(descriptor).first else { return }
    guard !category.isSystem else { return }
    modelContext.delete(category)
    try await commitTaxonomyEdit(from: before)
  }

  /// Count entries assigned to a category. The management UI shows the
  /// recategorize confirmation only when the count is non-zero. The predicate
  /// runs at SQLite level, so no row is materialised here.
  func countEntries(primaryCategoryLabel label: String) throws -> Int {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let descriptor = FetchDescriptor<Entry>(
      predicate: #Predicate<Entry> { $0.primaryCategory == label }
    )
    return try modelContext.fetchCount(descriptor)
  }

  /// Reassign every entry whose `primaryCategory == sourceLabel` to
  /// `targetLabel` and the target's folder, then delete the source category.
  /// The reassignment and the delete commit in one save, so a save-time
  /// failure leaves the store in its pre-call state. The pre-flight guards run
  /// before the first mutation, so they short-circuit with no pending change.
  ///
  /// Errors:
  /// - `.sourceMissing` — no category with `sourceLabel` exists.
  /// - `.targetMissing` — no category with `targetLabel` exists.
  /// - `.sourceEqualsTarget` — refuses to delete the category the caller asked
  ///   to keep its articles in.
  /// - `.sourceIsSystem` — the built-in `uncategorized` cannot be removed.
  func removeCategoryAndReassignArticles(
    _ sourceLabel: String, to targetLabel: String
  ) async throws -> RecategorizeOutcome {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let before = try currentTaxonomyValue()
    guard sourceLabel != targetLabel else {
      throw CategoryReassignError.sourceEqualsTarget
    }
    let sourceDescriptor = FetchDescriptor<Category>(
      predicate: #Predicate<Category> { $0.label == sourceLabel }
    )
    guard let source = try modelContext.fetch(sourceDescriptor).first else {
      throw CategoryReassignError.sourceMissing
    }
    guard !source.isSystem else {
      throw CategoryReassignError.sourceIsSystem
    }
    let targetDescriptor = FetchDescriptor<Category>(
      predicate: #Predicate<Category> { $0.label == targetLabel }
    )
    guard let target = try modelContext.fetch(targetDescriptor).first else {
      throw CategoryReassignError.targetMissing
    }
    let targetFolderLabel = target.folderLabel ?? ""

    let entryDescriptor = FetchDescriptor<Entry>(
      predicate: #Predicate<Entry> { $0.primaryCategory == sourceLabel }
    )
    let affected = try modelContext.fetch(entryDescriptor)
    Self.reassign(affected, toCategory: targetLabel, folder: targetFolderLabel)
    modelContext.delete(source)
    try await commitTaxonomyEdit(from: before)
    Self.logger.info(
      "Reassigned \(affected.count) entries from category \(sourceLabel, privacy: .public) to \(targetLabel, privacy: .public), then removed the source category."
    )
    return RecategorizeOutcome(
      reassignedCount: affected.count,
      targetFolderLabel: targetFolderLabel
    )
  }

  func fetchCategorySortOrder(label: String) throws -> Int? {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let descriptor = FetchDescriptor<Category>(
      predicate: #Predicate<Category> { $0.label == label }
    )
    return try modelContext.fetch(descriptor).first?.sortOrder
  }

  func moveCategoryToFolder(label: String, folderLabel: String?, sortOrder: Int) async throws {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let before = try currentTaxonomyValue()
    let descriptor = FetchDescriptor<Category>(
      predicate: #Predicate<Category> { $0.label == label }
    )
    guard let category = try modelContext.fetch(descriptor).first, !category.isSystem else { return }
    try Self.requireFolder(folderLabel, in: before)
    try updatePrimaryFolderOnEntries(categoryLabel: label, newFolder: folderLabel ?? "")
    category.folderLabel = folderLabel
    category.sortOrder = sortOrder
    try await commitTaxonomyEdit(from: before)
  }

  /// Re-assign `sortOrder` for the categories in one folder, or at root when
  /// `folderLabel` is `nil`, to match each label's position in
  /// `orderedLabels`. A label missing from `orderedLabels` is left untouched,
  /// and system categories are skipped so `uncategorized` cannot be reordered
  /// into another slot. `[String]` is `Sendable`; no `Category` crosses the
  /// actor boundary.
  func reorderCategories(inFolder folderLabel: String?, orderedLabels: [String]) async throws {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let before = try currentTaxonomyValue()
    let descriptor = FetchDescriptor<Category>(
      predicate: #Predicate<Category> { orderedLabels.contains($0.label) }
    )
    let categoriesByLabel = Dictionary(
      uniqueKeysWithValues: try modelContext.fetch(descriptor).map { ($0.label, $0) })
    for (index, label) in orderedLabels.enumerated() {
      guard let category = categoriesByLabel[label],
        !category.isSystem,
        category.folderLabel == folderLabel
      else { continue }
      category.sortOrder = index
    }
    try await commitTaxonomyEdit(from: before)
  }

  func updateSystemFlag(label: String, isSystem: Bool) throws {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let descriptor = FetchDescriptor<Category>(
      predicate: #Predicate<Category> { $0.label == label }
    )
    guard let category = try modelContext.fetch(descriptor).first else { return }
    category.isSystem = isSystem
    try commit()
  }

  func updateCategoryFields(label: String, displayName: String, description: String) async throws {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let before = try currentTaxonomyValue()
    let descriptor = FetchDescriptor<Category>(
      predicate: #Predicate<Category> { $0.label == label }
    )
    guard let category = try modelContext.fetch(descriptor).first else { return }
    if !category.isSystem { category.displayName = displayName }
    category.categoryDescription = description
    try await commitTaxonomyEdit(from: before)
  }

  func seedDefaultCategories(
    _ definitions: [(label: String, displayName: String, description: String, sortOrder: Int, folderLabel: String?)]
  ) throws {
    dispatchPrecondition(condition: .notOnQueue(.main))
    for (label, displayName, description, sortOrder, folderLabel) in definitions {
      let category = Category(
        label: label,
        displayName: displayName,
        categoryDescription: description,
        sortOrder: sortOrder,
        folderLabel: folderLabel
      )
      modelContext.insert(category)
    }
    try commit()
  }

  // MARK: - Account switch

  /// Delete every feed and every entry of the signed-in Feedbin account. Folders,
  /// categories, and the seeded flag stay: they are user data. One commit, so
  /// a failure keeps the old account's rows.
  func deleteAccountData() throws -> AccountDataDeletion {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let signpost = perfSignposter.beginInterval(PerformanceSignpostName.accountReset)
    defer { perfSignposter.endInterval(PerformanceSignpostName.accountReset, signpost) }
    let entries = try modelContext.fetch(FetchDescriptor<Entry>())
    let feeds = try modelContext.fetch(FetchDescriptor<Feed>())
    let entryModelIDs = Set(entries.map(\.persistentModelID))
    for entry in entries { modelContext.delete(entry) }
    for feed in feeds { modelContext.delete(feed) }
    try commit()
    Self.logger.info("Deleted \(feeds.count) feeds and \(entries.count) entries of the previous account")
    return AccountDataDeletion(feedCount: feeds.count, entryModelIDs: entryModelIDs)
  }

  // MARK: - Purge

  /// Delete entries whose `publishedAt` is older than `days` ago, so the store
  /// does not grow without bound. The cutoff is raw seconds, with no calendar
  /// boundary, exactly as `articleCutoffDate()` and `maxRetentionAge` compute
  /// theirs, so the purge window stays consistent with the read-side
  /// predicates.
  ///
  /// The day count is the parameter, not a `Date`, so no call site recomputes
  /// retention math. Production callers pass the fixed 30-day ceiling, the
  /// largest value the keep-days picker offers, so changing that setting never
  /// needs a refetch and recategorise round-trip. The cutoff counts back from
  /// `now`; production callers keep the default, and tests pass a fixed instant.
  /// The purge never deletes an entry in `kept`. While a category assignment
  /// link is attached, the same commit marks each copy row older than the
  /// cutoff for its delete in iCloud, also one of a kept entry.
  func purgeEntriesOlderThan(_ days: Int, now: Date = .now, keeping kept: Set<Int> = []) async throws -> PurgeOutcome {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
    let keptIDs = Array(kept)
    let descriptor = FetchDescriptor<Entry>(
      predicate: #Predicate<Entry> { $0.publishedAt < cutoff && !keptIDs.contains($0.feedbinEntryID) }
    )
    let old = try modelContext.fetch(descriptor)
    let link = categoryAssignmentLink
    let signpost = link == nil ? nil : perfSignposter.beginInterval(PerformanceSignpostName.categoryAssignmentWrite)
    defer { if let signpost { perfSignposter.endInterval(PerformanceSignpostName.categoryAssignmentWrite, signpost) } }
    let expiredAssignments =
      link == nil
      ? []
      : try modelContext.fetch(
        FetchDescriptor<CategoryAssignmentRecord>(
          predicate: #Predicate<CategoryAssignmentRecord> { $0.publishedAt < cutoff && !$0.needsDelete }))
    guard !old.isEmpty || !expiredAssignments.isEmpty else { return PurgeOutcome(purgedCount: 0, entryModelIDs: []) }
    let entryModelIDs = Set(old.map(\.persistentModelID))
    for entry in old {
      modelContext.delete(entry)
    }
    for assignment in expiredAssignments { assignment.needsDelete = true }
    try commit()
    Self.logger.info(
      "Purged \(old.count) entries and marked \(expiredAssignments.count) category assignments older than \(days) days")
    if !expiredAssignments.isEmpty, let link { await link.queueChanged(.expired(expiredAssignments.map(\.entryID))) }
    return PurgeOutcome(purgedCount: old.count, entryModelIDs: entryModelIDs)
  }
}
