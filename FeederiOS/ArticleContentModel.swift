import Foundation
import OSLog
import Observation

private let logger = Logger(subsystem: "com.feeder.app", category: "ArticleContentModel")

/// The load state of the open article on the iPhone.
nonisolated enum ArticleContentPhase: Equatable, Sendable {
  case loading
  case loaded(ArticleContentDTO)
  /// The store does not hold the entry.
  case unavailable
  case failed
}

/// Loads the stored article of the open entry off the main actor. The push
/// of the article screen never waits for the load. A cancelled load changes
/// no state. A load of an article that shows keeps it on screen until a
/// changed article arrives.
@MainActor
@Observable
final class ArticleContentModel {
  private(set) var phase: ArticleContentPhase = .loading

  /// The date line of the article header, made once for each open, so that
  /// no `body` formats it again.
  @ObservationIgnored
  private(set) lazy var headerDate = DetailDateFormatting.formatDate(publishedAt)

  @ObservationIgnored
  private let publishedAt: Date
  @ObservationIgnored
  private let read: @Sendable (Int) async throws -> ArticleContentDTO?

  init(publishedAt: Date, read: @escaping @Sendable (Int) async throws -> ArticleContentDTO?) {
    self.publishedAt = publishedAt
    self.read = read
  }

  convenience init(publishedAt: Date, reader: DataReader) {
    self.init(publishedAt: publishedAt) { try await reader.fetchArticleContent(feedbinEntryID: $0) }
  }

  /// Reads the article. The sync can save the extracted article for the same
  /// entry while it is open, so the screen calls this again when the stored
  /// article can have changed.
  func load(feedbinEntryID: Int) async {
    let content: ArticleContentDTO?
    do {
      content = try await read(feedbinEntryID)
    } catch {
      // Back cancels the read, and the reader then throws `CancellationError`.
      guard !Task.isCancelled else { return }
      logger.error("Article read failed: \(error.localizedDescription, privacy: .private)")
      if case .loaded = phase { return }
      phase = .failed
      return
    }
    guard !Task.isCancelled else { return }
    let next: ArticleContentPhase = content.map { .loaded($0) } ?? .unavailable
    if next != phase { phase = next }
  }
}
