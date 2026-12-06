import SwiftData
import SwiftUI

struct SettingsView: View {
  @Environment(SyncEngine.self)
  private var syncEngine
  @Environment(ClassificationEngine.self)
  private var classificationEngine
  @Environment(AppFontSettings.self)
  private var fontSettings
  @AppStorage(SettingsPane.userDefaultsKey)
  private var selectedPane: SettingsPane = .default

  var body: some View {
    // The setup marker is not observed. It becomes `complete` only together
    // with a change of the account phase, and the read of `account` renders
    // the panes again.
    let variant = SettingsPaneVariant(phase: syncEngine.account, isSetupComplete: syncEngine.isSetupComplete)
    TabView(selection: $selectedPane) {
      Tab("Account", systemImage: "person.crop.circle", value: .account) {
        FeedbinAccountPane(variant: variant)
      }

      Tab("Appearance", systemImage: "textformat.size", value: .appearance) {
        appearanceTab
      }

      Tab("Classification", systemImage: "brain", value: .classification) {
        ClassificationSettingsView(variant: variant)
          .environment(classificationEngine)
          .environment(syncEngine)
      }

      Tab("Categories", systemImage: "tag", value: .categories) {
        CategoryManagementView(variant: variant)
          .environment(classificationEngine)
          .environment(syncEngine)
      }

      Tab("Sync", systemImage: "arrow.triangle.2.circlepath", value: .sync) {
        SyncSettingsPane(variant: variant)
      }
    }
    .frame(
      minWidth: 420, idealWidth: 480, maxWidth: 550,
      minHeight: 450, idealHeight: 550, maxHeight: 700
    )
  }

  // MARK: - Appearance Tab

  /// Picker bound to the live text size. The write goes through the observed
  /// object, which persists it and notifies every consumer, so no
  /// `@AppStorage` duplicates the value and the app's own state survives.
  private var appearanceTab: some View {
    @Bindable
    var bindableFontSettings = fontSettings
    return Form {
      Section("Text size") {
        Picker("Text size", selection: $bindableFontSettings.textSize) {
          ForEach(AppTextSize.allCases) { size in
            Text(size.displayName).tag(size)
          }
        }
        .accessibilityIdentifier("settings.appearance.textSize")
      }
    }
    .formStyle(.grouped)
  }
}

// MARK: - Account Pane

/// The Feedbin account rows and the account editor. The setup variant hides
/// the Data section.
struct FeedbinAccountPane: View {
  let variant: SettingsPaneVariant
  @Environment(SyncEngine.self)
  private var syncEngine
  @Environment(\.modelContext)
  private var modelContext
  /// Category list, used only for its count. The set is small enough that the
  /// full query is cheap, and staying reactive keeps the Data section in step
  /// when the user edits categories in another tab.
  @Query
  private var categories: [Category]
  /// Entry count, fetched as an aggregate rather than materialised: entries run
  /// into the thousands. Sync is the only path that changes it while Settings is
  /// open, so it refreshes on sync completion.
  @State
  private var entryCount: Int = 0
  @State
  private var showAccountEditor = false

  var body: some View {
    Form {
      Section("Feedbin Account") {
        let rows = FeedbinAccountRows(phase: syncEngine.account)
        LabeledContent("Email") {
          Text(rows.email)
            .foregroundStyle(rows.isPlaceholder ? .tertiary : .secondary)
        }
        LabeledContent("Password") {
          Text(rows.password)
            .foregroundStyle(rows.isPlaceholder ? .tertiary : .secondary)
        }
        Button("Edit") {
          showAccountEditor = true
        }
        .disabled(!rows.isEditEnabled)
        .accessibilityIdentifier("settings.account.edit")
      }

      if variant == .settings {
        Section("Data") {
          LabeledContent("Articles") {
            Text("\(entryCount)")
              .monospacedDigit()
          }
          LabeledContent("Categories") {
            Text("\(categories.count)")
              .monospacedDigit()
          }
        }
      }
    }
    .formStyle(.grouped)
    .sheet(isPresented: $showAccountEditor) {
      AccountEditSheet(initialEmail: syncEngine.account.storedUsername ?? "")
    }
    .task(id: syncEngine.isSyncing) {
      guard variant == .settings else { return }
      entryCount = (try? modelContext.fetchCount(FetchDescriptor<Entry>())) ?? 0
    }
  }
}

