import Foundation
import Synchronization
import Testing

@testable import Feeder

// MARK: - Stub icon downloader

/// Serves feed icon downloads from memory and records them. A URL with a gate
/// waits until the gate opens or the download is cancelled; a cancelled
/// download returns `nil`, as `FeedIconSession` does. A URL that ignores
/// cancellation waits for its gate only, as a request that ends after a cancel.
actor StubFeedIconDownloader {
  private var responses: [String: Data] = [:]
  private var gates: [String: AsyncGate] = [:]
  private var cancellationIgnored: Set<String> = []
  /// Each requested URL, in request order.
  private(set) var requestedURLs: [String] = []
  /// Downloads that returned data or `nil`.
  private(set) var finishedCount = 0
  private(set) var inFlight = 0
  private(set) var maxInFlight = 0

  func setResponse(_ data: Data?, for url: String) { responses[url] = data }
  func hold(_ url: String, until gate: AsyncGate?) { gates[url] = gate }
  func holdIgnoringCancellation(_ url: String, until gate: AsyncGate) {
    gates[url] = gate
    cancellationIgnored.insert(url)
  }
  func clearRequests() { requestedURLs = [] }

  func download(_ url: URL) async -> Data? {
    let key = url.absoluteString
    requestedURLs.append(key)
    inFlight += 1
    maxInFlight = max(maxInFlight, inFlight)
    defer {
      inFlight -= 1
      finishedCount += 1
    }
    if let gate = gates[key], cancellationIgnored.contains(key) {
      await gate.wait()
    } else if let gate = gates[key] {
      await withTaskCancellationHandler {
        await gate.wait()
      } onCancel: {
        gate.open()
      }
      if Task.isCancelled { return nil }
    }
    return responses[key]
  }

  /// The seam that `SyncEngine` takes.
  nonisolated var seam: @Sendable (URL) async -> Data? {
    { [self] url in await self.download(url) }
  }
}

// MARK: - SyncEngine feed icon pass

/// What a test sees of an account reset.
@MainActor
private final class FeedIconResetLog {
  var resetStarted = false
  var finishedDownloadsAtDelete: Int?
}

/// Pins the order of a sync (the entries before the feed icons), the
/// cancellation of the icon pass, the download bound, and the failure rule:
/// an icon failure never fails the sync.
@MainActor
@Suite("SyncEngine feed icons", .timeLimit(.minutes(1)))
struct SyncEngineFeedIconTests {
  private let isolatedDefaults: IsolatedDefaults

  init() throws {
    isolatedDefaults = try IsolatedDefaults("SyncEngineFeedIcons")
  }

  private static let iconData = Data([0x89, 0x50, 0x4E, 0x47])

  private static func iconURL(_ name: String) -> String { "https://icons.example/\(name).png" }

  /// One feed per name, on the host `<name>.example`, with one entry each.
  /// Each icon URL answers with `iconData` unless a test changes it.
  private func configure(
    _ client: FakeFeedbinClient, downloader: StubFeedIconDownloader, names: [String]
  ) async throws {
    let subscriptions = try names.enumerated().map { index, name in
      try FeedbinFixtures.subscription(id: index + 1, feedId: 100 + index, siteUrl: "https://\(name).example")
    }
    let entries = try names.indices.map { try FeedbinFixtures.entry(id: 1000 + $0, feedId: 100 + $0) }
    await client.setSubscriptionsResponse(subscriptions)
    await client.setEntryPagesResponse([FeedbinFixtures.entriesPage(entries)])
    await client.setUnreadIDsResponse(entries.map(\.id))
    await client.setIconsResponse(names.map { FeedbinIcon(host: "\($0).example", url: Self.iconURL($0)) })
    for name in names { await downloader.setResponse(Self.iconData, for: Self.iconURL(name)) }
  }

  private func makeEngine(
    client: FakeFeedbinClient, downloader: StubFeedIconDownloader
  ) async throws -> (SyncEngine, DataWriter, DataReader) {
    let (writer, reader) = try await DataWriterTestSupport.makeWriterAndReader()
    let engine = SyncEngine(
      defaults: isolatedDefaults.defaults, credentialStore: MemoryFeedbinCredentialStore(),
      account: .signedIn(username: "reader@example.com"), downloadFeedIcon: downloader.seam)
    engine.attachWriter(writer)
    engine.attachClient(client)
    return (engine, writer, reader)
  }

