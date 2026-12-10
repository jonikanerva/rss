import Foundation
import SwiftData
import Testing

@testable import Feeder

/// Opens an on-disk store of an older schema through the launch steps of the
/// iPhone app: the store open of `AppLaunch.openStore` and the bootstrap of
/// `AppLaunch.bootstrap`, from the scene and from a background refresh with no
/// scene phase (`STACK.md § 5`, § 9). The suite runs only on the headless
/// host, where `AppDefaults.current` is the accountless suite. The bootstrap
/// writes the seeded flag to that suite.
@MainActor
@Suite("iPhone store upgrade", .serialized, .timeLimit(.minutes(1)), .enabled(if: HeadlessMode.isEnabled))
struct IOSStoreUpgradeTests {
  enum OlderSchema: CaseIterable {
    case v1
    case v2
    case v3
    case v4
  }

  private let isolatedDefaults: IsolatedDefaults

  init() throws {
    isolatedDefaults = try IsolatedDefaults("IOSStoreUpgrade")
  }

  /// The engines and the launch of one app over the store at `storeURL`. The
  /// credential store holds no account, so no step reaches the Keychain or
  /// Feedbin.
  @MainActor
  private struct App {
    let engine: SyncEngine
    let session: ForegroundSession
    let launch: StoreLaunch
    let refresh: BackgroundRefresh

    init(storeURL: URL, defaults: UserDefaults) {
      let engine = SyncEngine(
        defaults: defaults, credentialStore: MemoryFeedbinCredentialStore(),
        makeClient: { _ in InertFeedbinClient() }, removeCredentialResidue: {})
      let classification = ClassificationEngine(providerFactoryOverride: { FakeClassificationProvider() })
      let schema = Schema(versionedSchema: FeederSchemaV5.self)
      let launch = StoreLaunch(
        configuration: ModelConfiguration(schema: schema, url: storeURL),
        protectedData: .alwaysAvailable,
        runBootstrap: { container in
          await AppLaunch.bootstrap(container: container, syncEngine: engine, classificationEngine: classification)
        })
      let session = ForegroundSession(syncEngine: engine, classificationEngine: classification)
      self.engine = engine
      self.session = session
      self.launch = launch
      refresh = BackgroundRefresh(launch: launch, syncEngine: engine, session: session)
    }

    /// The container of the open store. Nil while the store is not open, and
    /// after a failed open.
    var container: ModelContainer? {
      guard case .ready(let container) = launch.storePhase else { return nil }
      return container
    }
  }

  private static func writeStore(_ schema: OlderSchema, at storeURL: URL) throws {
    switch schema {
    case .v1: try FeederMigrationPlanTests.writePopulatedV1Store(at: storeURL)
    case .v2: try FeederMigrationPlanTests.writePopulatedV2Store(at: storeURL)
    case .v3: try FeederMigrationPlanTests.writePopulatedV3Store(at: storeURL)
    case .v4: try FeederMigrationPlanTests.writePopulatedV4Store(at: storeURL)
    }
  }

  /// The launch opened the store with `FeederMigrationPlan`, the migrated rows
  /// are the fixture rows, and the bootstrap seeded no default category over
  /// them. SwiftData also migrates these stores without a plan, so only the
  /// plan check fails when the launch drops the plan.
  private static func expectMigratedUserData(in container: ModelContainer) throws {
    #expect(container.migrationPlan.map { ObjectIdentifier($0) } == ObjectIdentifier(FeederMigrationPlan.self))
    let context = ModelContext(container)
    try FeederMigrationPlanTests.expectUserDataSurvives(in: context)
    #expect(try context.fetchCount(FetchDescriptor<Feeder.Category>()) == 1)
    #expect(try context.fetchCount(FetchDescriptor<Folder>()) == 1)
  }

  @Test("A scene launch opens an older store, migrates it, and runs the bootstrap", arguments: OlderSchema.allCases)
  func sceneLaunchMigratesTheStore(_ schema: OlderSchema) async throws {
    let folder = try FeederMigrationPlanTests.makeTemporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let storeURL = folder.appending(path: "Feeder.store")
    try Self.writeStore(schema, at: storeURL)
    let app = App(storeURL: storeURL, defaults: isolatedDefaults.defaults)

    #expect(app.launch.openStoreIfAvailable())
    let store = try #require(await app.launch.bootstrap())

    #expect(app.engine.writer === store.writer)
    try Self.expectMigratedUserData(in: try #require(app.container))
  }

  /// A launch for the app refresh task has no scene phase, so the store opens
  /// and migrates inside `BackgroundRefresh.run()`.
  @Test(
    "A background launch with no scene opens an older store, migrates it, and runs the bootstrap",
    arguments: OlderSchema.allCases)
  func backgroundLaunchMigratesTheStore(_ schema: OlderSchema) async throws {
    let folder = try FeederMigrationPlanTests.makeTemporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let storeURL = folder.appending(path: "Feeder.store")
    try Self.writeStore(schema, at: storeURL)
    let app = App(storeURL: storeURL, defaults: isolatedDefaults.defaults)
    #expect(app.launch.storePhase == nil)

    let outcome = try await BoundedTask { await app.refresh.run() }.value("the refresh ends")

    #expect(outcome == .notSignedIn)
    guard case .ready = app.launch.bootstrapPhase else {
      Issue.record("Expected a ready bootstrap phase, got \(app.launch.bootstrapPhase)")
      return
    }
    try Self.expectMigratedUserData(in: try #require(app.container))
  }
}
