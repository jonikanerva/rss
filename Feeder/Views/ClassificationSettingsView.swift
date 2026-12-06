import FoundationModels
import SwiftData
import SwiftUI

/// The setup variant hides the abort banner, Retry, and the reclassification
/// prompt, and notes an Apple Intelligence that is not available.
struct ClassificationSettingsView: View {
  @Environment(ClassificationEngine.self)
  private var classificationEngine
  @Environment(SyncEngine.self)
  private var syncEngine
  @Environment(AppFontSettings.self)
  private var fontSettings
  @State
  private var settings: ClassificationSettingsModel
  @State
  private var keyEditor: ClassificationProviderKind?
  @State
  private var isAppleIntelligenceAvailable = true
  private let variant: SettingsPaneVariant
  private let readAppleIntelligenceAvailability: () -> Bool

  static let systemAppleIntelligenceAvailability: () -> Bool = {
    AppleFMClassificationProvider.abortReason(for: SystemLanguageModel.default.availability) == nil
  }

  init(
    settings: ClassificationSettingsModel = ClassificationSettingsModel(),
    variant: SettingsPaneVariant = .settings,
    readAppleIntelligenceAvailability: @escaping () -> Bool = systemAppleIntelligenceAvailability
  ) {
    _settings = State(initialValue: settings)
    self.variant = variant
    self.readAppleIntelligenceAvailability = readAppleIntelligenceAvailability
  }