  /// The stored favicon feed IDs, from the feeds `100 + index`.
  private static func storedIconFeedIDs(_ reader: DataReader, count: Int) async throws -> Set<Int> {
    Set(try await reader.fetchFaviconData(feedbinFeedIDs: Set((0..<count).map { 100 + $0 })).keys)
  }

  @Test("A sync writes the entries before it requests the feed icons")
  func iconsAreRequestedAfterTheEntries() async throws {
    let client = FakeFeedbinClient()
    let downloader = StubFeedIconDownloader()
    try await configure(client, downloader: downloader, names: ["a", "b"])
    let (engine, writer, reader) = try await makeEngine(client: client, downloader: downloader)

    await engine.sync()
    await engine.waitForFeedIcons()

    #expect(await client.entryPagesCallCountAtIconsRequest == [1])
    #expect(try await writer.entryCount() == 2)
    #expect(try await Self.storedIconFeedIDs(reader, count: 2) == [100, 101])
    #expect(engine.feedIconVersion == 1)
    #expect(engine.lastError == nil)
  }

  @Test("A sync returns while an icon download waits")
  func syncDoesNotWaitForTheIconDownloads() async throws {
    let client = FakeFeedbinClient()
    let downloader = StubFeedIconDownloader()
    try await configure(client, downloader: downloader, names: ["a"])
    let gate = AsyncGate()
    await downloader.hold(Self.iconURL("a"), until: gate)
    let (engine, writer, reader) = try await makeEngine(client: client, downloader: downloader)

    await engine.sync()

    #expect(engine.isSyncing == false)
    #expect(engine.lastSyncDate != nil)
    #expect(try await writer.entryCount() == 1)
    gate.open()
    await engine.waitForFeedIcons()
    #expect(try await Self.storedIconFeedIDs(reader, count: 1) == [100])
  }

  @Test("A cancelled icon pass keeps the downloaded icons, and the next pass requests only the rest")
  func cancelledPassKeepsTheDownloadedIcons() async throws {
    let client = FakeFeedbinClient()
    let downloader = StubFeedIconDownloader()
    try await configure(client, downloader: downloader, names: ["a", "b", "c"])
    let gate = AsyncGate()
    await downloader.hold(Self.iconURL("b"), until: gate)
    let (engine, _, reader) = try await makeEngine(client: client, downloader: downloader)

    await engine.sync()
    try await waitUntil("a and c finish while b waits") {
      let finished = await downloader.finishedCount
      let waiting = await downloader.inFlight
      return finished == 2 && waiting == 1
    }
    engine.stopPeriodicSync()
    try await waitUntil("the cancelled pass writes its icons") {
      (try? await Self.storedIconFeedIDs(reader, count: 3)) == [100, 102]
    }

    #expect(engine.lastError == nil)
    #expect(engine.lastSyncDate != nil)

    await downloader.hold(Self.iconURL("b"), until: nil)
    await downloader.clearRequests()
    await engine.sync()
    await engine.waitForFeedIcons()
    #expect(await downloader.requestedURLs == [Self.iconURL("b")])
    #expect(try await Self.storedIconFeedIDs(reader, count: 3) == [100, 101, 102])
  }