// MARK: - Sync Pane

/// The sync schedule. The setup variant hides the status and Sync Now.
struct SyncSettingsPane: View {
  let variant: SettingsPaneVariant
  @Environment(SyncEngine.self)
  private var syncEngine
  @Environment(ClassificationEngine.self)
  private var classificationEngine
  @Environment(AppFontSettings.self)
  private var fontSettings
  @State
  private var syncInterval: Double = SyncSchedule.interval()
  @State
  private var keepDays: Int = articleKeepDays

  var body: some View {
    Form {
      Section("Sync Schedule") {
        Picker("Interval", selection: $syncInterval) {
          ForEach(SyncSchedule.intervalChoices, id: \.self) { seconds in
            Text(SyncSchedule.intervalName(seconds)).tag(seconds)
          }
        }
        .onChange(of: syncInterval) { _, newValue in
          SyncSchedule.storeInterval(newValue)
        }

        Picker("Keep articles", selection: $keepDays) {
          ForEach(SyncSchedule.keepDaysChoices, id: \.self) { days in
            Text(SyncSchedule.keepDaysName(days)).tag(days)
          }
        }
        .onChange(of: keepDays) { _, newValue in
          syncEngine.changeArticleKeepDays(to: newValue)
          if let writer = syncEngine.writer {
            classificationEngine.stopContinuousClassification()
            classificationEngine.startContinuousClassification(writer: writer)
          }
        }
      }

      if variant == .settings {
        statusSection
        Section {
          Button("Sync Now") {
            Task {
              await syncEngine.sync()
              if let writer = syncEngine.writer {
                await classificationEngine.classifyUnclassified(writer: writer)
              }
            }
          }
          .disabled(syncEngine.isSyncing || classificationEngine.isClassifying)
          .accessibilityIdentifier("settings.sync.now")
        }
      }
    }
    .formStyle(.grouped)
  }

  private var statusSection: some View {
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
            .foregroundStyle(Color(nsColor: .systemRed))
            .font(fontSettings.caption)
        }
      }
    }
  }
}

// MARK: - Account Edit Sheet

private enum AccountSaveStatus: Equatable {
  case saving
  case saved
  case failed(String)
}

private struct AccountEditSheet: View {
  @Environment(SyncEngine.self)
  private var syncEngine
  @Environment(\.dismiss)
  private var dismiss
  @Environment(AppFontSettings.self)
  private var fontSettings
  @State
  private var editUsername: String
  /// Starts empty on purpose: Settings never reads the stored password.
  @State
  private var editPassword = ""
  @State
  private var status: AccountSaveStatus?

  init(initialEmail: String, status: AccountSaveStatus? = nil) {
    _editUsername = State(initialValue: initialEmail)
    _status = State(initialValue: status)
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Text("Edit Account")
          .font(fontSettings.headline)
        Spacer()
      }
      .padding()
      Divider()

      VStack(alignment: .leading, spacing: 12) {
        VStack(alignment: .leading, spacing: 4) {
          Text("Email")
            .font(fontSettings.caption)
            .foregroundStyle(.secondary)
          TextField("Email", text: $editUsername)
            .textFieldStyle(.roundedBorder)
            .textContentType(.emailAddress)
        }
        VStack(alignment: .leading, spacing: 4) {
          Text("Password")
            .font(fontSettings.caption)
            .foregroundStyle(.secondary)
          SecureField("Password", text: $editPassword)
            .textFieldStyle(.roundedBorder)
            .textContentType(.password)
        }

        switch status {
        case .saved:
          Text("Saved")
            .foregroundStyle(Color(nsColor: .systemGreen))
            .font(fontSettings.caption)
        case .failed(let message):
          Text(message)
            .foregroundStyle(Color(nsColor: .systemRed))
            .font(fontSettings.caption)
        case .saving, nil:
          EmptyView()
        }
      }
      .padding()

