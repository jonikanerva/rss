import Foundation
import SwiftData

/// Fifth versioned schema for the Feeder persistent store, and the live one.
///
/// Every model is declared here in full, also an unchanged one: the
/// relationships must resolve to V5's types for the model graph to stay
/// internally consistent. Live code uses the unqualified typealiases in
/// `Feeder/Models/`, which point at the nested types here.
enum FeederSchemaV5: VersionedSchema {
  static var versionIdentifier: Schema.Version { Schema.Version(5, 0, 0) }

  static var models: [any PersistentModel.Type] {
    [
      Feed.self, Entry.self, Category.self, Folder.self, CategoryAssignmentRecord.self, CloudSyncState.self,
    ]
  }

  // MARK: - V5 models (live)

  @Model
  final class Feed {
    @Attribute(.unique)
    var feedbinSubscriptionID: Int
    var feedbinFeedID: Int
    var title: String
    var feedURL: String
    var siteURL: String
    var createdAt: Date
    var faviconURL: String?
    var faviconData: Data?

    @Relationship(deleteRule: .cascade)
    var entries: [Entry] = []

    init(
      feedbinSubscriptionID: Int,
      feedbinFeedID: Int,
      title: String,
      feedURL: String,
      siteURL: String,
      createdAt: Date
    ) {
      self.feedbinSubscriptionID = feedbinSubscriptionID
      self.feedbinFeedID = feedbinFeedID
      self.title = title
      self.feedURL = feedURL
      self.siteURL = siteURL
      self.createdAt = createdAt
    }
  }

  @Model
  final class Entry {
    @Attribute(.unique)
    var feedbinEntryID: Int
    var title: String?
    var author: String?
    var url: String
    var content: String?
    var summary: String?
    var extractedContent: String?
    var extractedContentURL: String?
    var publishedAt: Date
    var createdAt: Date
    var isRead: Bool = false
    var isClassified: Bool = false
    var plainText: String = ""
    var summaryPlainText: String = ""
    var articleBlocksData: Data?
    var formattedPublishedTime: String = ""
    var displayDomain: String?
    var primaryCategory: String = ""
    var primaryFolder: String = ""

    var feed: Feed?

    init(
      feedbinEntryID: Int,
      title: String?,
      author: String?,
      url: String,
      content: String?,
      summary: String?,
      extractedContentURL: String?,
      publishedAt: Date,
      createdAt: Date
    ) {
      self.feedbinEntryID = feedbinEntryID
      self.title = title
      self.author = author
      self.url = url
      self.content = content
      self.summary = summary
      self.extractedContentURL = extractedContentURL
      self.publishedAt = publishedAt
      self.createdAt = createdAt
    }
  }

  @Model
  final class Folder {
    @Attribute(.unique)
    var label: String
    var displayName: String
    var sortOrder: Int

    init(label: String, displayName: String, sortOrder: Int) {
      self.label = label
      self.displayName = displayName
      self.sortOrder = sortOrder
    }
  }

  @Model
  final class Category {
    @Attribute(.unique)
    var label: String
    var displayName: String
    var categoryDescription: String
    var sortOrder: Int
    var folderLabel: String?
    var isSystem: Bool

    init(
      label: String, displayName: String, categoryDescription: String,
      sortOrder: Int = 0, folderLabel: String? = nil, isSystem: Bool = false
    ) {
      self.label = label
      self.displayName = displayName
      self.categoryDescription = categoryDescription
      self.sortOrder = sortOrder
      self.folderLabel = folderLabel
      self.isSystem = isSystem
    }
  }

  /// The local copy of one category assignment record of the current zone
  /// generation. `entryID` is the Feedbin entry ID and the record name.
  @Model
  final class CategoryAssignmentRecord {
    @Attribute(.unique)
    var entryID: Int
    var publishedAt: Date
    var label: String
    /// The record waits for its first save to iCloud.
    var needsUpload: Bool = false
    /// The local taxonomy holds no category with `label`.
    var labelPending: Bool = false
    /// The record waits for its delete in iCloud. Such a row never applies to
    /// an entry.
    var needsDelete: Bool = false

    init(
      entryID: Int, publishedAt: Date, label: String, needsUpload: Bool = false, labelPending: Bool = false,
      needsDelete: Bool = false
    ) {
      self.entryID = entryID
      self.publishedAt = publishedAt
      self.label = label
      self.needsUpload = needsUpload
      self.labelPending = labelPending
      self.needsDelete = needsDelete
    }
  }

  /// The sync state of the category assignment records.
  @Model
  final class CloudSyncState {
    /// The same value in every instance, so the store holds at most one row:
    /// the save of a second instance replaces the stored row. Fetch the row
    /// before an insert: two inserts in one save make SwiftData log a fatal
    /// logic error.
    @Attribute(.unique)
    private(set) var singletonKey: Int = 0
    /// The serialized state of the cloud engine.
    var engineState: Data?
    var zoneGeneration: Int = 0
    /// The generations whose zone delete iCloud has not confirmed yet.
    var zonesToDelete: [Int] = []
    var currentZoneConfirmed: Bool = false

    init(engineState: Data? = nil, zoneGeneration: Int = 0, zonesToDelete: [Int] = [], currentZoneConfirmed: Bool = false) {
      self.engineState = engineState
      self.zoneGeneration = zoneGeneration
      self.zonesToDelete = zonesToDelete
      self.currentZoneConfirmed = currentZoneConfirmed
    }
  }
}
