import SwiftUI

/// The launch state when the store does not open. The store files stay in
/// place until the user chooses Start Over, and Start Over moves them to a
/// backup folder next to the store. An iPhone app does not quit itself, so
/// Start Over is the only action.
struct StoreRecoveryScreen: View {
  let failure: StoreFailure
  let startOver: () -> Void

  var body: some View {
    ScrollView {
      ContentUnavailableView {
        Label(title, systemImage: "externaldrive.badge.xmark")
      } description: {
        VStack(spacing: 12) {
          Text(explanation)
          Text(detail)
            .font(.footnote)
            .foregroundStyle(.tertiary)
            .textSelection(.enabled)
            .accessibilityLabel("Error details: \(detail)")
        }
      } actions: {
        Button("Start Over", action: startOver)
          .buttonStyle(.borderedProminent)
          .accessibilityHint("Moves the current database to a backup folder and opens a new database.")
      }
    }
  }

  private var title: String {
    switch failure {
    case .openFailed: "Feeder could not open its database"
    case .startOverFailed: "Feeder could not start over"
    }
  }

  private var explanation: String {
    switch failure {
    case .openFailed:
      "Your folders, categories, and articles are still on this iPhone. To keep them, install another version of Feeder, or start over with a new database. Start Over moves the current database to a backup folder next to it."
    case .startOverFailed:
      "Feeder deleted no database file. Try Start Over again."
    }
  }

  private var detail: String {
    switch failure {
    case .openFailed(let detail), .startOverFailed(let detail): detail
    }
  }
}

/// The launch state when the store opened but its bootstrap failed.
struct BootstrapFailedScreen: View {
  let message: String

  var body: some View {
    ScrollableUnavailableView {
      ContentUnavailableView {
        Label("Couldn't open your feeds", systemImage: "exclamationmark.triangle")
      } description: {
        Text(message)
      }
    }
  }
}

// MARK: - Previews

#Preview("Store Recovery - Open Failed") {
  StoreRecoveryScreen(failure: .openFailed(detail: "The file “Feeder.store” could not be opened."), startOver: {})
}

#Preview("Store Recovery - Start Over Failed") {
  StoreRecoveryScreen(
    failure: .startOverFailed(
      detail:
        "Feeder could not move Feeder.store-wal to the backup folder. The database files are in their original place."
    ),
    startOver: {}
  )
}

#Preview("Store Recovery - Largest Text") {
  StoreRecoveryScreen(failure: .openFailed(detail: "The file “Feeder.store” could not be opened."), startOver: {})
    .dynamicTypeSize(.accessibility5)
}

#Preview("Bootstrap Failed") {
  BootstrapFailedScreen(message: "The operation couldn’t be completed.")
}

#Preview("Bootstrap Failed - Largest Text") {
  BootstrapFailedScreen(message: "The operation couldn’t be completed.")
    .dynamicTypeSize(.accessibility5)
}
