import Foundation
import Security

nonisolated protocol ClassificationKeyStore: Sendable {
  /// Follows the contract of `KeychainHelper.exists(key:)`.
  func exists(provider: ClassificationProviderKind) async throws(KeychainError) -> Bool
  /// Must not stop for cancellation: a save calls it after its delete completes.
  func add(_ value: String, provider: ClassificationProviderKind) async throws
  func remove(provider: ClassificationProviderKind) async throws
}

actor KeychainClassificationKeyStore {
  func exists(provider: ClassificationProviderKind) throws(KeychainError) -> Bool {
    guard !Task.isCancelled, let key = provider.keychainKey else { return false }
    return try KeychainHelper.exists(key: key)
  }

  func add(_ value: String, provider: ClassificationProviderKind) throws {
    guard let key = provider.keychainKey else { return }
    // Security calls block and cannot be cancelled after entry; keep them on this actor.
    try KeychainHelper.add(key: key, value: value)
  }

  func remove(provider: ClassificationProviderKind) throws {
    try Task.checkCancellation()
    guard let key = provider.keychainKey else { return }
    try KeychainHelper.delete(key: key)
  }
}

extension KeychainClassificationKeyStore: ClassificationKeyStore {}

actor MemoryClassificationKeyStore {
  private var values: [ClassificationProviderKind: String]
  private var failure: KeychainError?
  private var probe: Result<Bool, KeychainError>?

  init(values: [ClassificationProviderKind: String] = [:]) { self.values = values }

  /// Applies to `add` and `remove`.
  func configureFailure(_ failure: KeychainError?) { self.failure = failure }
  /// Nil answers from the stored values.
  func configureProbe(_ result: Result<Bool, KeychainError>?) { probe = result }

  func load(provider: ClassificationProviderKind) -> String? { values[provider] }

  func exists(provider: ClassificationProviderKind) throws(KeychainError) -> Bool {
    guard let probe else { return values[provider] != nil }
    return try probe.get()
  }

  func add(_ value: String, provider: ClassificationProviderKind) throws {
    if let failure { throw failure }
    guard values[provider] == nil else { throw KeychainError.osStatus(errSecDuplicateItem) }
    values[provider] = value
  }

  func remove(provider: ClassificationProviderKind) throws {
    try Task.checkCancellation()
    if let failure { throw failure }
    values[provider] = nil
  }
}

extension MemoryClassificationKeyStore: ClassificationKeyStore {}

@Observable
final class ClassificationSettingsModel {
  enum KeyState { case loading, missing, saved }

  private(set) var provider: ClassificationProviderKind
  private(set) var keyState: KeyState
  private(set) var keyRevision = 0
  private(set) var vercelModel: VercelDecisionModel
  private(set) var vercelConcurrency: Int
  let isInert: Bool
  private let store: any ClassificationKeyStore

  /// The range as `Double`: the Mac stepper with a field takes no integer.
  static let vercelConcurrencyBounds =
    Double(VercelClassificationProvider.concurrencyRange.lowerBound)...Double(VercelClassificationProvider.concurrencyRange.upperBound)
  static let vercelConcurrencyNote =
    "The number of articles that Feeder sends at the same time. A change applies the next time categorizing starts."

  var hasStoredKey: Bool { keyState == .saved }
  var isLoadingKey: Bool { keyState == .loading }

  init(
    provider: ClassificationProviderKind? = nil,
    store: (any ClassificationKeyStore)? = nil,
    isInert: Bool = HeadlessMode.isEnabled,
    vercelModel: VercelDecisionModel? = nil
  ) {
    self.isInert = isInert
    let selected = provider ?? (isInert ? .appleFM : .current)
    self.provider = selected
    self.store = store ?? (isInert ? MemoryClassificationKeyStore() : KeychainClassificationKeyStore())
    self.vercelModel = vercelModel ?? (isInert ? .default : .current())
    vercelConcurrency = isInert ? VercelClassificationProvider.defaultConcurrency : VercelClassificationProvider.storedConcurrency()
    keyState = selected == .appleFM ? .missing : .loading
  }

  /// Returns false, and changes nothing, for the provider that is already selected.
  func select(_ provider: ClassificationProviderKind) -> Bool {
    guard provider != self.provider else { return false }
    self.provider = provider
    keyRevision &+= 1
    if !isInert { ClassificationProviderKind.persist(provider) }
    keyState = provider == .appleFM ? .missing : .loading
    return true
  }

  /// Returns false, and changes nothing, for the model that is already selected.
  func selectVercelModel(_ model: VercelDecisionModel) -> Bool {
    guard model != vercelModel else { return false }
    vercelModel = model
    if !isInert { VercelDecisionModel.persist(model) }
    return true
  }

  /// Clamps to the allowed range, because the Mac field accepts any typed
  /// number, also NaN. The next drain reads the stored value, so the caller
  /// does not restart classification.
  func setVercelConcurrency(_ value: Double) {
    let bounds = Self.vercelConcurrencyBounds
    vercelConcurrency = Int(Double.minimum(Double.maximum(value, bounds.lowerBound), bounds.upperBound))
    if !isInert { VercelClassificationProvider.persistConcurrency(vercelConcurrency) }
  }

  func refreshKey() async {
    let selected = provider
    let revision = keyRevision
    let state: KeyState
    if selected == .appleFM {
      state = .missing
    } else {
      // A failed probe is not a missing key: "Edit" and Retry stay available.
      let exists = (try? await store.exists(provider: selected)) ?? true
      state = exists ? .saved : .missing
    }
    guard !Task.isCancelled, provider == selected, keyRevision == revision else { return }
    keyState = state
  }

  /// Must delete before the add: an update keeps the access list of the old
  /// item. When the delete completes and the add fails, no key is saved.
  func save(_ key: String, for provider: ClassificationProviderKind) async throws {
    try await store.remove(provider: provider)
    do {
      try await store.add(key, provider: provider)
    } catch {
      commitKeyChange(.missing, for: provider)
      throw error
    }
    commitKeyChange(.saved, for: provider)
  }

  func removeKey(for provider: ClassificationProviderKind) async throws {
    try await store.remove(provider: provider)
    commitKeyChange(.missing, for: provider)
  }

  private func commitKeyChange(_ state: KeyState, for provider: ClassificationProviderKind) {
    if self.provider == provider { keyState = state }
    keyRevision &+= 1
  }
}
