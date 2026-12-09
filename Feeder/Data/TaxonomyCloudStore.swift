import Foundation

/// Why iCloud key-value storage changed a value of the app.
nonisolated enum TaxonomyCloudChangeReason: Sendable, Equatable {
  case server
  case initialSync
  case quotaViolation
  case accountChange
  case unknown
}

/// One external change notification of iCloud key-value storage, without the
/// non-`Sendable` notification.
nonisolated struct TaxonomyCloudChange: Sendable, Equatable {
  let reason: TaxonomyCloudChangeReason
  /// `nil` when the notification names no key. Apple makes the list optional.
  let changedKeys: [String]?

  init(reason: TaxonomyCloudChangeReason, changedKeys: [String]?) {
    self.reason = reason
    self.changedKeys = changedKeys
  }

  init(userInfo: [AnyHashable: Any]?) {
    let reason: TaxonomyCloudChangeReason =
      switch userInfo?[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int {
      case NSUbiquitousKeyValueStoreServerChange: .server
      case NSUbiquitousKeyValueStoreInitialSyncChange: .initialSync
      case NSUbiquitousKeyValueStoreQuotaViolationChange: .quotaViolation
      case NSUbiquitousKeyValueStoreAccountChange: .accountChange
      default: .unknown
      }
    self.init(reason: reason, changedKeys: userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String])
  }

  /// True when the value of `key` can differ after this change.
  func mayChange(key: String) -> Bool {
    reason != .quotaViolation && (changedKeys?.contains(key) ?? true)
  }
}

/// iCloud key-value storage behind a seam. Only `KeyValueTaxonomyCloudStore.live()`
/// touches `NSUbiquitousKeyValueStore`; a test, a preview, and the headless
/// host never call it (`TaxonomySync.make(environment:)`).
@MainActor
protocol TaxonomyCloudStore: AnyObject {
  /// Call before the first read: the stream observes from its creation.
  func externalChanges() -> AsyncStream<TaxonomyCloudChange>
  /// False when the store is not available, for example without the entitlement.
  func synchronize() -> Bool
  func data(forKey key: String) -> Data?
  func set(_ data: Data, forKey key: String)
}

/// The adapter over iCloud key-value storage. The backing closures and the
/// notification center are injected, so a test runs this adapter without the
/// real store.
@MainActor
final class KeyValueTaxonomyCloudStore: TaxonomyCloudStore {
  private let synchronizeStore: @MainActor () -> Bool
  private let readData: @MainActor (String) -> Data?
  private let writeData: @MainActor (Data, String) -> Void
  private let notificationCenter: NotificationCenter
  private let notificationObject: (any AnyObject & Sendable)?

  init(
    synchronize: @escaping @MainActor () -> Bool,
    data: @escaping @MainActor (String) -> Data?,
    set: @escaping @MainActor (Data, String) -> Void,
    notificationCenter: NotificationCenter,
    notificationObject: (any AnyObject & Sendable)?
  ) {
    self.synchronizeStore = synchronize
    self.readData = data
    self.writeData = set
    self.notificationCenter = notificationCenter
    self.notificationObject = notificationObject
  }

  /// The store type is not `Sendable`, so the live adapter observes the
  /// notification from any object. The app has one key-value store.
  static func live() -> KeyValueTaxonomyCloudStore {
    let store = NSUbiquitousKeyValueStore.default
    return KeyValueTaxonomyCloudStore(
      synchronize: { store.synchronize() },
      data: { store.data(forKey: $0) },
      set: { store.set($0, forKey: $1) },
      notificationCenter: .default,
      notificationObject: nil)
  }

  /// The stream ends its observation when its consumer stops.
  func externalChanges() -> AsyncStream<TaxonomyCloudChange> {
    let (stream, continuation) = AsyncStream.makeStream(of: TaxonomyCloudChange.self)
    let notifications = notificationCenter.notifications(
      named: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: notificationObject)
    let observation = Task {
      for await notification in notifications {
        continuation.yield(TaxonomyCloudChange(userInfo: notification.userInfo))
      }
      continuation.finish()
    }
    continuation.onTermination = { _ in observation.cancel() }
    return stream
  }

  func synchronize() -> Bool { synchronizeStore() }

  func data(forKey key: String) -> Data? { readData(key) }

  func set(_ data: Data, forKey key: String) { writeData(data, key) }
}
