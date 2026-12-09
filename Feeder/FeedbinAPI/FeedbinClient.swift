import Foundation
import OSLog
import os.signpost

// MARK: - Shared format styles (Sendable ISO8601 format styles, cached at module scope)

nonisolated private let iso8601WithFractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
nonisolated private let iso8601WithoutFractional = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

// MARK: - Pure helpers (nonisolated, testable)

/// Create a JSONDecoder configured for Feedbin API responses.
/// Uses `convertFromSnakeCase` keys and ISO 8601 dates (with optional fractional seconds).
nonisolated func makeFeedbinDecoder() -> JSONDecoder {
  let decoder = JSONDecoder()
  decoder.keyDecodingStrategy = .convertFromSnakeCase
  decoder.dateDecodingStrategy = .custom { decoder in
    let container = try decoder.singleValueContainer()
    let string = try container.decode(String.self)
    if let date = try? iso8601WithFractional.parse(string) { return date }
    if let date = try? iso8601WithoutFractional.parse(string) { return date }
    throw DecodingError.dataCorruptedError(
      in: container, debugDescription: "Cannot decode date: \(string)")
  }
  return decoder
}

/// Check if a Link header indicates a next page exists.
nonisolated func hasNextPageInLinkHeader(_ headerValue: String?) -> Bool {
  guard let header = headerValue else { return false }
  return header.contains("rel=\"next\"")
}

/// Format a Date for the Feedbin API (ISO 8601 with fractional seconds).
nonisolated func formatDateForFeedbin(_ date: Date) -> String {
  iso8601WithFractional.format(date)
}

/// Map an HTTP status code to a FeedbinError, or nil if success.
nonisolated func mapHTTPStatus(_ statusCode: Int) -> FeedbinError? {
  switch statusCode {
  case 200...299: nil
  case 401: .unauthorized
  case 403: .forbidden
  case 404: .notFound
  case 429: .rateLimited
  default: .httpError(statusCode: statusCode)
  }
}

