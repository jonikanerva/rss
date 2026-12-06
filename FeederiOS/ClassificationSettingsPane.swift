import SwiftUI

/// The classification settings of this iPhone, as in the Classification pane
/// of the Mac Settings: the provider, the Vercel AI Gateway key and decision
/// model, and Retry after a stop. The iPhone keeps its own provider choice and
/// its own key, in the Keychain of this device only (`STACK.md § 8`). The pane
/// probes the key with attributes only, so it never reads the secret. The
/// setup variant hides the stop, Retry, and the reclassification prompt, and
/// notes an Apple Intelligence that is not available.
struct ClassificationSettingsPane: View {
  @Environment(ClassificationEngine.self)
  private var classificationEngine
  @Environment(SyncEngine.self)
  private var syncEngine
  @State
  private var settings: ClassificationSettingsModel
  @State
  private var isEditingKey = false
  @State
  private var isAppleIntelligenceAvailable = true
  private let variant: SettingsPaneVariant
  private let readAppleIntelligenceAvailability: () -> Bool

  init(
    settings: ClassificationSettingsModel = ClassificationSettingsModel(), variant: SettingsPaneVariant = .settings,
    readAppleIntelligenceAvailability: @escaping () -> Bool = AppleFMClassificationProvider.isSystemModelAvailable
  ) {
    _settings = State(initialValue: settings)
    self.variant = variant
    self.readAppleIntelligenceAvailability = readAppleIntelligenceAvailability
  }

  var body: some View {
    Form {
      Section {
        Picker("Provider", selection: Binding(get: { settings.provider }, set: selectProvider)) {
          ForEach(ClassificationProviderKind.allCases, id: \.self) { kind in
            Text(kind.displayName).tag(kind)
          }
        }
        .pickerStyle(.inline)
        .labelsHidden()
      } header: {
        Text("Classification Provider")
      } footer: {
        VStack(alignment: .leading, spacing: 8) {
          Text(settings.provider.subtitle)
          if variant == .setup, settings.provider == .appleFM, !isAppleIntelligenceAvailable {
            Label(SetupCopy.appleIntelligenceUnavailable, systemImage: "info.circle")
          }
        }
      }
      if settings.provider == .vercel {
        Section(settings.provider.displayName) {
          Label(settings.keyStatusText, systemImage: settings.keyStatusSymbol)
          Button(settings.keyEditTitle) { isEditingKey = true }
            .disabled(settings.isLoadingKey)
          if variant == .settings, let abort = classificationEngine.lastAbort,
            classificationEngine.lastAbortProvider == settings.provider
          {
            Label(abort.displayLabel(reportedBy: classificationEngine.lastAbortProvider), systemImage: abort.symbolName)
              .foregroundStyle(.secondary)
            Button("Retry", action: retry)
              .disabled(classificationEngine.isClassifying || !settings.hasStoredKey)
          }
        }
        Section {
          Picker("Decision model", selection: Binding(get: { settings.vercelModel }, set: selectVercelModel)) {
            ForEach(VercelDecisionModel.allCases, id: \.self) { model in
              Text(model.displayName).tag(model)
            }
          }
          .pickerStyle(.inline)
          .labelsHidden()
        } header: {
          Text("Decision Model")
        } footer: {
          Text(
            "Article titles, text, and category definitions are sent to Vercel AI Gateway and \(settings.vercelModel.recipientName) for classification."
          )
        }
      }
    }
    .navigationTitle("Classification")
    .task(id: "\(settings.provider.rawValue)|\(settings.keyRevision)") { await settings.refreshKey() }
    .task(id: settings.provider) {
      guard variant == .setup, settings.provider == .appleFM else { return }
      isAppleIntelligenceAvailable = readAppleIntelligenceAvailability()
    }
    .sheet(isPresented: $isEditingKey, onDismiss: { settings.keyEditorClosed() }) {
      APIKeySheet(settings: settings, provider: settings.provider, onCommit: configurationChanged)
    }
    // No classification runs before the start, so the setup variant drops
    // the prompt.
    .onChange(of: settings.reclassificationTarget) { _, target in
      if variant == .setup, target != nil { settings.dismissReclassificationPrompt() }
    }
    .reclassificationAlert(target: variant == .settings ? settings.reclassificationTarget : nil) {
      guard let writer = syncEngine.writer else { return }
      Task { await classificationEngine.reclassifyAll(writer: writer) }
    } onDismiss: {
      settings.dismissReclassificationPrompt()
    }
  }

  private func selectProvider(_ provider: ClassificationProviderKind) {
    if settings.select(provider) { configurationChanged() }
  }

  private func selectVercelModel(_ model: VercelDecisionModel) {
    if settings.selectVercelModel(model) { configurationChanged() }
  }

  private func retry() {
    guard let writer = syncEngine.writer else { return }
    Task { await classificationEngine.classifyUnclassified(writer: writer) }
  }

  /// A failure never selects another provider: the drain restarts with the
  /// provider that the user selected (`STACK.md → Cloud classification`).
  private func configurationChanged() {
    guard !settings.isInert, let writer = syncEngine.writer else { return }
    classificationEngine.configurationChanged(writer: writer)
  }
}

/// Saves or removes the API key of `provider`. The sheet stays open, with the
/// error, when the Keychain write fails.
struct APIKeySheet: View {
  let settings: ClassificationSettingsModel
  let provider: ClassificationProviderKind
  let onCommit: () -> Void
  @Environment(\.dismiss)
  private var dismiss
  @State
  private var editKey = ""
  @State
  private var errorMessage: String?
  @State
  private var operation: APIKeyEdit?
  @FocusState
  private var isKeyFocused: Bool

