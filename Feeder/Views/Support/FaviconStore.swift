import AppKit
import Observation
import SwiftUI
import os

// MARK: - Favicon Store

/// MainActor-owned favicon cache for the article list: one decoded `NSImage`
/// per feed.
///
/// MainActor, because `NSImage` is not `Sendable` and every consumer is a row
/// render, so the render-path lookup is a plain dictionary read with no hop.
/// The decode runs in `ensureLoaded` and `reloadMissing(load:)`, never in
/// `body` (`STACK.md § 7`).
///
/// No eviction, no disk, no network: the cache holds one small image per
/// subscription, lives for the app's lifetime, and takes its source of truth
/// from the store column that sync maintains. The sync writes the icons after
/// the entries, so `FaviconRefreshRouter` retries the misses after each icon
/// write.
@MainActor
@Observable
final class FaviconStore {
  /// Decoded favicon per `feedbinFeedID`. `body` reads via `image(for:)`.
  private(set) var images: [Int: NSImage] = [:]
  /// In-flight dedupe and negative cache: ids already handed to a loader. A
  /// feed the loader returned no data for stays here, renders the initials
  /// fallback, and is refetched only by `reloadMissing(load:)`.
  private var attempted: Set<Int> = []

  /// Render-path lookup — a synchronous dictionary read, safe in `body`.
  func image(for feedbinFeedID: Int?) -> NSImage? {
    guard let feedbinFeedID else { return nil }
    return images[feedbinFeedID]
  }

  /// Warm the cache for the given feeds. `load` receives only the
  /// not-yet-attempted ids, and an id missing from its result is
  /// negative-cached. A throwing loader un-marks the batch so a later reload
  /// retries: a store error is not "this feed has no favicon".
  func ensureLoaded(
    feedIDs: Set<Int>, load: (Set<Int>) async throws -> [Int: Data]
  ) async {
    let missing = feedIDs.subtracting(attempted)
    guard !missing.isEmpty else { return }
    attempted.formUnion(missing)
    do {
      let faviconData = try await load(missing)
      for (id, data) in faviconData {
        if let image = NSImage(data: data) { images[id] = image }
      }
    } catch {
      attempted.subtract(missing)
    }
  }

  /// Load again each attempted feed that has no image, after the sync writes
  /// new feed icons. A feed with no data stays attempted, and a throwing
  /// loader changes nothing, so the next icon write retries.
  func reloadMissing(load: (Set<Int>) async throws -> [Int: Data]) async {
    let missing = attempted.subtracting(images.keys)
    guard !missing.isEmpty else { return }
    let signpost = perfSignposter.beginInterval(PerformanceSignpostName.faviconReload)
    defer { perfSignposter.endInterval(PerformanceSignpostName.faviconReload, signpost) }
    guard let faviconData = try? await load(missing) else { return }
    for (id, data) in faviconData {
      if let image = NSImage(data: data) { images[id] = image }
    }
  }
}

// MARK: - Favicon refresh

/// Reloads the missing favicons of one window after each icon write of the
/// sync (`SyncEngine.feedIconVersion`). It must stay a leaf `View`: reading the
/// counter in the window body would invalidate the whole window.
struct FaviconRefreshRouter: View {
  @Environment(SyncEngine.self)
  private var syncEngine
  let faviconStore: FaviconStore
  let reader: DataReader

  var body: some View {
    Color.clear
      .frame(width: 0, height: 0)
      .accessibilityHidden(true)
      .task(id: syncEngine.feedIconVersion) {
        await faviconStore.reloadMissing { ids in
          try await reader.fetchFaviconData(feedbinFeedIDs: ids)
        }
      }
  }
}