/// Feedbin API v2 client using HTTP Basic auth and async/await.
/// Reference: https://github.com/feedbin/feedbin-api
actor FeedbinClient {
  typealias Send = @Sendable (URLRequest) async throws -> (Data, URLResponse)

  private static let logger = Logger(subsystem: "com.calmdonut.feeder", category: "FeedbinClient")
  // swift-format-ignore: NeverForceUnwrap
  private let baseURL = URL(string: "https://api.feedbin.com/v2/")!
  private let session: URLSession
  private let send: Send
  private let authorization: String
  private let decoder: JSONDecoder

  nonisolated var sessionConfiguration: URLSessionConfiguration { session.configuration }

  init(username: String, password: String, send: Send? = nil) {
    // Responses to authenticated requests must stay off disk. Keep the session
    // ephemeral.
    let session = URLSession(configuration: .ephemeral)
    self.session = session
    self.send = send ?? { try await session.data(for: $0) }
    self.authorization = "Basic \(Data("\(username):\(password)".utf8).base64EncodedString())"
    self.decoder = makeFeedbinDecoder()
  }

  deinit {
    session.finishTasksAndInvalidate()
  }

  // MARK: - Authentication

  /// Verify credentials. Returns true if valid.
  func verifyCredentials() async throws -> Bool {
    let (_, response) = try await send(apiRequest(path: "authentication.json"))
    guard let http = response as? HTTPURLResponse else { return false }
    return http.statusCode == 200
  }

  // MARK: - Subscriptions

  /// Fetch all subscriptions (feeds the user is subscribed to).
  func fetchSubscriptions() async throws -> [FeedbinSubscription] {
    let (data, response) = try await send(apiRequest(path: "subscriptions.json"))
    try checkResponse(response)
    return try decoder.decode([FeedbinSubscription].self, from: data)
  }

  // MARK: - Unread Entry IDs

  /// Fetch all unread entry IDs. Returns a lightweight array of Ints.
  /// GET /v2/unread_entries.json
  func fetchUnreadEntryIDs() async throws -> [Int] {
    let (data, response) = try await send(apiRequest(path: "unread_entries.json"))
    try checkResponse(response)
    let ids = try decoder.decode([Int].self, from: data)
    FeedbinClient.logger.info("Fetched \(ids.count) unread entry IDs")
    return ids
  }

  /// Mark entries as read on Feedbin by removing them from the unread list.
  /// DELETE /v2/unread_entries.json — max 1000 IDs per request. Returns the
  /// IDs that Feedbin reports as marked read.
  func deleteUnreadEntries(_ ids: [Int]) async throws -> [Int] {
    let applied = try await sendUnreadEntries(ids, method: "DELETE")
    FeedbinClient.logger.info("Pushed \(ids.count) read entries to Feedbin, applied \(applied.count)")
    return applied
  }

  /// Mark entries as unread on Feedbin by adding them to the unread list.
  /// POST /v2/unread_entries.json — max 1000 IDs per request. Returns the IDs
  /// that Feedbin reports as marked unread: Feedbin leaves out an entry of a
  /// feed that the account no longer reaches.
  func createUnreadEntries(_ ids: [Int]) async throws -> [Int] {
    let applied = try await sendUnreadEntries(ids, method: "POST")
    FeedbinClient.logger.info("Pushed \(ids.count) unread entries to Feedbin, applied \(applied.count)")
    return applied
  }

  /// Feedbin answers a batch with HTTP 200 and the IDs of that batch that it
  /// applied. Any other answer throws, so the caller keeps the IDs of that
  /// batch and of each later batch queued. A failure after an answered batch
  /// throws `PartialReadStatePush`, so the caller can act on the answered IDs.
  private func sendUnreadEntries(_ ids: [Int], method: String) async throws -> [Int] {
    guard !ids.isEmpty else { return [] }
    var request = try apiRequest(path: "unread_entries.json")
    request.httpMethod = method
    request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
    let batches = stride(from: 0, to: ids.count, by: 1000).map {
      Array(ids[$0..<min($0 + 1000, ids.count)])
    }
    var applied: [Int] = []
    var answered: [Int] = []
    for batch in batches {
      do {
        request.httpBody = try JSONSerialization.data(withJSONObject: ["unread_entries": batch])
        let (data, response) = try await send(request)
        try checkResponse(response)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
          throw FeedbinError.httpError(statusCode: http.statusCode)
        }
        let batchApplied = try decoder.decode([Int].self, from: data)
        guard Set(batchApplied).isSubset(of: batch) else { throw FeedbinError.invalidResponse }
        applied += batchApplied
        answered += batch
      } catch {
        guard !answered.isEmpty else { throw error }
        throw PartialReadStatePush(appliedIDs: applied, answeredIDs: answered, cause: error)
      }
    }
    return applied
  }

  // MARK: - Entries

  /// Fetch entries with optional `since` date for incremental sync.
  /// Returns entries and whether there are more pages.
  func fetchEntries(since: Date? = nil, page: Int = 1, perPage: Int = 100) async throws -> FeedbinEntriesPage {
    let signpost = perfSignposter.beginInterval(PerformanceSignpostName.netFetchPage)
    defer { perfSignposter.endInterval(PerformanceSignpostName.netFetchPage, signpost) }
    var queryItems = [
      URLQueryItem(name: "page", value: "\(page)"),
      URLQueryItem(name: "per_page", value: "\(perPage)"),
    ]
    if let since {
      queryItems.append(URLQueryItem(name: "since", value: formatDate(since)))
    }

    let (data, response) = try await send(apiRequest(path: "entries.json", queryItems: queryItems))
    try checkResponse(response)
    let entries = try decoder.decode([FeedbinEntry].self, from: data)

    let hasNextPage = parseLinkHeader(response)
    let totalCount = parseRecordCount(response)

    return FeedbinEntriesPage(entries: entries, hasNextPage: hasNextPage, totalCount: totalCount)
  }

  /// Fetch all entries page by page as an async sequence. Each page includes
  /// the entries, the pagination state, and the total record count from
  /// `X-Feedbin-Record-Count`. The request for a page starts only when the
  /// consumer asks for that page, so at most one fetched page waits for the
  /// consumer and no page is dropped.
  nonisolated func fetchAllEntryPages(since: Date? = nil) -> AsyncThrowingStream<FeedbinEntriesPage, Error> {
    let cursor = EntryPageCursor(client: self, since: since)
    return AsyncThrowingStream { try await cursor.next() }
  }

  // MARK: - Icons

  /// Fetch all favicon icons for the user's subscriptions.
  /// GET /v2/icons.json
  func fetchIcons() async throws -> [FeedbinIcon] {
    let (data, response) = try await send(apiRequest(path: "icons.json"))
    try checkResponse(response)
    return try decoder.decode([FeedbinIcon].self, from: data)
  }

  // MARK: - Extracted Content

  /// `extractedContentURL` is the entry's `extracted_content_url`. A null or
  /// empty `content` throws `.noContent`, and a send error after cancellation
  /// throws `.cancelled`.
  func fetchExtractedContent(from extractedContentURL: String) async throws(ExtractedContentFailure) -> String {
    guard let url = URL(string: extractedContentURL) else { throw .transport(.badURL) }
    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await send(URLRequest(url: url))
    } catch {
      throw ExtractedContentFailure(sendError: error, isCancelled: Task.isCancelled)
    }
    guard let http = response as? HTTPURLResponse else { throw .undecodable }
    guard http.statusCode == 200 else { throw .http(status: http.statusCode) }
    guard let extracted = try? decoder.decode(FeedbinExtractedContent.self, from: data) else {
      throw .undecodable
    }
    guard let content = extracted.content, !content.isEmpty else { throw .noContent }
    return content
  }

  // MARK: - Helpers

  /// Only this builder adds the Feedbin credentials. The builder takes a path
  /// relative to `baseURL`, never a URL, so no request to another host can carry
  /// the credentials.
  private func apiRequest(path: String, queryItems: [URLQueryItem]? = nil) throws(FeedbinError) -> URLRequest {
    var components = URLComponents(url: baseURL.appending(path: path), resolvingAgainstBaseURL: false)
    components?.queryItems = queryItems
    guard let url = components?.url else { throw .invalidResponse }
    var request = URLRequest(url: url)
    request.setValue(authorization, forHTTPHeaderField: "Authorization")
    return request
  }

  private func checkResponse(_ response: URLResponse) throws {
    guard let http = response as? HTTPURLResponse else {
      throw FeedbinError.invalidResponse
    }
    if let error = mapHTTPStatus(http.statusCode) {
      throw error
    }
  }

  private func parseRecordCount(_ response: URLResponse) -> Int? {
    guard
      let http = response as? HTTPURLResponse,
      let value = http.value(forHTTPHeaderField: "X-Feedbin-Record-Count"),
      let count = Int(value)
    else { return nil }
    return count
  }

  private func parseLinkHeader(_ response: URLResponse) -> Bool {
    guard let http = response as? HTTPURLResponse else { return false }
    let linkHeader =
      http.value(forHTTPHeaderField: "Links")
      ?? http.value(forHTTPHeaderField: "Link")
    return hasNextPageInLinkHeader(linkHeader)
  }

  private func formatDate(_ date: Date) -> String {
    formatDateForFeedbin(date)
  }
}

