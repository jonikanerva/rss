import Foundation
import OSLog

nonisolated struct VercelClassificationProvider: ClassificationProvider {
  private static let logger = Logger(subsystem: "com.calmdonut.feeder", category: "Vercel")
  let name = "Vercel AI Gateway"
  static let maximumRequestBytes = 24_000
  private static let requestTimeout: TimeInterval = 30
  let model: VercelDecisionModel
  private let apiKey: String
  private let send: @Sendable (URLRequest) async throws -> ClassificationHTTPResponse
  private let sleep: @Sendable (Duration) async throws -> Void
  private let now: @Sendable () -> Date

  init(
    apiKey: String,
    model: VercelDecisionModel = .default,
    send: @escaping @Sendable (URLRequest) async throws -> ClassificationHTTPResponse =
      CloudSession(requestTimeout: Self.requestTimeout).send,
    sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.apiKey = apiKey
    self.model = model
    self.send = send
    self.sleep = sleep
    self.now = now
  }

  var isAvailable: Bool { get async { !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }
  var supportedLanguageCodes: Set<String>? { get async { nil } }

  func validate(categories: [CategoryDefinition]) async throws {
    guard await isAvailable else { throw VercelClassificationError.needsKey }
    _ = try Self.requestBody(model: model, title: "", body: "", categories: categories)
  }

  func classify(
    title: String, body: String, url: String, categories: [CategoryDefinition]
  ) async throws -> ProviderClassificationResult {
    try await validate(categories: categories)
    try Task.checkCancellation()
    guard let endpoint = URL(string: "https://ai-gateway.vercel.sh/v1/evaluate") else {
      throw VercelClassificationError.invalidResponse
    }
    var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.requestTimeout)
    request.httpMethod = "POST"
    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try Self.requestBody(model: model, title: title, body: body, categories: categories)
    let response = try await CloudSession.sendWithRetry(
      request, provider: name, logger: Self.logger, send: send, sleep: sleep, now: now,
      httpFailure: { Self.makeHTTPError(statusCode: $0.statusCode, retryAfter: $0.retryAfter, body: $0.data, now: $1) },
      transportFailure: {
        $0 is CloudSession.NonHTTPResponse
          ? VercelClassificationError.invalidResponse : VercelClassificationError.network(($0 as? URLError)?.code)
      })
    return try Self.decode(response.data, categories: categories)
  }

  static func requestBody(
    model: VercelDecisionModel, title: String, body: String, categories: [CategoryDefinition]
  ) throws -> Data {
    let criteria = try makeCriteria(categories)
    let question = Question(
      type: "choice",
      instructions: "Choose the single best category for this article. Choose uncategorized when no category matches.",
      criteria: criteria)
    let encoder = JSONEncoder()
    func encode(_ title: String, _ body: String) throws -> Data {
      try encoder.encode(Request(model: model.rawValue, state: .init(title: title, content: body), questions: ["category": question]))
    }
    guard try encode("", "").count <= maximumRequestBytes else {
      throw VercelClassificationError.inputTooLarge
    }
    let titleCharacters = Array(title.prefix(512))
    var fittedTitle = String(titleCharacters)
    while try encode(fittedTitle, "").count > maximumRequestBytes {
      fittedTitle = String(fittedTitle.dropLast())
    }
    // The encoded byte limit includes JSON escaping and complete category metadata.
    let characters = Array(body.prefix(maximumRequestBytes))
    var low = 0
    var high = characters.count
    var best = try encode(fittedTitle, "")
    while low <= high {
      let middle = (low + high) / 2
      let candidate = try encode(fittedTitle, String(characters.prefix(middle)))
      if candidate.count <= maximumRequestBytes {
        best = candidate
        low = middle + 1
      } else {
        high = middle - 1
      }
    }
    return best
  }

  /// Reads the documented cause of an HTTP 403 body (`STACK.md → Cloud
  /// classification`). Any other HTTP 403 stays a rejected key.
  static func makeHTTPError(statusCode: Int, retryAfter: String?, body: Data, now: Date) -> VercelClassificationError {
    if statusCode == 403, let failure = ErrorBody(body) {
      if failure.type == "customer_verification_required" { return .paymentMethodRequired }
      // Vercel identifies the free-tier cause by its message only, not by a type.
      if let message = failure.message?.lowercased(), message.contains("free tier") || message.contains("free-tier") {
        return .creditsRequired
      }
      if failure.type == "no_providers_available" || (failure.type == "forbidden" && failure.ruleID != nil) {
        return .modelBlocked
      }
    }
    return .http(statusCode, retryAfter: retryAfterDelay(retryAfter, now: now))
  }

  static func makeCriteria(_ categories: [CategoryDefinition]) throws -> [String: String] {
    var criteria: [String: String] = [:]
    for category in categories {
      guard !category.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        criteria[category.label] == nil
      else { throw VercelClassificationError.invalidCategories }
      let keywords = category.keywords.isEmpty ? "" : "\nKeywords: " + category.keywords.joined(separator: ", ")
      criteria[category.label] = category.description + keywords
    }
    if criteria[uncategorizedLabel] == nil {
      criteria[uncategorizedLabel] = "No other category matches this article."
    }
    guard criteria.count <= 255 else { throw VercelClassificationError.invalidCategories }
    return criteria
  }

  static func decode(_ data: Data, categories: [CategoryDefinition]) throws -> ProviderClassificationResult {
    let labels = Set(try makeCriteria(categories).keys)
    guard let response = try? JSONDecoder().decode(Response.self, from: data),
      let answer = response.answers["category"],
      answer.type == "choice", labels.contains(answer.choice),
      !answer.probabilities.isEmpty, answer.probabilities[answer.choice] != nil,
      answer.probabilities.allSatisfy({ labels.contains($0.key) && $0.value.isFinite && (0...1).contains($0.value) })
    else {
      Self.logger.error("Vercel AI Gateway response rejected: \(String(decoding: data, as: UTF8.self), privacy: .private)")
      throw VercelClassificationError.invalidResponse
    }
    return .choice(category: answer.choice)
  }

  private struct Request: Encodable {
    let model: String
    let state: State
    let questions: [String: Question]
  }

  private struct State: Encodable {
    let title: String
    let content: String
  }

  private struct Question: Encodable {
    let type: String
    let instructions: String
    let criteria: [String: String]
  }

  private struct Response: Decodable {
    let answers: [String: Answer]
  }

  private struct Answer: Decodable {
    let type: String
    let choice: String
    let probabilities: [String: Double]
  }

  /// Vercel sends two error shapes: a flat `type` next to a string `error`,
  /// and an `error` object that holds `type` and `param`.
  private struct ErrorBody {
    let type: String?
    let message: String?
    let ruleID: String?

    init?(_ data: Data) {
      let decoder = JSONDecoder()
      if let nested = try? decoder.decode(Nested.self, from: data) {
        type = nested.error.type
        message = nested.error.message
        ruleID = nested.error.param?.ruleId
      } else if let flat = try? decoder.decode(Flat.self, from: data) {
        type = flat.type
        message = flat.error
        ruleID = nil
      } else {
        return nil
      }
    }

    private struct Flat: Decodable {
      let error: String?
      let type: String?
    }

    private struct Nested: Decodable {
      struct Failure: Decodable {
        struct Param: Decodable {
          let ruleId: String?
        }

        let type: String?
        let message: String?
        let param: Param?
      }

      let error: Failure
    }
  }
}

