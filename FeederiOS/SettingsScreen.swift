import SwiftData
import SwiftUI

/// One pane of the iPhone Settings.
enum SettingsRoute: Hashable {
  case account
  case classification
  case categories
  case sync
}

/// One presentation of the Settings sheet. A `route` opens that pane at once.
struct SettingsSheet: Identifiable {
  let id = UUID()
  let route: SettingsRoute?
}

/// The Settings of the iPhone in a sheet. Each row opens one pane of the Mac
/// Settings window. The iPhone has no text-size setting: it follows Dynamic
/// Type.
struct SettingsScreen: View {
  @Environment(\.dismiss)
  private var dismiss
  @State
  private var path: [SettingsRoute]

  init(initialRoute: SettingsRoute? = nil) {
    _path = State(initialValue: initialRoute.map { [$0] } ?? [])
  }

  var body: some View {
    NavigationStack(path: $path) {
      List {
        NavigationLink(value: SettingsRoute.account) {
          Label("Account", systemImage: "person.crop.circle")
        }
        NavigationLink(value: SettingsRoute.classification) {
          Label("Classification", systemImage: "brain")
        }
        NavigationLink(value: SettingsRoute.categories) {
          Label("Categories", systemImage: "tag")
        }
        NavigationLink(value: SettingsRoute.sync) {
          Label("Sync", systemImage: "arrow.triangle.2.circlepath")
        }
      }
      .navigationTitle("Settings")
      .navigationDestination(for: SettingsRoute.self) { route in
        switch route {
        case .account: AccountSettingsPane()
        case .classification: ClassificationSettingsPane()
        case .categories: TaxonomyScreen()
        case .sync: SyncSettingsPane()
        }
      }
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
        }
      }
    }
  }
}

// MARK: - Account

/// The Feedbin account of this iPhone and the size of the store. Edit opens
/// the sign-in form; Settings never reads the stored password. The setup
/// variant hides the Data section.
struct AccountSettingsPane: View {
  var variant: SettingsPaneVariant = .settings
  @Environment(SyncEngine.self)
  private var syncEngine
  @Environment(\.modelContext)
  private var modelContext
  /// Used only for its count. The taxonomy holds at most 255 categories.
  @Query
  private var categories: [Category]
  /// A sync is the only change of the count while the pane shows, so the
  /// count refreshes when a sync ends.
  @State
  private var entryCount = 0
  @State
  private var isEditingAccount = false

  var body: some View {
    let rows = FeedbinAccountRows(phase: syncEngine.account)
    Form {
      Section("Feedbin Account") {
        LabeledContent("Email") {
          Text(rows.email)
            .foregroundStyle(rows.isPlaceholder ? .tertiary : .secondary)
        }
        LabeledContent("Password") {
          Text(rows.password)
            .foregroundStyle(rows.isPlaceholder ? .tertiary : .secondary)
        }
        Button("Edit") { isEditingAccount = true }
          .disabled(!rows.isEditEnabled)
      }
      if variant == .settings {
        Section("Data") {
          LabeledContent("Articles") {
            Text("\(entryCount)").monospacedDigit()
          }
          LabeledContent("Categories") {
            Text("\(categories.count)").monospacedDigit()
          }
        }
      }
    }
    .navigationTitle("Account")
    .task(id: syncEngine.isSyncing) {
      guard variant == .settings else { return }
      entryCount = (try? modelContext.fetchCount(FetchDescriptor<Entry>())) ?? 0
    }
    .sheet(isPresented: $isEditingAccount) {
      SignInSheet(isPresented: $isEditingAccount)
    }
  }
}

// MARK: - Sync

/// The sync schedule and the sync state of this iPhone. A new interval applies
/// from the next start of the periodic sync. The setup variant hides the
/// status.
struct SyncSettingsPane: View {
  var variant: SettingsPaneVariant = .settings
  @Environment(SyncEngine.self)
  private var syncEngine
  @Environment(ClassificationEngine.self)
  private var classificationEngine
  @State
  private var interval = SyncSchedule.interval()
  @State
  private var keepDays = articleKeepDays