      Divider()
      HStack {
        Spacer()
        Button("Cancel") {
          dismiss()
        }
        .keyboardShortcut(.cancelAction)
        Button("Save") {
          // Not a view task: the save and the sync after it must outlive the
          // sheet, which closes as soon as the save succeeds.
          Task { await save() }
        }
        .keyboardShortcut(.defaultAction)
        .disabled(editUsername.isEmpty || editPassword.isEmpty || status == .saving)

        if status == .saving {
          ProgressView()
            .scaleEffect(0.7)
        }
      }
      .padding()
    }
    .frame(width: 400)
    .onChange(of: status) { _, newValue in
      if newValue == .saved {
        dismiss()
      }
    }
  }

  private func save() async {
    status = .saving
    do {
      guard try await syncEngine.saveAccount(username: editUsername, password: editPassword) else {
        status = .failed("Error: Invalid credentials")
        return
      }
      status = .saved
      await syncEngine.sync()
    } catch is KeychainError {
      status = .failed(feedbinKeychainSaveFailureMessage)
    } catch {
      status = .failed("Error: \(error.localizedDescription)")
    }
  }
}

// MARK: - Preview

#Preview("Settings - Seeded Data") {
  settingsSeededPreview()
}

#Preview("Settings - Appearance Tab") {
  settingsSeededPreview(pane: .appearance)
}

#Preview("Account - Checking") {
  settingsSeededPreview(account: .checking)
}

#Preview("Account - No Account") {
  settingsSeededPreview(account: .noAccount)
}

#Preview("Account - Awaiting Start") {
  settingsSeededPreview(account: .awaitingStart(username: "user@example.com"))
}

#Preview("Sync - Awaiting Start") {
  settingsSeededPreview(account: .awaitingStart(username: "user@example.com"), pane: .sync)
}

#Preview("Account - Unreadable") {
  settingsSeededPreview(account: .unreadable)
}

#Preview("Account - Unused") {
  settingsSeededPreview(account: .unused)
}

#Preview("Account Edit Sheet") {
  AccountEditSheet(initialEmail: "user@example.com")
    .environment(SyncEngine.preview(account: .signedIn(username: "user@example.com")))
    .environment(AppFontSettings())
}

#Preview("Account Edit Sheet - No Email") {
  AccountEditSheet(initialEmail: "")
    .environment(SyncEngine.preview(account: .unreadable))
    .environment(AppFontSettings())
}

#Preview("Account Edit Sheet - Keychain Error") {
  AccountEditSheet(initialEmail: "user@example.com", status: .failed(feedbinKeychainSaveFailureMessage))
    .environment(SyncEngine.preview(account: .signedIn(username: "user@example.com")))
    .environment(AppFontSettings(textSize: .xxLarge))
}

@MainActor
private func settingsSeededPreview(
  account: FeedbinAccountPhase = .signedIn(username: "user@example.com"),
  pane: SettingsPane = .account
) -> some View {
  let previewDefaults = UserDefaults(suiteName: "SettingsViewPreviews") ?? .standard
  SettingsPane.persist(pane, in: previewDefaults)

  let container = PreviewSupport.makeContainer()
  let context = container.mainContext

  let feed = Feed(
    feedbinSubscriptionID: 1,
    feedbinFeedID: 1,
    title: "The Verge",
    feedURL: "https://theverge.com/rss",
    siteURL: "https://theverge.com",
    createdAt: .now
  )
  context.insert(feed)

  let techFolder = Folder(label: "technology", displayName: "Technology", sortOrder: 0)
  context.insert(techFolder)

  let apple = Category(label: "apple", displayName: "Apple", categoryDescription: "Apple news", sortOrder: 0, folderLabel: "technology")
  let world = Category(label: "world_news", displayName: "World News", categoryDescription: "World policy news", sortOrder: 0)
  context.insert(apple)
  context.insert(world)

  let entry = Entry(
    feedbinEntryID: 1,
    title: "Apple unveils M5 Ultra chip",
    author: "Tom Warren",
    url: "https://example.com/1",
    content: "<p>Apple announced a new chip architecture.</p>",
    summary: "Apple announced the M5 Ultra.",
    extractedContentURL: nil,
    publishedAt: .now.addingTimeInterval(-3600),
    createdAt: .now
  )
  entry.feed = feed
  entry.primaryCategory = "apple"
  entry.primaryFolder = "technology"
  context.insert(entry)
  try? context.save()

  return SettingsView()
    .environment(SyncEngine.preview(account: account))
    .environment(ClassificationEngine())
    .environment(AppFontSettings())
    .modelContainer(container)
    .defaultAppStorage(previewDefaults)
}
