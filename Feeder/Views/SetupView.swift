import SwiftData
import SwiftUI

/// The Set Up Feeder window.
nonisolated enum SetupWindow {
  static let sceneID = "setup"
  static let title = "Set Up Feeder"
}

// MARK: - Window content

/// Shows the steps while the account phase belongs to the setup. Any other
/// phase opens the main window and then closes this window.
struct SetupWindowContent: View {
  @Environment(SyncEngine.self)
  private var syncEngine
  @Environment(\.openWindow)
  private var openWindow
  @Environment(\.dismissWindow)
  private var dismissWindow

  var body: some View {
    if SetupWindowRoute(phase: syncEngine.account) == .setup {
      SetupView(flow: SetupFlow(syncEngine: syncEngine))
    } else {
      Color.clear
        .frame(width: SetupView.width, height: SetupView.height)
        .task {
          openWindow(id: MainWindow.sceneID, value: MainWindow.main)
          dismissWindow(id: SetupWindow.sceneID)
        }
    }
  }
}

// MARK: - Steps

struct SetupView: View {
  static let width: CGFloat = 560
  static let height: CGFloat = 620

  @Environment(SyncEngine.self)
  private var syncEngine
  @State
  private var flow: SetupFlow
  /// One model for every visit of the classification step.
  @State
  private var classification: SetupClassification
  @State
  private var username = ""
  @State
  private var password = ""

  init(
    flow: SetupFlow,
    classificationSettings: ClassificationSettingsModel = ClassificationSettingsModel(),
    readAppleIntelligenceAvailability: @escaping () -> Bool = ClassificationSettingsView
      .systemAppleIntelligenceAvailability
  ) {
    _flow = State(initialValue: flow)
    _classification = State(
      initialValue: SetupClassification(
        settings: classificationSettings, readAppleIntelligenceAvailability: readAppleIntelligenceAvailability))
  }

  var body: some View {
    VStack(spacing: 0) {
      NavigationStack(path: Binding(get: { flow.path }, set: { flow.showPath($0) })) {
        stepContent(.account)
          .navigationDestination(for: SetupStep.self) { step in
            stepContent(step)
          }
      }
      Divider()
      // One set of controls outside the stack, so a step that the stack keeps
      // below the top step owns no default button.
      SetupControls(flow: flow, username: username, password: password)
    }
    .frame(width: Self.width, height: Self.height)
    .onChange(of: syncEngine.account) {
      flow.accountChanged()
      // The Keychain holds a stored password; the view keeps no copy.
      if !flow.needsSignIn { password = "" }
    }
  }

  private func stepContent(_ step: SetupStep) -> some View {
    SetupStepContent(
      step: step, flow: flow, classification: classification, username: $username, password: $password)
  }
}

/// The inputs of the classification pane, injected so that a preview never
/// reads the Keychain or the system model.
private struct SetupClassification {
  let settings: ClassificationSettingsModel
  let readAppleIntelligenceAvailability: () -> Bool
}

/// The header and the pane of one step.
private struct SetupStepContent: View {
  let step: SetupStep
  let flow: SetupFlow
  let classification: SetupClassification
  @Binding
  var username: String
  @Binding
  var password: String
  @Environment(AppFontSettings.self)
  private var fontSettings

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 6) {
        Text(title)
          .font(fontSettings.sectionHeader)
        if let message {
          Text(message)
            .font(fontSettings.body)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .padding(.horizontal, 20)
      .padding(.top, 20)
      .padding(.bottom, 4)
      .accessibilityElement(children: .combine)
      .accessibilityAddTraits(.isHeader)
      pane
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .navigationTitle(SetupWindow.title)
    .navigationBarBackButtonHidden()
  }

  private var title: String {
    switch step {
    case .account: "Welcome to Feeder"
    case .classification: "Classification"
    case .categories: "Categories"
    case .sync: "Sync"
    case .ready: "Ready"
    }
  }

  private var message: String? {
    switch step {
    case .account: "Connect your Feedbin account."
    case .classification:
      "Feeder puts every article in exactly one of your categories. Choose what does the sorting."
    case .categories: "Each article gets one category. Articles that fit none go to Uncategorized."
    case .sync: nil
    case .ready: nil
    }
  }

  @ViewBuilder
  private var pane: some View {
    switch step {
    case .account:
      if flow.needsSignIn {
        SetupSignInForm(flow: flow, username: $username, password: $password)
      } else {
        FeedbinAccountPane(variant: .setup)
      }
    case .classification:
      ClassificationSettingsView(
        settings: classification.settings, variant: .setup,
        readAppleIntelligenceAvailability: classification.readAppleIntelligenceAvailability)
    case .categories:
      CategoryManagementView(variant: .setup, folderMoveShortcuts: .omitted)
    case .sync:
      SyncSettingsPane(variant: .setup)
    case .ready:
      SetupSummaryPane()
    }
  }
}

// MARK: - Account step

private struct SetupSignInForm: View {
  let flow: SetupFlow
  @Binding
  var username: String
  @Binding
  var password: String
  @Environment(AppFontSettings.self)
  private var fontSettings
  @FocusState
  private var isEmailFocused: Bool

  var body: some View {
    Form {
      Section("Feedbin Account") {
        TextField("Email", text: $username)
          .textContentType(.emailAddress)
          .focused($isEmailFocused)
          .accessibilityIdentifier("onboarding.email")
        SecureField("Password", text: $password)
          .textContentType(.password)
          .accessibilityIdentifier("onboarding.password")
      }
      if case .signInFailed(let message) = flow.phase {
        Text(message)
          .foregroundStyle(Color(nsColor: .systemRed))
          .font(fontSettings.caption)
      }
    }
    .formStyle(.grouped)
    .disabled(flow.phase == .signingIn)
    .onAppear { isEmailFocused = true }
  }
}

