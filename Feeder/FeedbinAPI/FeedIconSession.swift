import Foundation
import OSLog

// MARK: - Feed icon session

/// Downloads the feed icons that Feedbin lists (`STACK.md § 8`): an ephemeral
/// session with no cookies, no credentials, and no response cache. The short
/// timeouts keep one slow or dead icon host from holding a download slot for
/// long. An icon loads under the image rule of `ArticleResourcePolicy`, and
/// `allows(_:)` must pass for the request URL and for each redirect target.
nonisolated final class FeedIconSession: Sendable {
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

  /// Call it when no more downloads follow.
  func invalidate() {
    session.finishTasksAndInvalidate()
  }

  /// An icon URL must use https and carry no user and no password, so an icon
  /// request never sends credentials to the icon host.
  static func allows(_ url: URL) -> Bool {
    guard url.scheme?.lowercased() == "https",
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    else { return false }
    return components.user == nil && components.password == nil
  }

  /// The icon data, or `nil` when the policy blocks the URL, the download
  /// fails, the status is not a success, or the body is empty. A blocked URL
  /// sends no request. A cancelled download also returns `nil`.
  func iconData(from source: URL) async -> Data? {
    guard let url = ArticleResourcePolicy.imageURL(source.absoluteString), Self.allows(url) else { return nil }
    do {
      let (data, response) = try await session.data(for: URLRequest(url: url), delegate: FeedIconRedirectGuard())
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

/// Refuses a redirect to a URL that `FeedIconSession.allows(_:)` rejects. The
/// load then ends with the redirect response, which is not a success.
nonisolated final class FeedIconRedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
  // The completion-handler requirement: the `async` form of this requirement
  // crashes the Swift 6.4 compiler in its Objective-C thunk.
  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    guard let url = request.url, FeedIconSession.allows(url) else { return completionHandler(nil) }
    completionHandler(request)
  }
}
