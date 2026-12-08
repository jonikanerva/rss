import Foundation
import OSLog

// MARK: - Feed icon session

/// Downloads the feed icons that Feedbin lists (`STACK.md § 8`): an ephemeral
/// session with no cookies, no credentials, and no response cache. The short
/// timeouts keep one slow or dead icon host from holding a download slot for
/// long.
nonisolated final class FeedIconSession: Sendable {
  /// One session for all icon downloads, so the requests share open
  /// connections.
  static let shared = FeedIconSession()

  /// The longest wait for the next byte of one response.
  static let requestTimeout: TimeInterval = 10
  /// The longest time for one complete download.
  static let resourceTimeout: TimeInterval = 15

  private static let logger = Logger(subsystem: "com.calmdonut.feeder", category: "FeedIconSession")
  private let session: URLSession

  var configuration: URLSessionConfiguration { session.configuration }

  /// `protocolClasses` lets a test serve every request from memory.
  init(protocolClasses: [AnyClass] = []) {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.httpCookieAcceptPolicy = .never
    configuration.urlCredentialStorage = nil
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.timeoutIntervalForRequest = Self.requestTimeout
    configuration.timeoutIntervalForResource = Self.resourceTimeout
    configuration.protocolClasses = protocolClasses + (configuration.protocolClasses ?? [])
    session = URLSession(configuration: configuration)
  }

  deinit {
    session.finishTasksAndInvalidate()
  }

  /// The icon data, or `nil` when the download fails, the status is not a
  /// success, or the body is empty. A cancelled download also returns `nil`.
  func iconData(from url: URL) async -> Data? {
    do {
      let (data, response) = try await session.data(for: URLRequest(url: url))
      guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), !data.isEmpty
      else {
        Self.logger.debug("Feed icon not loaded: \(url.absoluteString, privacy: .private)")
        return nil
      }
      return data
    } catch {
      Self.logger.debug(
        "Feed icon failed: \(url.absoluteString, privacy: .private): \(String(describing: error), privacy: .private)"
      )
      return nil
    }
  }
}
