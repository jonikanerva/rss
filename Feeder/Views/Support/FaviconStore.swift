import Observation
import SwiftUI
import os

#if os(macOS)
  import AppKit

  typealias PlatformImage = NSImage
#else
  import UIKit

  typealias PlatformImage = UIImage
#endif

// MARK: - Favicon Store

/// MainActor-owned favicon cache for the article list: one decoded
/// `PlatformImage` per feed.
///
/// MainActor, because the image type is not `Sendable` and every consumer is a
/// row render, so the render-path lookup is a plain dictionary read with no hop.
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
  private(set) var images: [Int: PlatformImage] = [:]
  /// In-flight dedupe and negative cache: ids already handed to a loader. A
  /// feed the loader returned no data for stays here, renders the initials
  /// fallback, and is refetched only by `reloadMissing(load:)`.
  private var attempted: Set<Int> = []

  /// Render-path lookup — a synchronous dictionary read, safe in `body`.
  func image(for feedbinFeedID: Int?) -> PlatformImage? {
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
        if let image = PlatformImage(data: data) { images[id] = image }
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
      if let image = PlatformImage(data: data) { images[id] = image }
    }
  }
}

// MARK: - Favicon refresh

/// Reloads the missing favicons of one store owner (a Mac window, or the
/// iPhone reading stack) after each icon write of the sync
/// (`SyncEngine.feedIconVersion`). It must stay a leaf `View`: reading the
/// counter in the owner's body would invalidate the whole owner.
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

// MARK: - Favicon View

/// The favicon slot: a pre-decoded image when `FaviconStore` has one, and the
/// feed-initial fallback in the same fixed box otherwise, so a cache miss
/// causes no layout shift. The decode happens once per feed in the store, never
/// here.
struct FaviconView: View {
  let image: PlatformImage?
  let fallbackLetter: String
  var fallbackFont: Font = .system(size: 12, weight: .bold)

  var body: some View {
    Group {
      if let image {
        platformImage(image)
          .resizable()
          .aspectRatio(contentMode: .fit)
          .clipShape(RoundedRectangle(cornerRadius: 4))
      } else {
        initialsIcon
      }
    }
  }

  private func platformImage(_ image: PlatformImage) -> Image {
    #if os(macOS)
      Image(nsImage: image)
    #else
      Image(uiImage: image)
    #endif
  }

  private var initialsIcon: some View {
    ZStack {
      RoundedRectangle(cornerRadius: 4)
        .fill(Color.secondary.opacity(0.2))
      Text(fallbackLetter)
        .font(fallbackFont)
        .foregroundStyle(.secondary)
    }
  }
}
