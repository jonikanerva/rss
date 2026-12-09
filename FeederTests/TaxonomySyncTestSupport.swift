import Foundation
import Synchronization

@testable import Feeder

/// iCloud key-value storage in memory. A test delivers a value of another
/// device with `deliver(_:)`.
@MainActor
final class FakeTaxonomyCloudStore: TaxonomyCloudStore {
  private(set) var values: [String: Data] = [:]
  private(set) var writes: [Data] = []
  private(set) var synchronizeCount = 0
  private var continuations: [AsyncStream<TaxonomyCloudChange>.Continuation] = []

  init(value: TaxonomyValue? = nil) throws {
    if let value { values[TaxonomySync.valueKey] = try value.encoded() }
  }

  func externalChanges() -> AsyncStream<TaxonomyCloudChange> {
    let (stream, continuation) = AsyncStream.makeStream(of: TaxonomyCloudChange.self)
    continuations.append(continuation)
    return stream
  }

  func synchronize() -> Bool {
    synchronizeCount += 1
    return true
  }

  func data(forKey key: String) -> Data? { values[key] }

  func set(_ data: Data, forKey key: String) {
    values[key] = data
    writes.append(data)
  }

  /// The newest written or delivered value, decoded.
  var storedValue: TaxonomyValue? {
    guard let data = values[TaxonomySync.valueKey] else { return nil }
    return try? TaxonomyValue.decode(data).get()
  }

  /// `changedKeys: nil` is a notice with no key list.
  func deliver(
    _ data: Data, reason: TaxonomyCloudChangeReason = .server, changedKeys: [String]? = [TaxonomySync.valueKey]
  ) {
    values[TaxonomySync.valueKey] = data
    notify(reason: reason, changedKeys: changedKeys)
  }

  func notify(reason: TaxonomyCloudChangeReason, changedKeys: [String]?) {
    for continuation in continuations {
      continuation.yield(TaxonomyCloudChange(reason: reason, changedKeys: changedKeys))
    }
  }
}

/// The sync ledger in memory, so no test writes the accountless defaults suite.
final class MemoryTaxonomySyncLedger: TaxonomySyncLedger {
  private let counts = Mutex<(edit: Int, published: Int)>((0, 0))

  init(edit: Int = 0, published: Int = 0) {
    counts.withLock { $0 = (edit, published) }
  }

  var editGeneration: Int { counts.withLock { $0.edit } }
  var publishedGeneration: Int { counts.withLock { $0.published } }

  func recordEdit() {
    counts.withLock { $0.edit += 1 }
  }

  func markPublished(through generation: Int) {
    counts.withLock { $0.published = max($0.published, generation) }
  }

  func markWriteRefused() {
    counts.withLock {
      guard $0.edit > 0, $0.published >= $0.edit else { return }
      $0.published = $0.edit - 1
    }
  }
}

/// Counts the classification restarts that a received taxonomy asks for.
@MainActor
final class RestartRecorder {
  private(set) var count = 0
  func restart(_: DataWriter) { count += 1 }
}

enum TaxonomySyncFixtures {
  static let fallback = TaxonomyValue.Fallback(
    description: DataWriter.fallbackSeedDescription, keywords: [])

  /// A taxonomy of another device: one folder with one category, and one root
  /// category.
  static func remoteValue(
    categories: [TaxonomyValue.Category]? = nil, folders: [TaxonomyValue.Folder]? = nil
  ) -> TaxonomyValue {
    TaxonomyValue(
      folders: folders ?? [TaxonomyValue.Folder(label: "remote_folder", displayName: "Remote Folder", sortOrder: 0)],
      categories: categories ?? [
        category("remote_news", name: "Remote News", folder: "remote_folder"),
        category("remote_root", name: "Remote Root", folder: nil, sortOrder: 0),
      ],
      fallback: fallback)
  }

  static func category(
    _ label: String, name: String, folder: String?, sortOrder: Int = 0, keywords: [String] = []
  ) -> TaxonomyValue.Category {
    TaxonomyValue.Category(
      label: label, displayName: name, description: "\(name) articles", keywords: keywords, sortOrder: sortOrder,
      folderLabel: folder)
  }
}