  @Test("An account switch waits for a stopped icon pass, and the pass writes no icon after the reset starts")
  func accountSwitchWaitsForTheStoppedPassAndDropsItsIcons() async throws {
    let previous = FeedbinCredentials(username: "previous@example.com", password: "old-secret")
    let next = FeedbinCredentials(username: "next@example.com", password: "new-secret")
    let previousClient = FakeFeedbinClient()
    let downloader = StubFeedIconDownloader()
    try await configure(previousClient, downloader: downloader, names: ["a", "b"])
    let gate = AsyncGate()
    defer { gate.open() }
    await downloader.holdIgnoringCancellation(Self.iconURL("b"), until: gate)
    let factory = RecordingClientFactory { $0.username == previous.username ? previousClient : FakeFeedbinClient() }
    let log = FeedIconResetLog()
    let (writer, reader) = try await DataWriterTestSupport.makeWriterAndReader()
    let engine = SyncEngine(
      defaults: isolatedDefaults.defaults, credentialStore: MemoryFeedbinCredentialStore(credentials: previous),
      account: .signedIn(username: previous.username), makeClient: factory.make,
      downloadFeedIcon: downloader.seam,
      deletePreviousAccountData: { writer in
        let finished = await downloader.finishedCount
        await MainActor.run { log.finishedDownloadsAtDelete = finished }
        return try await writer.deleteAccountData()
      })
    engine.attachWriter(writer)
    engine.attachClient(previousClient)
    engine.attachAccountSwitchWork(pause: { log.resetStarted = true }, resume: { _ in })

    await engine.sync()
    try await waitUntil("a finishes while b waits") {
      let finished = await downloader.finishedCount
      let waiting = await downloader.inFlight
      return finished == 1 && waiting == 1
    }
    engine.stopPeriodicSync()
    let save = Task { try await engine.saveAccount(username: next.username, password: next.password) }
    try await waitUntil("the reset starts") { await log.resetStarted }
    // A short hold: a reset that does not wait for the stopped pass deletes at once.
    try await Task.sleep(for: .milliseconds(50))
    #expect(log.finishedDownloadsAtDelete == nil)

    // Feeds of the next account on the same hosts: an icon write of the
    // stopped pass would match them.
    try await writer.syncFeeds(
      try ["a", "b"].enumerated().map { index, name in
        try FeedbinFixtures.subscription(id: 10 + index, feedId: 200 + index, siteUrl: "https://\(name).example")
      })
    gate.open()
    #expect(try await save.value)
    try await waitUntil("the stopped pass ends") { await downloader.inFlight == 0 }
    // A short hold: a pass that ignores the reset writes right after its download.
    try await Task.sleep(for: .milliseconds(50))

    #expect(log.finishedDownloadsAtDelete == 2)
    #expect(engine.feedIconVersion == 0)
    #expect(try await reader.fetchFaviconData(feedbinFeedIDs: [100, 101, 200, 201]).isEmpty)
  }

  /// `www.x.example` and `y.example` list the same icon URL; `x.example`
  /// lists its own. The feed on `www.x.example` takes the `x.example` icon.
  @Test("A batch without the icon of a feed leaves that feed unchanged")
  func batchWithoutTheIconOfAFeedLeavesTheFeedUnchanged() async throws {
    let client = FakeFeedbinClient()
    let downloader = StubFeedIconDownloader()
    let sharedIcon = Data([0x01])
    await client.setSubscriptionsResponse([
      try FeedbinFixtures.subscription(id: 1, feedId: 100, siteUrl: "https://www.x.example"),
      try FeedbinFixtures.subscription(id: 2, feedId: 101, siteUrl: "https://y.example"),
    ])
    await client.setIconsResponse([
      FeedbinIcon(host: "x.example", url: Self.iconURL("x")),
      FeedbinIcon(host: "www.x.example", url: Self.iconURL("shared")),
      FeedbinIcon(host: "y.example", url: Self.iconURL("shared")),
    ])
    await downloader.setResponse(sharedIcon, for: Self.iconURL("shared"))
    let (engine, _, reader) = try await makeEngine(client: client, downloader: downloader)

    await engine.sync()
    await engine.waitForFeedIcons()

    #expect(await Set(downloader.requestedURLs) == [Self.iconURL("x"), Self.iconURL("shared")])
    #expect(try await reader.fetchFaviconData(feedbinFeedIDs: [100, 101]) == [101: sharedIcon])
  }

  @Test("At most the download limit of icons downloads at the same time")
  func downloadsAreBounded() async throws {
    let limit = SyncEngine.feedIconDownloadLimit
    let names = (0..<(limit + 4)).map { "feed\($0)" }
    let client = FakeFeedbinClient()
    let downloader = StubFeedIconDownloader()
    try await configure(client, downloader: downloader, names: names)
    let gate = AsyncGate()
    for name in names { await downloader.hold(Self.iconURL(name), until: gate) }
    let (engine, _, reader) = try await makeEngine(client: client, downloader: downloader)

    await engine.sync()
    try await waitUntil("the download slots fill") { await downloader.inFlight == limit }
    // A short hold: an unbounded pass starts the other downloads at once.
    try await Task.sleep(for: .milliseconds(50))
    #expect(await downloader.requestedURLs.count == limit)
    gate.open()
    await engine.waitForFeedIcons()

    #expect(await downloader.maxInFlight == limit)
    #expect(try await Self.storedIconFeedIDs(reader, count: names.count).count == names.count)
  }