  var body: some View {
    Form {
      Section("Sync Schedule") {
        Picker("Interval", selection: $interval) {
          ForEach(SyncSchedule.intervalChoices, id: \.self) { seconds in
            Text(SyncSchedule.intervalName(seconds)).tag(seconds)
          }
        }
        Picker("Keep articles", selection: $keepDays) {
          ForEach(SyncSchedule.keepDaysChoices, id: \.self) { days in
            Text(SyncSchedule.keepDaysName(days)).tag(days)
          }
        }
      }
      if variant == .settings {
        Section("Status") {
          LabeledContent("Last sync") {
            if let date = syncEngine.lastSyncDate {
              Text(formatEntryDate(date))
                .foregroundStyle(.secondary)
            } else {
              Text("Never")
                .foregroundStyle(.tertiary)
            }
          }
          if let error = syncEngine.lastError {
            LabeledContent("Error") {
              Text(error.message)
                .foregroundStyle(.red)
            }
          }
        }
      }
    }
    .navigationTitle("Sync")
    .onChange(of: interval) { _, newValue in
      SyncSchedule.storeInterval(newValue)
    }
    .onChange(of: keepDays) { _, newValue in
      syncEngine.changeArticleKeepDays(to: newValue)
      // The drain classifies only the articles inside the keep period.
      if syncEngine.account.isSignedIn, let writer = syncEngine.writer {
        classificationEngine.stopContinuousClassification()
        classificationEngine.startContinuousClassification(writer: writer)
      }
    }
  }
}

// MARK: - Previews

@MainActor
private func settingsPreview<Content: View>(
  account: FeedbinAccountPhase = .signedIn(username: "reader@example.com"), syncEngine: SyncEngine? = nil,
  @ViewBuilder content: () -> Content
) -> some View {
  let engine = syncEngine ?? SyncEngine.preview(account: account)
  let container = PreviewSupport.makeContainer()
  container.mainContext.insert(
    Category(label: "apple", displayName: "Apple", categoryDescription: "Apple news", sortOrder: 0))
  try? container.mainContext.save()
  let classification = ClassificationEngine()
  return NavigationStack { content() }
    .environment(engine)
    .environment(classification)
    .environment(ForegroundSession(syncEngine: engine, classificationEngine: classification))
    .modelContainer(container)
}

@MainActor
private func syncPreviewEngine(lastSyncDate: Date? = nil, lastError: SyncError? = nil) -> SyncEngine {
  let engine = SyncEngine.preview(account: .signedIn(username: "reader@example.com"))
  engine.applyPreviewState(lastSyncDate: lastSyncDate, lastError: lastError)
  return engine
}

@MainActor
private func settingsScreenPreview() -> some View {
  let engine = SyncEngine.preview(account: .signedIn(username: "reader@example.com"))
  let classification = ClassificationEngine()
  return SettingsScreen()
    .environment(engine)
    .environment(classification)
    .environment(ForegroundSession(syncEngine: engine, classificationEngine: classification))
    .modelContainer(PreviewSupport.makeContainer())
}

#Preview("Settings") {
  settingsScreenPreview()
}

#Preview("Settings - Largest Text") {
  settingsScreenPreview()
    .dynamicTypeSize(.accessibility5)
}

#Preview("Account - Signed In") {
  settingsPreview { AccountSettingsPane() }
}

#Preview("Account - Checking") {
  settingsPreview(account: .checking) { AccountSettingsPane() }
}

#Preview("Account - Unreadable, Largest Text") {
  settingsPreview(account: .unreadable) { AccountSettingsPane() }
    .dynamicTypeSize(.accessibility5)
}

#Preview("Account - Unused") {
  settingsPreview(account: .unused) { AccountSettingsPane() }
}

#Preview("Sync - Never Synced") {
  settingsPreview { SyncSettingsPane() }
}

#Preview("Sync - Synced") {
  settingsPreview(syncEngine: syncPreviewEngine(lastSyncDate: .now)) { SyncSettingsPane() }
}

#Preview("Sync - Offline, Largest Text") {
  settingsPreview(
    syncEngine: syncPreviewEngine(
      lastSyncDate: .now.addingTimeInterval(-3600),
      lastError: .network("The Internet connection appears to be offline."))
  ) { SyncSettingsPane() }
  .dynamicTypeSize(.accessibility5)
}
