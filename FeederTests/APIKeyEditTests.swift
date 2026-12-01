import Foundation
import Security
import Testing

@testable import Feeder

/// `APIKeyEdit` is the key sheet action of both apps. The engine must learn of
/// every completed store change, and of no change that did not happen.
@MainActor
@Suite("API key edit")
struct APIKeyEditTests {
  @MainActor
  private final class CommitCounter {
    var count = 0
  }

  /// The iPhone pane builds its model for the Vercel provider, whatever the
  /// stored provider setting names.
  private func vercelSettings(_ store: any ClassificationKeyStore) -> ClassificationSettingsModel {
    ClassificationSettingsModel(provider: .vercel, store: store, isInert: true)
  }

  @Test
  func savedKeyCommitsOnceAndShowsAsSaved() async {
    let settings = vercelSettings(MemoryClassificationKeyStore())
    await settings.refreshKey()
    let commits = CommitCounter()

    let failure = await APIKeyEdit.save("key").apply(to: settings, provider: .vercel) { commits.count += 1 }

    #expect(failure == nil)
    #expect(commits.count == 1)
    #expect(settings.hasStoredKey)
    #expect(settings.keyStatusText == "API key is saved")
  }

  @Test
  func failedAddAfterTheDeleteStillCommitsTheRemovedKey() async {
    let store = RecordingClassificationKeyStore(probe: .success(true))
    let settings = vercelSettings(store)
    await settings.refreshKey()
    await store.configureAddFailure(.osStatus(errSecInteractionNotAllowed))
    let commits = CommitCounter()

    let failure = await APIKeyEdit.save("new").apply(to: settings, provider: .vercel) { commits.count += 1 }

    #expect(failure == "Could not save the API key to Keychain. Try again.")
    #expect(commits.count == 1)
    #expect(!settings.hasStoredKey)
  }

  @Test
  func failedDeleteChangesNothingAndCommitsNothing() async {
    let store = RecordingClassificationKeyStore(probe: .success(true))
    let settings = vercelSettings(store)
    await settings.refreshKey()
    await store.configureRemoveFailure(.osStatus(errSecInteractionNotAllowed))
    let commits = CommitCounter()

    let failure = await APIKeyEdit.remove.apply(to: settings, provider: .vercel) { commits.count += 1 }

    #expect(failure == "Could not remove the API key from Keychain. Try again.")
    #expect(commits.count == 0)
    #expect(settings.hasStoredKey)
  }

  @Test
  func enteredKeyDropsSurroundingWhitespace() {
    #expect(APIKeyEdit.enteredKey("  key\n") == "key")
    #expect(APIKeyEdit.enteredKey(" \n\t").isEmpty)
  }
}