  @Test("A failed icon list does not fail the sync")
  func failedIconListDoesNotFailTheSync() async throws {
    let client = FakeFeedbinClient()
    let downloader = StubFeedIconDownloader()
    try await configure(client, downloader: downloader, names: ["a"])
    await client.setIconsError(FeedbinError.httpError(statusCode: 500))
    let (engine, writer, _) = try await makeEngine(client: client, downloader: downloader)

    await engine.sync()
    await engine.waitForFeedIcons()

    #expect(engine.lastError == nil)
    #expect(engine.lastSyncDate != nil)
    #expect(try await writer.entryCount() == 1)
    #expect(await downloader.requestedURLs.isEmpty)
  }

  @Test("A failed download writes no icon for its feed, and the next pass retries it")
  func failedDownloadIsRetriedByTheNextPass() async throws {
    let client = FakeFeedbinClient()
    let downloader = StubFeedIconDownloader()
    try await configure(client, downloader: downloader, names: ["a", "b"])
    await downloader.setResponse(nil, for: Self.iconURL("a"))
    let (engine, _, reader) = try await makeEngine(client: client, downloader: downloader)

    await engine.sync()
    await engine.waitForFeedIcons()
    #expect(engine.lastError == nil)
    #expect(try await Self.storedIconFeedIDs(reader, count: 2) == [101])

    await downloader.setResponse(Self.iconData, for: Self.iconURL("a"))
    await downloader.clearRequests()
    await engine.sync()
    await engine.waitForFeedIcons()
    #expect(await downloader.requestedURLs == [Self.iconURL("a")])
    #expect(try await Self.storedIconFeedIDs(reader, count: 2) == [100, 101])
  }
}

// MARK: - Feed icon session

/// Serves every request of the icon session from memory and records it. No
/// request reaches the network.
nonisolated private final class RecordingIconProtocol: URLProtocol {
  static let requests = Mutex<[URLRequest]>([])
  static let png = Data([0x89, 0x50, 0x4E, 0x47])

  static func recordedURLs() -> [String] {
    requests.withLock { $0.compactMap { $0.url?.absoluteString } }
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    Self.requests.withLock { $0.append(request) }
    guard let url = request.url, let client else { return }
    switch url.path {
    case "/redirect-to-http.png":
      redirect(to: "http://icons.example/redirected.png", from: url, client: client)
    case "/redirect-to-https.png":
      redirect(to: "https://icons.example/redirected.png", from: url, client: client)
    case "/redirect-to-credentials.png":
      redirect(to: "https://user:secret@other.example/redirected.png", from: url, client: client)
    case "/redirect-to-encoded-user.png":
      redirect(to: "https://%FF@other.example/redirected.png", from: url, client: client)
    case "/missing.png":
      respond(url: url, status: 404, body: Data("Not Found".utf8), client: client)
    case "/empty.png":
      respond(url: url, status: 200, body: Data(), client: client)
    default:
      respond(url: url, status: 200, body: Self.png, client: client)
    }
  }

  override func stopLoading() {}

  private func respond(url: URL, status: Int, body: Data, client: any URLProtocolClient) {
    guard
      let response = HTTPURLResponse(
        url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Set-Cookie": "id=tracker; Path=/"])
    else { return }
    client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client.urlProtocol(self, didLoad: body)
    client.urlProtocolDidFinishLoading(self)
  }

  private func redirect(to target: String, from url: URL, client: any URLProtocolClient) {
    guard let targetURL = URL(string: target),
      let response = HTTPURLResponse(
        url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target])
    else { return }
    client.urlProtocol(self, wasRedirectedTo: URLRequest(url: targetURL), redirectResponse: response)
    // A refused redirect ends the load with the redirect response, as the
    // HTTP loader does. A followed redirect has already replaced this load.
    client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client.urlProtocolDidFinishLoading(self)
  }
}

