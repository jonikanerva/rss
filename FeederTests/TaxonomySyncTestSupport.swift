import Foundation
import Testing

@testable import Feeder

/// iCloud key-value storage in memory. A test delivers a value of another
/// device with `deliver(_:)`. With `refusesWrites`, a write keeps the old
/// value, as a write over the quota does.
@MainActor
final class FakeTaxonomyCloudStore: TaxonomyCloudStore {
  private(set) var values: [String: Data] = [:]
  /// Every write attempt, also a refused one.
  private(set) var writes: [Data] = []
  var refusesWrites = false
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
    writes.append(data)
    if !refusesWrites { values[key] = data }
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

/// Counts the classification restarts that a received taxonomy asks for.
@MainActor
final class RestartRecorder {
  private(set) var count = 0
  func restart(_: DataWriter) { count += 1 }
}

enum TaxonomySyncFixtures {
  static let fallback = TaxonomyValue.Fallback(description: DataWriter.fallbackSeedDescription)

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
    _ label: String, name: String, folder: String?, sortOrder: Int = 0
  ) -> TaxonomyValue.Category {
    TaxonomyValue.Category(
      label: label, displayName: name, description: "\(name) articles", sortOrder: sortOrder, folderLabel: folder)
  }

  /// The encoded `value` with a non-empty `keywords` list in each category and
  /// in the fallback: a value that holds a field that `TaxonomyValue` does not
  /// declare.
  static func encodedWithKeywords(_ value: TaxonomyValue) throws -> Data {
    var object = try #require(try JSONSerialization.jsonObject(with: value.encoded()) as? [String: Any])
    let categories = try #require(object["categories"] as? [[String: Any]])
    object["categories"] = categories.map { $0.merging(["keywords": ["swift", "ios"]]) { _, new in new } }
    var fallback = try #require(object["fallback"] as? [String: Any])
    fallback["keywords"] = ["misc"]
    object["fallback"] = fallback
    return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
  }
}