// MARK: - Ready step

private struct SetupSummaryPane: View {
  @Environment(SyncEngine.self)
  private var syncEngine
  @Environment(AppFontSettings.self)
  private var fontSettings
  @Query(filter: #Predicate<Category> { !$0.isSystem })
  private var categories: [Category]

  var body: some View {
    let summary = SetupSummary(
      username: syncEngine.account.storedUsername ?? "", categoryCount: categories.count)
    Form {
      Section {
        LabeledContent("Feedbin account", value: summary.account)
        LabeledContent("Sorting", value: summary.provider)
        LabeledContent("Categories", value: "\(summary.categoryCount)")
        LabeledContent("Sync every", value: summary.syncInterval)
        LabeledContent("Keep articles", value: summary.keepPeriod)
      } footer: {
        Text(
          "Feeder will now download your articles and sort them into your categories. The newest article is always first."
        )
        .font(fontSettings.body)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      }
    }
    .formStyle(.grouped)
  }
}

// MARK: - Controls

/// Back and the default button of the current step. Command-[ goes back, and
/// Return presses the default button.
private struct SetupControls: View {
  let flow: SetupFlow
  let username: String
  let password: String

  var body: some View {
    HStack {
      if flow.step > .account {
        Button("Back") { flow.goBack() }
          .keyboardShortcut("[", modifiers: .command)
          .disabled(!flow.canGoBack)
          .help("Back (⌘[)")
      }
      Spacer()
      if flow.phase == .signingIn {
        ProgressView()
          .controlSize(.small)
      }
      primaryButton
        .keyboardShortcut(.defaultAction)
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 12)
  }

  @ViewBuilder
  private var primaryButton: some View {
    switch flow.step {
    case .ready:
      Button("Start Reading") { flow.start() }
        .disabled(!flow.canStart)
        .accessibilityIdentifier("setup.start")
    case .account where flow.needsSignIn:
      Button("Continue") {
        Task { await flow.signIn(username: username, password: password) }
      }
      .disabled(username.isEmpty || password.isEmpty || flow.phase == .signingIn)
      .accessibilityIdentifier("setup.continue")
    default:
      Button("Continue") { flow.continueToNextStep() }
        .disabled(!flow.canContinue)
        .accessibilityIdentifier("setup.continue")
    }
  }
}

// MARK: - Preview

#Preview("Setup - Account") {
  setupPreview(account: .noAccount)
}

#Preview("Setup - Account Signing In") {
  setupPreview(account: .noAccount, phase: .signingIn)
}

#Preview("Setup - Account Rejected") {
  setupPreview(account: .noAccount, phase: .signInFailed(feedbinRejectedSignInMessage))
}

#Preview("Setup - Account Keychain Error") {
  setupPreview(account: .noAccount, phase: .signInFailed(feedbinKeychainSaveFailureMessage), textSize: .xxLarge)
}

#Preview("Setup - Account Stored") {
  setupPreview(phase: .step(.account))
}

#Preview("Setup - Classification") {
  setupPreview(phase: .step(.classification))
}

#Preview("Setup - Classification Apple Intelligence Unavailable") {
  setupPreview(phase: .step(.classification), isAppleIntelligenceAvailable: false)
}

#Preview("Setup - Classification Vercel No Key") {
  setupPreview(phase: .step(.classification), provider: .vercel)
}

#Preview("Setup - Categories") {
  setupPreview(phase: .step(.categories))
}

#Preview("Setup - Sync") {
  setupPreview(phase: .step(.sync))
}

#Preview("Setup - Ready") {
  setupPreview(phase: .step(.ready))
}

#Preview("Setup - Ready Huge Text") {
  setupPreview(phase: .step(.ready), textSize: .xxLarge)
}

@MainActor
private func setupPreview(
  account: FeedbinAccountPhase = .awaitingStart(username: "reader@example.com"),
  phase: SetupPhase? = nil,
  provider: ClassificationProviderKind = .appleFM,
  isAppleIntelligenceAvailable: Bool = true,
  textSize: AppTextSize = .medium
) -> some View {
  let container = PreviewSupport.makeContainer()
  let context = container.mainContext
  context.insert(Folder(label: "technology", displayName: "Technology", sortOrder: 0))
  context.insert(
    Category(
      label: "apple", displayName: "Apple", categoryDescription: "Apple company news.", sortOrder: 0,
      folderLabel: "technology"))
  context.insert(Category(label: "world_news", displayName: "World News", categoryDescription: "World news.", sortOrder: 1))
  context.insert(
    Category(
      label: uncategorizedLabel, displayName: "Uncategorized", categoryDescription: "Fallback", sortOrder: 2,
      isSystem: true))
  try? context.save()
  let syncEngine = SyncEngine.preview(account: account)
  return SetupView(
    flow: SetupFlow(syncEngine: syncEngine, phase: phase),
    classificationSettings: ClassificationSettingsModel(provider: provider, isInert: true),
    readAppleIntelligenceAvailability: { isAppleIntelligenceAvailable }
  )
  .environment(syncEngine)
  .environment(ClassificationEngine())
  .environment(AppFontSettings(textSize: textSize))
  .modelContainer(container)
}