@Suite("Feed icon session", .serialized)
struct FeedIconSessionTests {
  private func makeSession() -> FeedIconSession {
    RecordingIconProtocol.requests.withLock { $0.removeAll() }
    return FeedIconSession(protocolClasses: [RecordingIconProtocol.self])
  }

  private func iconData(_ session: FeedIconSession, from source: String) async throws -> Data? {
    await session.iconData(from: try #require(URL(string: source)))
  }

  @Test
  func sessionStoresNoCookiesNoCredentialsAndNoCache() {
    let configuration = FeedIconSession().configuration
    #expect(configuration.httpCookieStorage == nil)
    #expect(configuration.httpShouldSetCookies == false)
    #expect(configuration.httpCookieAcceptPolicy == .never)
    #expect(configuration.urlCredentialStorage == nil)
    #expect(configuration.urlCache == nil)
    #expect(configuration.httpAdditionalHeaders == nil)
    #expect(configuration.timeoutIntervalForRequest == FeedIconSession.requestTimeout)
    #expect(configuration.timeoutIntervalForResource == FeedIconSession.resourceTimeout)
    #expect(FeedIconSession.resourceTimeout <= 15)
    #expect(configuration.identifier == nil)
  }

  @Test
  func successReturnsTheDataAndFailureStatusOrEmptyBodyReturnsNil() async throws {
    let session = makeSession()

    let icon = try await iconData(session, from: "https://icons.example/a.png")
    let missing = try await iconData(session, from: "https://icons.example/missing.png")
    let empty = try await iconData(session, from: "https://icons.example/empty.png")
    let again = try await iconData(session, from: "https://icons.example/a.png")

    #expect(icon == RecordingIconProtocol.png)
    #expect(missing == nil)
    #expect(empty == nil)
    #expect(again == RecordingIconProtocol.png)
    let requests = RecordingIconProtocol.requests.withLock { $0 }
    #expect(requests.count == 4)
    #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Cookie") == nil })
    #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil })
  }

  @Test
  func httpIconIsRequestedOverHTTPS() async throws {
    let session = makeSession()
    #expect(try await iconData(session, from: "http://icons.example/plain.png") == RecordingIconProtocol.png)
    #expect(RecordingIconProtocol.recordedURLs() == ["https://icons.example/plain.png"])
  }

  @Test(arguments: ["ftp://icons.example/a.png", "file:///a.png"])
  func otherSchemeSendsNoRequest(source: String) async throws {
    let session = makeSession()
    #expect(try await iconData(session, from: source) == nil)
    #expect(RecordingIconProtocol.recordedURLs().isEmpty)
  }

  @Test
  func redirectToHTTPIsNotFollowed() async throws {
    let session = makeSession()
    #expect(try await iconData(session, from: "https://icons.example/redirect-to-http.png") == nil)
    #expect(RecordingIconProtocol.recordedURLs() == ["https://icons.example/redirect-to-http.png"])
  }

  @Test
  func redirectToHTTPSIsFollowed() async throws {
    let session = makeSession()
    #expect(try await iconData(session, from: "https://icons.example/redirect-to-https.png") == RecordingIconProtocol.png)
    #expect(
      RecordingIconProtocol.recordedURLs() == [
        "https://icons.example/redirect-to-https.png", "https://icons.example/redirected.png",
      ])
  }

  @Test(arguments: ["https://user:secret@icons.example/a.png", "https://%FF@icons.example/a.png"])
  func iconURLWithCredentialsSendsNoRequest(source: String) async throws {
    let session = makeSession()
    #expect(try await iconData(session, from: source) == nil)
    #expect(RecordingIconProtocol.recordedURLs().isEmpty)
  }

  @Test(arguments: [
    "https://icons.example/redirect-to-credentials.png", "https://icons.example/redirect-to-encoded-user.png",
  ])
  func redirectToURLWithCredentialsIsNotFollowed(source: String) async throws {
    let session = makeSession()
    #expect(try await iconData(session, from: source) == nil)
    #expect(RecordingIconProtocol.recordedURLs() == [source])
  }
}
