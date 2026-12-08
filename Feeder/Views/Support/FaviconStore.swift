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

/// The favicon cache of one owner: a Mac window, or the iPhone reading stack.
/// One image per feed, created from the store column outside `body`. No
/// eviction, no disk, no network. The sync writes the icons after the
/// entries, so `FaviconRefreshRouter` retries the misses after each icon write.
@MainActor
@Observable
final class FaviconStore {
  /// The favicon per `feedbinFeedID`. `body` reads via `image(for:)`.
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
  /// negative-cached. A throwing loader or a cancelled task un-marks the
  /// batch: a store error is not "this feed has no favicon". Returns `false`
  /// when the caller must keep the batch pending; an already-cancelled call
  /// returns `false` before it marks anything.
  @discardableResult
  func ensureLoaded(
    feedIDs: Set<Int>, load: (Set<Int>) async throws -> [Int: Data]
  ) async -> Bool {
    guard !Task.isCancelled else { return false }
    let missing = feedIDs.subtracting(attempted)
    guard !missing.isEmpty else { return true }
    attempted.formUnion(missing)
    let signpost = perfSignposter.beginInterval(PerformanceSignpostName.faviconLoad, id: perfSignposter.makeSignpostID())
    defer { perfSignposter.endInterval(PerformanceSignpostName.faviconLoad, signpost) }
    guard let faviconData = try? await load(missing), !Task.isCancelled else {
      attempted.subtract(missing)
      return false
    }
    cacheImages(from: faviconData)
    return true
  }

  /// Load again each attempted feed that has no image, after the sync writes
  /// new feed icons. A feed with no data stays attempted, and a throwing
  /// loader changes nothing, so the next icon write retries.
  func reloadMissing(load: (Set<Int>) async throws -> [Int: Data]) async {
    guard !Task.isCancelled else { return }
    let missing = attempted.subtracting(images.keys)
    guard !missing.isEmpty else { return }
    let signpost = perfSignposter.beginInterval(PerformanceSignpostName.faviconReload, id: perfSignposter.makeSignpostID())
    defer { perfSignposter.endInterval(PerformanceSignpostName.faviconReload, signpost) }
    guard let faviconData = try? await load(missing), !Task.isCancelled else { return }
    cacheImages(from: faviconData)
  }

  private func cacheImages(from faviconData: [Int: Data]) {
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

/// The favicon slot: the image of `FaviconStore` when it has one, and the
/// feed-initial fallback in the same fixed box otherwise, so a cache miss
/// causes no layout shift.
struct FaviconView: View {
  let image: PlatformImage?
  let fallbackLetter: String
  var fallbackLetterSize: CGFloat = 12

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
        .font(.system(size: fallbackLetterSize, weight: .bold))
        .foregroundStyle(.secondary)
    }
  }
}