nonisolated enum VercelClassificationError: Error, ClassificationFailure {
  case needsKey
  case invalidCategories
  case inputTooLarge
  case invalidResponse
  case network(URLError.Code?)
  case http(Int, retryAfter: TimeInterval?)
  /// HTTP 403: the team must add a payment method before it uses free credits.
  case paymentMethodRequired
  /// HTTP 403: the selected model is outside the free tier, so the team must buy credits.
  case creditsRequired
  /// HTTP 403: a team allowlist or a routing deny rule blocks the selected model.
  case modelBlocked

  var batchAbort: ClassificationAbortReason? {
    switch self {
    case .needsKey: .needsKey
    case .invalidCategories: .invalidCategories
    case .inputTooLarge: .inputTooLarge
    case .invalidResponse: .invalidResponse
    case .paymentMethodRequired, .creditsRequired: .quotaExhausted
    case .modelBlocked: .modelRejected
    case .network(let code): .transportFailure(code)
    case .http(let status, _):
      switch status {
      case 401, 403: .keyRejected
      // A billing failure: its disposition must stay blocked (`STACK.md → Cloud classification`).
      case 402: .quotaExhausted
      case 429: .rateLimited
      case 408, 500...599: .providerUnavailable
      default: .modelRejected
      }
    }
  }

  var retryDisposition: ClassificationRetry {
    switch self {
    case .network: .transient(retryAfter: nil)
    case .http(let status, let retryAfter): ClassificationRetry(httpStatus: status, retryAfter: retryAfter)
    case .needsKey, .invalidCategories, .inputTooLarge, .invalidResponse, .paymentMethodRequired, .creditsRequired, .modelBlocked: .blocked
    }
  }
}
