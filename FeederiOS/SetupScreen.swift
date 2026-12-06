import SwiftData
import SwiftUI

/// The setup steps of the iPhone (`STACK.md § 8`). Each step pushes in one
/// navigation stack, so the system back button goes to the previous step.
/// Continue is the primary action at the bottom of each step.
struct SetupScreen: View {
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
    readAppleIntelligenceAvailability: @escaping () -> Bool = AppleFMClassificationProvider.isSystemModelAvailable
  ) {
    _flow = State(initialValue: flow)
    _classification = State(
      initialValue: SetupClassification(
        settings: classificationSettings, readAppleIntelligenceAvailability: readAppleIntelligenceAvailability))
  }

  var body: some View {
    NavigationStack(path: Binding(get: { flow.path }, set: { flow.showPath($0) })) {
      stepScreen(.account)
        .navigationDestination(for: SetupStep.self) { step in
          stepScreen(step)
        }
    }
    .onChange(of: syncEngine.account) {
      flow.accountChanged()
      // The Keychain holds a stored password; the view keeps no copy.
      if !flow.needsSignIn { password = "" }
    }
  }

  private func stepScreen(_ step: SetupStep) -> some View {
    SetupStepScreen(
      step: step, flow: flow, classification: classification, username: $username, password: $password)
  }
}

/// The inputs of the classification pane, injected so that a preview never
/// reads the Keychain or the system model.
private struct SetupClassification {
  let settings: ClassificationSettingsModel
  let readAppleIntelligenceAvailability: () -> Bool
}

/// The message, the pane, and the primary action of one step.
private struct SetupStepScreen: View {
  let step: SetupStep
  let flow: SetupFlow
  let classification: SetupClassification
  @Binding
  var username: String
  @Binding
  var password: String

  var body: some View {
    pane
      .navigationTitle(step.title)
      .safeAreaBar(edge: .top) {
        if let message = step.message {
          Text(message)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
            .padding(.bottom, 8)
        }
      }
      .safeAreaBar(edge: .bottom) {
        SetupPrimaryButton(step: step, flow: flow, username: username, password: password)
      }
  }

  @ViewBuilder
  private var pane: some View {
    switch step {
    case .account:
      if flow.needsSignIn {
        SetupSignInForm(flow: flow, username: $username, password: $password)
      } else {
        AccountSettingsPane(variant: .setup)
      }
    case .classification:
      ClassificationSettingsPane(
        settings: classification.settings, variant: .setup,
        readAppleIntelligenceAvailability: classification.readAppleIntelligenceAvailability)
    case .categories:
      TaxonomyScreen(variant: .setup)
    case .sync:
      SyncSettingsPane(variant: .setup)
    case .ready:
      SetupSummaryForm()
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

  var body: some View {
    Form {
      Section {
        TextField("Email", text: $username)
          .textContentType(.username)
          .keyboardType(.emailAddress)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
        SecureField("Password", text: $password)
          .textContentType(.password)
          .onSubmit {
            guard !username.isEmpty, !password.isEmpty else { return }
            Task { await flow.signIn(username: username, password: password) }
          }
      } header: {
        Text("Feedbin Account")
      } footer: {
        if case .signInFailed(let message) = flow.phase {
          Text(message)
            .foregroundStyle(.red)
        }
      }
    }
    .disabled(flow.phase == .signingIn)
  }
}

// MARK: - Ready step

private struct SetupSummaryForm: View {
  @Environment(SyncEngine.self)
  private var syncEngine
  @Query(filter: #Predicate<Category> { !$0.isSystem })
  private var categories: [Category]

  var body: some View {
    let summary = SetupSummary(username: syncEngine.account.storedUsername ?? "", categoryCount: categories.count)
    Form {
      Section {
        ForEach(summary.rows, id: \.label) { row in
          LabeledContent(row.label, value: row.value)
        }
      } footer: {
        Text(SetupCopy.readyFooter)
      }
    }
  }
}

// MARK: - Primary action

/// Continue on each step, and Start Reading on the Ready step. The stack keeps
/// the screens below the top step, so only the button of the current step
/// acts.
private struct SetupPrimaryButton: View {
  let step: SetupStep
  let flow: SetupFlow
  let username: String
  let password: String

  var body: some View {
    Button(action: action) {
      Group {
        if signsIn, flow.phase == .signingIn {
          ProgressView()
            .accessibilityLabel("Connecting")
        } else {
          Text(title)
        }
      }
      .frame(maxWidth: .infinity)
    }
    .buttonStyle(.borderedProminent)
    .controlSize(.large)
    .disabled(!isEnabled)
    .padding(.horizontal)
    .padding(.bottom, 8)
  }

  private var title: String {
    step == .ready ? SetupCopy.startTitle : SetupCopy.continueTitle
  }

  private var signsIn: Bool { step == .account && flow.needsSignIn }

  private var isEnabled: Bool {
    guard flow.step == step else { return false }
    if step == .ready { return flow.canStart }
    if signsIn { return !username.isEmpty && !password.isEmpty && flow.phase != .signingIn }
    return flow.canContinue
  }

  private func action() {
    guard flow.step == step else { return }
    if step == .ready {
      flow.start()
    } else if signsIn {
      Task { await flow.signIn(username: username, password: password) }
    } else {
      flow.continueToNextStep()
    }
  }
}

// MARK: - Previews

#Preview("Setup - Account") {
  setupPreview(account: .noAccount)
}

#Preview("Setup - Account Signing In") {
  setupPreview(account: .noAccount, phase: .signingIn)
}

#Preview("Setup - Account Rejected") {
  setupPreview(account: .noAccount, phase: .signInFailed(feedbinRejectedSignInMessage))
}

#Preview("Setup - Account Keychain Error, Largest Text") {
  setupPreview(account: .noAccount, phase: .signInFailed(feedbinKeychainSaveFailureMessage))
    .dynamicTypeSize(.accessibility5)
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

#Preview("Setup - Classification Vercel No Key, Largest Text") {
  setupPreview(phase: .step(.classification), provider: .vercel)
    .dynamicTypeSize(.accessibility5)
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

#Preview("Setup - Ready, Largest Text, Dark") {
  setupPreview(phase: .step(.ready))
    .dynamicTypeSize(.accessibility5)
    .preferredColorScheme(.dark)
}

@MainActor
private func setupPreview(
  account: FeedbinAccountPhase = .awaitingStart(username: "reader@example.com"),
  phase: SetupPhase? = nil,
  provider: ClassificationProviderKind = .appleFM,
  isAppleIntelligenceAvailable: Bool = true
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
  let classification = ClassificationEngine()
  return SetupScreen(
    flow: SetupFlow(syncEngine: syncEngine, phase: phase),
    classificationSettings: ClassificationSettingsModel(provider: provider, isInert: true),
    readAppleIntelligenceAvailability: { isAppleIntelligenceAvailable }
  )
  .environment(syncEngine)
  .environment(classification)
  .environment(ForegroundSession(syncEngine: syncEngine, classificationEngine: classification))
  .modelContainer(container)
}