  init(
    settings: ClassificationSettingsModel, provider: ClassificationProviderKind, errorMessage: String? = nil,
    onCommit: @escaping () -> Void
  ) {
    self.settings = settings
    self.provider = provider
    self.onCommit = onCommit
    _errorMessage = State(initialValue: errorMessage)
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          SecureField("Enter API key", text: $editKey)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .accessibilityLabel("\(provider.displayName) API key")
            .focused($isKeyFocused)
        } footer: {
          if let errorMessage {
            Label(errorMessage, systemImage: "exclamationmark.triangle")
          } else if settings.hasStoredKey {
            Label("A key is currently saved", systemImage: "checkmark.circle")
          }
        }
        if let operation {
          Section {
            ProgressView(operation.progressText)
          }
        }
        if settings.hasStoredKey {
          Section {
            Button("Remove Key", role: .destructive) { operation = .remove }
          }
        }
      }
      .navigationTitle("\(provider.displayName) API Key")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") { operation = .save(APIKeyEdit.enteredKey(editKey)) }
            .disabled(APIKeyEdit.enteredKey(editKey).isEmpty)
        }
      }
    }
    .disabled(operation != nil)
    .interactiveDismissDisabled(operation != nil)
    .task(id: operation) {
      if let operation { await perform(operation) }
    }
    .onAppear { isKeyFocused = true }
  }

  /// A completed Security write must reach the engine even if dismissal
  /// cancels the view task.
  private func perform(_ operation: APIKeyEdit) async {
    guard let failure = await operation.apply(to: settings, provider: provider, onCommit: onCommit) else {
      dismiss()
      return
    }
    guard !Task.isCancelled else { return }
    errorMessage = failure
    self.operation = nil
  }
}

// MARK: - Previews

/// Seeds the engine with a stop of `reason`, as the drain reports it.
private struct ClassificationPanePreview: View {
  private let settings: ClassificationSettingsModel
  private let engine = ClassificationEngine(providerFactoryOverride: { HeadlessClassificationProvider() })

  init(
    provider: ClassificationProviderKind = .vercel, reason: ClassificationAbortReason? = nil, hasKey: Bool = true,
    model: VercelDecisionModel? = nil
  ) {
    settings = ClassificationSettingsModel(
      provider: provider, store: MemoryClassificationKeyStore(values: hasKey ? [provider: "preview"] : [:]),
      isInert: true, vercelModel: model)
    engine.applyPreviewState(lastAbort: reason, provider: provider)
  }

  var body: some View {
    NavigationStack {
      ClassificationSettingsPane(settings: settings)
    }
    .environment(engine)
    .environment(SyncEngine.preview(account: .signedIn(username: "reader@example.com")))
  }
}

#Preview("Apple Foundation Models") {
  ClassificationPanePreview(provider: .appleFM)
}

#Preview("Vercel - No Key") {
  ClassificationPanePreview(hasKey: false)
}

#Preview("Vercel - Saved Key") {
  ClassificationPanePreview()
}

#Preview("Vercel - Decision-1.1") {
  ClassificationPanePreview(model: .microsoftDecision)
}

#Preview("Vercel - GPT-6 Luna Decisions, Largest Text, Dark") {
  ClassificationPanePreview(model: .lunaDecisions)
    .dynamicTypeSize(.accessibility5)
    .preferredColorScheme(.dark)
}

#Preview("Vercel - Needs Key") {
  ClassificationPanePreview(reason: .needsKey, hasKey: false)
}

#Preview("Vercel - Key Rejected") {
  ClassificationPanePreview(reason: .keyRejected)
}

#Preview("Vercel - Key Unreadable") {
  ClassificationPanePreview(reason: .keyUnreadable)
}

#Preview("Vercel - Quota, Largest Text") {
  ClassificationPanePreview(reason: .quotaExhausted)
    .dynamicTypeSize(.accessibility5)
}

#Preview("Vercel - Model Rejected") {
  ClassificationPanePreview(reason: .modelRejected)
}

#Preview("Vercel - Invalid Categories") {
  ClassificationPanePreview(reason: .invalidCategories)
}

#Preview("Vercel - Large Categories") {
  ClassificationPanePreview(reason: .inputTooLarge)
}

#Preview("Vercel - Invalid Response") {
  ClassificationPanePreview(reason: .invalidResponse)
}

#Preview("Vercel - Offline") {
  ClassificationPanePreview(reason: .offline)
}

#Preview("Vercel - Service Limit") {
  ClassificationPanePreview(reason: .rateLimited)
}

#Preview("Vercel - Unavailable") {
  ClassificationPanePreview(reason: .providerUnavailable)
}

#Preview("Key Sheet") {
  APIKeySheet(settings: ClassificationSettingsModel(provider: .vercel, isInert: true), provider: .vercel, onCommit: {})
}

#Preview("Key Sheet - Saved Key") {
  APIKeySheet(
    settings: ClassificationSettingsModel(
      provider: .vercel, store: MemoryClassificationKeyStore(values: [.vercel: "preview"]), isInert: true),
    provider: .vercel, onCommit: {})
}

#Preview("Key Sheet - Keychain Error, Largest Text") {
  APIKeySheet(
    settings: ClassificationSettingsModel(provider: .vercel, isInert: true), provider: .vercel,
    errorMessage: APIKeyEdit.save("").failureText, onCommit: {}
  )
  .dynamicTypeSize(.accessibility5)
}