  var body: some View {
    Form {
      Section("Classification Provider") {
        Picker("Provider", selection: Binding(get: { settings.provider }, set: selectProvider)) {
          ForEach(ClassificationProviderKind.allCases, id: \.self) { kind in
            Text(kind.displayName)
              .accessibilityIdentifier("classification.provider.\(kind.rawValue)")
              .tag(kind)
          }
        }
        .pickerStyle(.radioGroup)
        .labelsHidden()
        Text(settings.provider.subtitle).font(fontSettings.caption).foregroundStyle(.secondary)
        if variant == .setup, settings.provider == .appleFM, !isAppleIntelligenceAvailable {
          Label(
            "Apple Intelligence is not available. Turn it on in System Settings, or choose another provider. You can continue now.",
            systemImage: "info.circle"
          )
          .font(fontSettings.caption)
          .foregroundStyle(.secondary)
        }
      }
      if settings.provider == .vercel {
        Section(settings.provider.displayName) {
          HStack {
            Label(settings.keyStatusText, systemImage: settings.keyStatusSymbol)
            Spacer()
            Button(settings.keyEditTitle) { keyEditor = settings.provider }
              .controlSize(.small)
              .accessibilityIdentifier("classification.key.edit")
              .disabled(settings.isLoadingKey)
          }
          if variant == .settings, let abort = classificationEngine.lastAbort,
            classificationEngine.lastAbortProvider == settings.provider
          {
            HStack {
              Label(abort.displayLabel(reportedBy: classificationEngine.lastAbortProvider), systemImage: abort.symbolName)
                .font(fontSettings.caption)
                .foregroundStyle(.secondary)
              Spacer()
              Button("Retry") {
                Task {
                  if let writer = syncEngine.writer { await classificationEngine.classifyUnclassified(writer: writer) }
                }
              }
              .disabled(classificationEngine.isClassifying || !settings.hasStoredKey)
              .accessibilityIdentifier("classification.retry")
            }
          }
        }
        Section("Decision Model") {
          Picker("Decision model", selection: Binding(get: { settings.vercelModel }, set: selectVercelModel)) {
            ForEach(VercelDecisionModel.allCases, id: \.self) { model in
              Text(model.displayName)
                .accessibilityIdentifier("classification.vercel.model.\(model.rawValue)")
                .tag(model)
            }
          }
          .pickerStyle(.radioGroup)
          .labelsHidden()
          Text(
            "Article titles, text, and category definitions are sent to Vercel AI Gateway and \(settings.vercelModel.recipientName) for classification."
          )
          .font(fontSettings.caption)
          .foregroundStyle(.secondary)
        }
      }
    }
    .formStyle(.grouped)
    .sheet(item: $keyEditor, onDismiss: { settings.keyEditorClosed() }) { provider in
      APIKeyEditSheet(settings: settings, provider: provider) { configurationChanged() }
    }
    .task(id: "\(settings.provider.rawValue)|\(settings.keyRevision)") { await settings.refreshKey() }
    .task(id: settings.provider) {
      guard variant == .setup, settings.provider == .appleFM else { return }
      isAppleIntelligenceAvailable = readAppleIntelligenceAvailability()
    }
    // The setup variant drops the prompt, so it cannot show later when the
    // Settings window changes to the settings variant.
    .onChange(of: settings.reclassificationTarget) { _, target in
      if variant == .setup, target != nil { settings.dismissReclassificationPrompt() }
    }
    .reclassificationAlert(target: variant == .settings ? settings.reclassificationTarget : nil) {
      Task {
        if let writer = syncEngine.writer { await classificationEngine.reclassifyAll(writer: writer) }
      }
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

  private func configurationChanged() {
    guard !settings.isInert, let writer = syncEngine.writer else { return }
    classificationEngine.configurationChanged(writer: writer)
  }
}

extension ClassificationProviderKind: Identifiable {
  var id: String { rawValue }
}

private struct APIKeyEditSheet: View {
  let settings: ClassificationSettingsModel
  let provider: ClassificationProviderKind
  let onCommit: () -> Void
  @Environment(\.dismiss)
  private var dismiss
  @Environment(AppFontSettings.self)
  private var fontSettings
  @State
  private var editKey = ""
  @State
  private var errorMessage: String?
  @FocusState
  private var isKeyFocused: Bool
  @State
  private var operation: APIKeyEdit?

  init(
    settings: ClassificationSettingsModel, provider: ClassificationProviderKind,
    errorMessage: String? = nil, onCommit: @escaping () -> Void
  ) {
    self.settings = settings
    self.provider = provider
    self.onCommit = onCommit
    _errorMessage = State(initialValue: errorMessage)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text("\(provider.displayName) API Key").font(fontSettings.headline)
      SecureField("Enter API key", text: $editKey)
        .textFieldStyle(.roundedBorder)
        .accessibilityLabel("\(provider.displayName) API key")
        .accessibilityIdentifier("classification.key.field")
        .focused($isKeyFocused)
      if settings.hasStoredKey {
        Label("A key is currently saved", systemImage: "checkmark.circle")
          .font(fontSettings.caption)
      }
      if let operation {
        ProgressView(operation.progressText)
          .controlSize(.small)
      }
      if let errorMessage {
        Label(errorMessage, systemImage: "exclamationmark.triangle")
          .font(fontSettings.caption)
      }
      HStack {
        if settings.hasStoredKey {
          Button("Remove Key", role: .destructive) { operation = .remove }
            .accessibilityIdentifier("classification.key.remove")
        }
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Save") { operation = .save(APIKeyEdit.enteredKey(editKey)) }
          .keyboardShortcut(.defaultAction)
          .disabled(APIKeyEdit.enteredKey(editKey).isEmpty)
          .accessibilityIdentifier("classification.key.save")
      }
    }
    .disabled(operation != nil)
    .padding()
    .frame(width: 400)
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

#Preview("Vercel — needs key") {
  ClassificationSettingsView(settings: ClassificationSettingsModel(provider: .vercel, isInert: true))
    .environment(SyncEngine.preview()).environment(ClassificationEngine()).environment(AppFontSettings())
    .frame(width: 420, height: 450)
}

#Preview("Vercel — saved key") {
  ClassificationSettingsView(
    settings: ClassificationSettingsModel(
      provider: .vercel, store: MemoryClassificationKeyStore(values: [.vercel: "preview"]), isInert: true)
  )
  .environment(SyncEngine.preview()).environment(ClassificationEngine()).environment(AppFontSettings())
  .frame(width: 550, height: 550)
}

#Preview("Vercel — Decision-1.1") {
  ClassificationSettingsView(
    settings: ClassificationSettingsModel(
      provider: .vercel, store: MemoryClassificationKeyStore(values: [.vercel: "preview"]), isInert: true,
      vercelModel: .microsoftDecision)
  )
  .environment(SyncEngine.preview()).environment(ClassificationEngine()).environment(AppFontSettings(textSize: .xxLarge))
  .frame(width: 550, height: 550)
}

