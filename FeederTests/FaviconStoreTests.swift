import Foundation
import Testing

@testable import Feeder

#if os(macOS)
  import AppKit
#else
  import UIKit
#endif

// MARK: - FaviconStore

/// The store's contract: create one image per feed, dedupe in-flight ids,
/// negative-cache no-favicon feeds, and un-mark a batch on loader failure or
/// cancellation so a later load can retry. The loader is closure-injected, so every case
/// runs against a fake with no container and no network.
@MainActor
struct FaviconStoreTests {
  private struct PNGRenderFailure: Error {}

  /// A 1×1 PNG payload rendered in-process — a decodable favicon stand-in
  /// with no fixture file.
  private static func tinyPNG() throws -> Data {
    #if os(macOS)
      let image = NSImage(size: NSSize(width: 1, height: 1))
      image.lockFocus()
      NSColor.systemBlue.setFill()
      NSRect(x: 0, y: 0, width: 1, height: 1).fill()
      image.unlockFocus()
      guard let tiff = image.tiffRepresentation,
        let rep = NSBitmapImageRep(data: tiff),
        let png = rep.representation(using: .png, properties: [:])
      else { throw PNGRenderFailure() }
      return png
    #else
      let renderer = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1))
      let png = renderer.pngData { context in
        UIColor.systemBlue.setFill()
        context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
      }
      guard !png.isEmpty else { throw PNGRenderFailure() }
      return png
    #endif
  }

  @Test
  func loadsAndCachesDecodedImages() async throws {
    let store = FaviconStore()
    let png = try Self.tinyPNG()
    var loadedRequests: [Set<Int>] = []
    await store.ensureLoaded(feedIDs: [1, 2]) { ids in
      loadedRequests.append(ids)
      return [1: png, 2: png]
    }
    #expect(loadedRequests == [[1, 2]])
    #expect(store.image(for: 1) != nil)
    #expect(store.image(for: 2) != nil)
    #expect(store.image(for: nil) == nil)
  }

  @Test
  func attemptedIDsAreNeverHandedToTheLoaderAgain() async throws {
    let store = FaviconStore()
    let png = try Self.tinyPNG()
    var loaderCalls = 0
    await store.ensureLoaded(feedIDs: [1]) { _ in
      loaderCalls += 1
      return [1: png]
    }
    await store.ensureLoaded(feedIDs: [1]) { _ in
      loaderCalls += 1
      return [:]
    }
    #expect(loaderCalls == 1)
  }

  @Test
  func noFaviconFeedsAreNegativeCached() async {
    // A feed the loader returned no data for keeps rendering the initials
    // fallback AND is never refetched; only genuinely new ids reach the
    // loader on the next warm.
    let store = FaviconStore()
    var requested: [Set<Int>] = []
    await store.ensureLoaded(feedIDs: [7]) { ids in
      requested.append(ids)
      return [:]
    }
    await store.ensureLoaded(feedIDs: [7, 8]) { ids in
      requested.append(ids)
      return [:]
    }
    #expect(store.image(for: 7) == nil)
    #expect(requested == [[7], [8]])
  }

  @Test
  func loaderThrowUnmarksTheBatchForRetry() async throws {
    // A store error (or a cancelled reload) is not "this feed has no
    // favicon" — the batch is un-marked so the next reload retries it.
    struct LoaderFailure: Error {}
    let store = FaviconStore()
    let png = try Self.tinyPNG()
    var loaderCalls = 0
    let isLoaded = await store.ensureLoaded(feedIDs: [3]) { _ in
      loaderCalls += 1
      throw LoaderFailure()
    }
    #expect(!isLoaded)
    #expect(store.image(for: 3) == nil)
    await store.ensureLoaded(feedIDs: [3]) { _ in
      loaderCalls += 1
      return [3: png]
    }
    #expect(loaderCalls == 2)
    #expect(store.image(for: 3) != nil)
  }

  /// The user leaves the list while the read runs.
  @Test
  func cancelledLoadCachesNothingAndALaterLoadRetries() async throws {
    let store = FaviconStore()
    let png = try Self.tinyPNG()
    let (started, startedContinuation) = AsyncStream<Void>.makeStream()
    let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
    let warm = Task {
      await store.ensureLoaded(feedIDs: [4]) { _ in
        startedContinuation.yield()
        for await _ in release { break }
        return [4: png]
      }
    }
    for await _ in started { break }
    warm.cancel()
    releaseContinuation.yield()
    #expect(await warm.value == false)
    #expect(store.image(for: 4) == nil)

    var requested: [Set<Int>] = []
    await store.ensureLoaded(feedIDs: [4]) { ids in
      requested.append(ids)
      return [4: png]
    }
    #expect(requested == [[4]])
    #expect(store.image(for: 4) != nil)
  }

  @Test
  func alreadyCancelledLoadMakesNoRead() async throws {
    let store = FaviconStore()
    let png = try Self.tinyPNG()
    var requested: [Set<Int>] = []
    let isLoaded = await Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return await store.ensureLoaded(feedIDs: [5]) { ids in
        requested.append(ids)
        return [5: png]
      }
    }.value
    #expect(!isLoaded)
    #expect(requested.isEmpty)

    await store.ensureLoaded(feedIDs: [5]) { ids in
      requested.append(ids)
      return [:]
    }
    await Task {
      withUnsafeCurrentTask { $0?.cancel() }
      await store.reloadMissing { ids in
        requested.append(ids)
        return [5: png]
      }
    }.value
    #expect(requested == [[5]])

    await store.reloadMissing { ids in
      requested.append(ids)
      return [5: png]
    }
    #expect(requested == [[5], [5]])
    #expect(store.image(for: 5) != nil)
  }

  @Test
  func undecodableDataStaysNegativeCached() async {
    // Junk bytes decode to no image; the id still counts as attempted so the
    // store does not hammer the reader with a re-decode per reload.
    let store = FaviconStore()
    var loaderCalls = 0
    await store.ensureLoaded(feedIDs: [9]) { _ in
      loaderCalls += 1
      return [9: Data([0x00])]
    }
    await store.ensureLoaded(feedIDs: [9]) { _ in
      loaderCalls += 1
      return [:]
    }
    #expect(loaderCalls == 1)
    #expect(store.image(for: 9) == nil)
  }

  /// The sync writes the icons after the entries, so a list can miss an icon
  /// that arrives later. An icon write reloads only the misses.
  @Test
  func reloadMissingLoadsOnlyTheMissedFeeds() async throws {
    let store = FaviconStore()
    let png = try Self.tinyPNG()
    await store.ensureLoaded(feedIDs: [1, 2]) { _ in [1: png] }
    #expect(store.image(for: 2) == nil)

    var reloadRequests: [Set<Int>] = []
    await store.reloadMissing { ids in
      reloadRequests.append(ids)
      return [2: png]
    }
    await store.reloadMissing { ids in
      reloadRequests.append(ids)
      return [:]
    }

    #expect(reloadRequests == [[2]])
    #expect(store.image(for: 2) != nil)
  }
}
