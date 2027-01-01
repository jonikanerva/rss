import Foundation
import OSLog

nonisolated struct VercelClassificationProvider: ClassificationProvider {
  private static let logger = Logger(subsystem: "com.calmdonut.feeder", category: "Vercel")
  let name = "Vercel AI Gateway"
  static let maximumRequestBytes = 24_000
  private static let requestTimeout: TimeInterval = 30
  static let concurrencyUserDefaultsKey = "vercel_concurrency"
  static let concurrencyRange = 1...32
  static let defaultConcurrency = 4
  let model: VercelDecisionModel
  let maximumConcurrentRequests: Int
  private let apiKey: String
  private let send: @Sendable (URLRequest) async throws -> ClassificationHTTPResponse
  private let sleep: @Sendable (Duration) async throws -> Void
  private let now: @Sendable () -> Date

  init(
    apiKey: String,
    model: VercelDecisionModel = .default,
    maximumConcurrentRequests: Int = 1,
    send: @escaping @Sendable (URLRequest) async throws -> ClassificationHTTPResponse =
      CloudSession(requestTimeout: Self.requestTimeout).send,
    sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.apiKey = apiKey
    self.model = model
    self.maximumConcurrentRequests = maximumConcurrentRequests
    self.send = send
    self.sleep = sleep
    self.now = now
  }

  /// An absent value, or a value that is not an integer in
  /// `concurrencyRange`, gives `defaultConcurrency`.
  static func storedConcurrency(in defaults: UserDefaults = AppDefaults.current) -> Int {
    // The type check rejects a Boolean, which `as? Int` reads as 0 or 1.
    guard let number = defaults.object(forKey: concurrencyUserDefaultsKey) as? NSNumber,
      CFGetTypeID(number) == CFNumberGetTypeID(), let stored = number as? Int, concurrencyRange.contains(stored)
    else { return defaultConcurrency }
    return stored
  }

  static func persistConcurrency(_ value: Int, in defaults: UserDefaults = AppDefaults.current) {
    defaults.set(value, forKey: concurrencyUserDefaultsKey)
  }

  var isAvailable: Bool { get async { !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }
  var supportedLanguageCodes: Set<String>? { get async { nil } }

  func validate(categories: [CategoryDefinition]) async throws {
    guard await isAvailable else { throw VercelClassificationError.needsKey }
    _ = try Self.requestBody(model: model, title: "", body: "", source: .empty, categories: categories)
  }

  func classify(
    title: String, body: String, source: ClassificationSource, categories: [CategoryDefinition]
  ) async throws -> ProviderClassificationResult {
    try await validate(categories: categories)
    try Task.checkCancellation()
    guard let endpoint = URL(string: "https://ai-gateway.vercel.sh/v1/decisions") else {
      throw VercelClassificationError.invalidResponse
    }
    var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.requestTimeout)
    request.httpMethod = "POST"
    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try Self.requestBody(model: model, title: title, body: body, source: source, categories: categories)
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
    model: VercelDecisionModel, title: String, body: String, source: ClassificationSource, categories: [CategoryDefinition]
  ) throws -> Data {
    let question = Question(
      type: "choice",
      name: categoryQuestionName,
      instructions:
        "Choose the single best category for this article. For publisher rules, use feed and feed_domain. The article_domain may be an external link. Choose uncategorized when no category matches.",
      choices: try makeChoices(categories))
    let encoder = JSONEncoder()
    func encode(_ title: String, _ body: String) throws -> Data {
      let article = Message.Part(
        type: "input_json",
        data: .init(feed: source.feed, feedDomain: source.feedDomain, articleDomain: source.articleDomain, title: title, content: body))
      return try encoder.encode(
        Request(model: model.rawValue, input: [Message(role: "user", content: [article])], questions: [question]))
    }
    guard try encode("", "").count <= maximumRequestBytes else {
      throw VercelClassificationError.inputTooLarge
    }
    let titleCharacters = Array(title.prefix(512))
    var fittedTitle = String(titleCharacters)
    while try encode(fittedTitle, "").count > maximumRequestBytes {
      fittedTitle = String(fittedTitle.dropLast())
    }
    // The encoded byte limit includes JSON escaping and each whole category label and description.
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

  /// The choices keep the order of `categories`. The fallback is last when
  /// `categories` lacks it.
  static func makeChoices(_ categories: [CategoryDefinition]) throws -> [Choice] {
    var choices: [Choice] = []
    var labels: Set<String> = []
    for category in categories {
      guard !category.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        labels.insert(category.label).inserted
      else { throw VercelClassificationError.invalidCategories }
      choices.append(Choice(value: category.label, description: category.description))
    }
    if !labels.contains(uncategorizedLabel) {
      choices.append(Choice(value: uncategorizedLabel, description: "No other category matches this article."))
    }
    guard choices.count <= 255 else { throw VercelClassificationError.invalidCategories }
    return choices
  }

  static func decode(_ data: Data, categories: [CategoryDefinition]) throws -> ProviderClassificationResult {
    let labels = Set(try makeChoices(categories).map(\.value))
    guard let response = try? JSONDecoder().decode(Response.self, from: data),
      response.answers.count == 1, let answer = response.answers.first,
      answer.type == "choice", answer.name == categoryQuestionName, labels.contains(answer.choice),
      answer.probabilities.map({ isValid($0, choice: answer.choice, labels: labels) }) ?? true
    else {
      Self.logger.error("Vercel AI Gateway response rejected: \(String(decoding: data, as: UTF8.self), privacy: .private)")
      throw VercelClassificationError.invalidResponse
    }
    return .choice(category: answer.choice)
  }

  private static let categoryQuestionName = "category"

  /// Vercel sends `probabilities` only when the model returns them. Feeder
  /// does not read the values, so it only checks that a sent array is sound.
  private static func isValid(_ probabilities: [Answer.Probability], choice: String, labels: Set<String>) -> Bool {
    probabilities.contains(where: { $0.value == choice })
      && probabilities.allSatisfy({ labels.contains($0.value) && $0.probability.isFinite && (0...1).contains($0.probability) })
  }

  struct Choice: Encodable, Equatable {
    let value: String
    let description: String
  }

  private struct Request: Encodable {
    let model: String
    let input: [Message]
    let questions: [Question]
  }

  private struct Message: Encodable {
    struct Part: Encodable {
      struct Article: Encodable {
        let feed: String
        let feedDomain: String
        let articleDomain: String
        let title: String
        let content: String

        enum CodingKeys: String, CodingKey {
          case feed, title, content
          case feedDomain = "feed_domain"
          case articleDomain = "article_domain"
        }
      }

      let type: String
      let data: Article
    }

    let role: String
    let content: [Part]
  }

  private struct Question: Encodable {
    let type: String
    let name: String
    let instructions: String
    let choices: [Choice]
  }

  private struct Response: Decodable {
    let answers: [Answer]
  }

  /// A refusal answer has no `choice`, so it fails to decode.
  private struct Answer: Decodable {
    struct Probability: Decodable {
      let value: String
      let probability: Double
    }

    let type: String
    let name: String?
    let choice: String
    let probabilities: [Probability]?
  }

  /// Vercel sends two error shapes: a flat `type` next to a string `error`,
  /// and an `error` object that holds `type` and `param`. Only an object
  /// `param` can hold a `ruleId`; a string or null `param` reads as none.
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

        private enum CodingKeys: String, CodingKey {
          case type, message, param
        }

        init(from decoder: any Decoder) throws {
          let container = try decoder.container(keyedBy: CodingKeys.self)
          type = try container.decodeIfPresent(String.self, forKey: .type)
          message = try container.decodeIfPresent(String.self, forKey: .message)
          param = try? container.decodeIfPresent(Param.self, forKey: .param)
        }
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
