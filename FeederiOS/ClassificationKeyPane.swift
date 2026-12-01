import SwiftUI

/// The Vercel AI Gateway API key of this iPhone. The key lives in the Keychain
/// of this device only (`STACK.md § 8`). The pane probes the key with
/// attributes only, so it never reads the secret.
struct ClassificationKeyPane: View {
  private let provider = ClassificationProviderKind.vercel
  @State
  private var settings: ClassificationSettingsModel
  @State
  private var isEditingKey = false

  /// The model tracks the key of the provider that it holds, so the pane gives
  /// it the Vercel provider whatever provider the stored setting names.
  init(settings: ClassificationSettingsModel = ClassificationSettingsModel(provider: .vercel)) {
    _settings = State(initialValue: settings)
  }

  var body: some View {
    Form {
      Section(provider.displayName) {
        Label(settings.keyStatusText, systemImage: settings.keyStatusSymbol)
        Button(settings.keyEditTitle) { isEditingKey = true }
          .disabled(settings.isLoadingKey)
      }
    }
    .navigationTitle("Classification")
    .task(id: settings.keyRevision) { await settings.refreshKey() }
    .sheet(isPresented: $isEditingKey) {
      APIKeySheet(settings: settings, provider: provider)
    }
  }
}

/// Saves or removes the API key of `provider`. The sheet stays open, with the
/// error, when the Keychain write fails.
struct APIKeySheet: View {
  let settings: ClassificationSettingsModel
  let provider: ClassificationProviderKind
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

  init(settings: ClassificationSettingsModel, provider: ClassificationProviderKind, errorMessage: String? = nil) {
    self.settings = settings
    self.provider = provider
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

  /// The iPhone runs no classification yet, so no engine learns of the
  /// change.
  private func perform(_ operation: APIKeyEdit) async {
    guard let failure = await operation.apply(to: settings, provider: provider, onCommit: {}) else {
      dismiss()
      return
    }
    guard !Task.isCancelled else { return }
    errorMessage = failure
    self.operation = nil
  }
}

// MARK: - Previews

#Preview("Classification - No Key") {
  NavigationStack {
    ClassificationKeyPane(settings: ClassificationSettingsModel(provider: .vercel, isInert: true))
  }
}

#Preview("Classification - Saved Key") {
  NavigationStack {
    ClassificationKeyPane(
      settings: ClassificationSettingsModel(
        provider: .vercel, store: MemoryClassificationKeyStore(values: [.vercel: "preview"]), isInert: true))
  }
}

#Preview("Classification - Largest Text, Dark") {
  NavigationStack {
    ClassificationKeyPane(settings: ClassificationSettingsModel(provider: .vercel, isInert: true))
  }
  .dynamicTypeSize(.accessibility5)
  .preferredColorScheme(.dark)
}

#Preview("Key Sheet") {
  APIKeySheet(settings: ClassificationSettingsModel(provider: .vercel, isInert: true), provider: .vercel)
}

#Preview("Key Sheet - Saved Key") {
  APIKeySheet(
    settings: ClassificationSettingsModel(
      provider: .vercel, store: MemoryClassificationKeyStore(values: [.vercel: "preview"]), isInert: true),
    provider: .vercel)
}

#Preview("Key Sheet - Keychain Error, Largest Text") {
  APIKeySheet(
    settings: ClassificationSettingsModel(provider: .vercel, isInert: true), provider: .vercel,
    errorMessage: APIKeyEdit.save("").failureText
  )
  .dynamicTypeSize(.accessibility5)
}
