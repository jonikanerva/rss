import Foundation

/// One change of a stored API key from the key sheet of either app.
enum APIKeyEdit: Equatable {
  case save(String)
  case remove

  /// The key that a save stores for the text in the key field.
  nonisolated static func enteredKey(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  var progressText: String {
    self == .remove ? "Removing API key…" : "Saving API key…"
  }

  var failureText: String {
    self == .remove
      ? "Could not remove the API key from Keychain. Try again." : "Could not save the API key to Keychain. Try again."
  }

  /// Apply the edit through `settings`. `onCommit` runs after each completed
  /// store change, so the classification engine restarts with the key that the
  /// store holds; a save that fails after its delete completed removed the old
  /// key, so `onCommit` runs then too. Returns `failureText` for a failed edit,
  /// or `nil`.
  func apply(
    to settings: ClassificationSettingsModel, provider: ClassificationProviderKind, onCommit: () -> Void
  ) async -> String? {
    let hadKey = settings.hasStoredKey
    do {
      switch self {
      case .save(let value): try await settings.save(value, for: provider)
      case .remove: try await settings.removeKey(for: provider)
      }
      onCommit()
      return nil
    } catch {
      if hadKey, !settings.hasStoredKey { onCommit() }
      return failureText
    }
  }
}

extension ClassificationSettingsModel {
  /// The key row of a cloud provider in Settings.
  var keyStatusText: String {
    isLoadingKey ? "Checking API key…" : (hasStoredKey ? "API key is saved" : "No API key configured")
  }

  var keyStatusSymbol: String {
    hasStoredKey ? "checkmark.circle" : "key"
  }

  var keyEditTitle: String {
    hasStoredKey ? "Edit" : "Add Key"
  }
}

// Probe for the UI Checks start rule. Not for merge.