#Preview("Vercel — GPT-6 Luna Decisions") {
  ClassificationSettingsView(
    settings: ClassificationSettingsModel(
      provider: .vercel, store: MemoryClassificationKeyStore(values: [.vercel: "preview"]), isInert: true,
      vercelModel: .lunaDecisions)
  )
  .environment(SyncEngine.preview()).environment(ClassificationEngine()).environment(AppFontSettings(textSize: .xxLarge))
  .frame(width: 550, height: 600)
}

#Preview("Apple Foundation Models") {
  ClassificationSettingsView(settings: ClassificationSettingsModel(provider: .appleFM, isInert: true))
    .environment(SyncEngine.preview()).environment(ClassificationEngine()).environment(AppFontSettings())
    .frame(width: 420, height: 300)
}

private struct ClassificationSettingsPreview: View {
  private let engine: ClassificationEngine
  private let provider: ClassificationProviderKind
  private let hasKey: Bool

  init(provider: ClassificationProviderKind = .vercel, reason: ClassificationAbortReason? = nil, hasKey: Bool = true) {
    self.provider = provider
    self.hasKey = hasKey
    engine = ClassificationEngine(providerFactoryOverride: { HeadlessClassificationProvider() })
    engine.applyPreviewState(lastAbort: reason, provider: provider)
  }

  var body: some View {
    ClassificationSettingsView(
      settings: ClassificationSettingsModel(
        provider: provider,
        store: MemoryClassificationKeyStore(values: hasKey ? [provider: "preview"] : [:]),
        isInert: true)
    )
    .environment(SyncEngine.preview()).environment(engine)
    .environment(AppFontSettings(textSize: .xxLarge))
    .frame(width: 420, height: 550)
  }
}

#Preview("Vercel — offline") { ClassificationSettingsPreview(reason: .offline) }
#Preview("Vercel — invalid key") { ClassificationSettingsPreview(reason: .keyRejected) }
#Preview("Vercel — service limit") { ClassificationSettingsPreview(reason: .rateLimited) }
#Preview("Vercel — quota") { ClassificationSettingsPreview(reason: .quotaExhausted) }
#Preview("Vercel — rejected request") { ClassificationSettingsPreview(reason: .modelRejected) }
#Preview("Vercel — invalid response") { ClassificationSettingsPreview(reason: .invalidResponse) }
#Preview("Vercel — invalid categories") {
  ClassificationSettingsPreview(reason: .invalidCategories).preferredColorScheme(.dark)
}
#Preview("Vercel — large categories") { ClassificationSettingsPreview(reason: .inputTooLarge) }
#Preview("Vercel — unavailable") { ClassificationSettingsPreview(reason: .providerUnavailable) }
#Preview("Vercel — key unreadable") { ClassificationSettingsPreview(reason: .keyUnreadable) }
#Preview("Vercel — needs key banner") { ClassificationSettingsPreview(reason: .needsKey, hasKey: false) }
#Preview("Vercel — key sheet") {
  APIKeyEditSheet(settings: ClassificationSettingsModel(provider: .vercel, isInert: true), provider: .vercel, onCommit: {})
    .environment(AppFontSettings())
}
#Preview("Vercel — Keychain denied") {
  APIKeyEditSheet(
    settings: ClassificationSettingsModel(provider: .vercel, isInert: true), provider: .vercel,
    errorMessage: APIKeyEdit.save("").failureText, onCommit: {}
  )
  .environment(AppFontSettings(textSize: .xxLarge))
  .preferredColorScheme(.dark)
}