// MARK: - Errors

nonisolated enum FeedbinError: Error, LocalizedError {
  case invalidResponse
  case unauthorized
  case forbidden
  case notFound
  case rateLimited
  case httpError(statusCode: Int)

  var errorDescription: String? {
    switch self {
    case .invalidResponse: "Invalid response from Feedbin"
    case .unauthorized: "Invalid Feedbin credentials"
    case .forbidden: "Access forbidden"
    case .notFound: "Resource not found"
    case .rateLimited: "Rate limited by Feedbin"
    case .httpError(let code): "HTTP error \(code)"
    }
  }
}

/// A read-state push of more than one batch failed after Feedbin answered at
/// least one batch. `appliedIDs` lists the IDs that Feedbin applied.
/// `answeredIDs` lists every ID of the answered batches; Feedbin left out each
/// answered ID that is not in `appliedIDs`.
nonisolated struct PartialReadStatePush: Error, LocalizedError {
  let appliedIDs: [Int]
  let answeredIDs: [Int]
  let cause: any Error

  var errorDescription: String? { cause.localizedDescription }
}

nonisolated enum ExtractedContentFailure: Error, Sendable, Equatable {
  case http(status: Int)
  case undecodable
  case noContent
  case transport(URLError.Code)
  case cancelled

  init(sendError: any Error, isCancelled: Bool) {
    if isCancelled || sendError is CancellationError {
      self = .cancelled
    } else if let urlError = sendError as? URLError {
      self = urlError.code == .cancelled ? .cancelled : .transport(urlError.code)
    } else {
      self = .transport(.unknown)
    }
  }
}

// MARK: - Entry page cursor

/// The paging state of one `fetchAllEntryPages(since:)` sequence. The stream
/// has one consumer, so `next()` never runs twice at once.
private actor EntryPageCursor {
  private let client: FeedbinClient
  private let since: Date?
  /// `nil` after the last page or after a failure.
  private var nextPage: Int? = 1

  init(client: FeedbinClient, since: Date?) {
    self.client = client
    self.since = since
  }

  func next() async throws -> FeedbinEntriesPage? {
    guard let page = nextPage else { return nil }
    nextPage = nil
    let result = try await client.fetchEntries(since: since, page: page)
    if result.hasNextPage && !result.entries.isEmpty { nextPage = page + 1 }
    return result
  }
}
