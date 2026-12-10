import Foundation
import OSLog
import SwiftData

private let logger = Logger(subsystem: "com.calmdonut.feeder", category: "App")

/// The phase of the bootstrap that runs once for each store open.
enum BootstrapPhase {
  case pending
  case ready(StoreActors)
  case failed(String)
}

/// The launch steps that the Mac app and the iPhone app share: the launch
/// gates, the store open, Start Over, and the bootstrap.
enum AppLaunch {
  // MARK: - Launch gates

  /// The only gate for both the in-memory data store and the memory credential
  /// store. Never choose either store elsewhere: a launch with an empty data
  /// store must never read the owner's Keychain item.
  nonisolated static func usesInMemoryStores(in environment: [String: String]) -> Bool {
    HeadlessMode.isEnabled(in: environment)
  }

  static func makeSyncEngine(environment: [String: String]) -> SyncEngine {
    let store: any FeedbinCredentialStore =
      usesInMemoryStores(in: environment) ? MemoryFeedbinCredentialStore() : KeychainFeedbinCredentialStore()
    guard HeadlessMode.usesFeedbinAccount(in: environment) else {
      return SyncEngine(credentialStore: store, account: .unused) { _ in InertFeedbinClient() }
    }
    return SyncEngine(credentialStore: store)
  }

  // MARK: - Store

  /// The on-disk store is `Feeder.store` in the Application Support folder of
  /// the app. `FeederMigrationPlan` carries an older store forward with
  /// lightweight stages, so it migrates up on the first launch.
  /// `cloudKitDatabase: .none` is required: with the CloudKit entitlement of
  /// an owner build, the default mirrors the store to iCloud, and the store
  /// does not open because the schema has unique attributes.
  static func makeStoreConfiguration(isStoredInMemoryOnly: Bool) -> ModelConfiguration {
    let schema = Schema(versionedSchema: FeederSchemaV4.self)
    return ModelConfiguration(
      "Feeder", schema: schema, isStoredInMemoryOnly: isStoredInMemoryOnly, cloudKitDatabase: .none)
  }

  static func openContainer(_ configuration: ModelConfiguration) throws -> ModelContainer {
    let schema = Schema(versionedSchema: FeederSchemaV4.self)
    return try ModelContainer(for: schema, migrationPlan: FeederMigrationPlan.self, configurations: configuration)
  }

  /// Runs synchronously on the main actor. An in-memory store that does not
  /// open stops the launch (`StoreRecovery`).
  static func openStore(_ configuration: ModelConfiguration) -> StorePhase {
    do {
      return try StoreRecovery.openStore(
        isStoredInMemoryOnly: configuration.isStoredInMemoryOnly,
        open: { try openContainer(configuration) })
    } catch {
      logger.error("In-memory ModelContainer open failed: \(error.localizedDescription, privacy: .private)")
      fatalError("In-memory ModelContainer open failed: \(error)")
    }
  }

  static func startOver(_ configuration: ModelConfiguration) -> StorePhase {
    StoreRecovery.startOver(
      storeURL: configuration.url,
      backupFolderName: StoreRecovery.backupFolderName(at: .now, id: UUID()),
      defaults: AppDefaults.current,
      fileSystem: .live,
      open: { try openContainer(configuration) }
    )
  }

  // MARK: - Bootstrap

  /// Run the single bootstrap entry point on the `DataWriter` background
  /// actor, then inject the writer into `SyncEngine`. Schema migration runs
  /// inside the container open; bootstrap only seeds taxonomy on a freshly
  /// created store. Without a classification engine, an account switch pauses
  /// no classification. A received taxonomy restarts classification only for
  /// a signed-in account, as `STACK.md § 9` requires on the iPhone.
  static func bootstrap(
    container: ModelContainer, syncEngine: SyncEngine, classificationEngine: ClassificationEngine?,
    taxonomySync: TaxonomySync? = nil
  ) async -> BootstrapPhase {
    let writer = await DataWriter.makeDetached(modelContainer: container)
    do {
      let outcome = try await writer.bootstrap()
      let lastSync = AppDefaults.current.object(forKey: lastSyncDateUserDefaultsKey) as? Date
      logger.info(
        "Startup: action=\(String(describing: outcome.action)), feeds=\(outcome.feedCount), entries=\(outcome.entryCount), categories=\(outcome.categoryCount), folders=\(outcome.folderCount). Last sync: \(lastSync?.description ?? "never")."
      )
      // Attach the setup check before the writer: every classification entry
      // point needs the writer, so no entry point runs before the check.
      if let classificationEngine {
        syncEngine.attachSetupCompletion { classificationEngine.setupCompleted() }
      }
      syncEngine.attachWriter(writer)
      if let classificationEngine {
        syncEngine.attachAccountSwitchWork(
          pause: { await classificationEngine.pauseForAccountSwitch() },
          resume: { classificationEngine.resumeAfterAccountSwitch(writer: $0) })
      }
      await taxonomySync?.attach(
        writer: writer,
        restartClassification: { writer in
          guard syncEngine.account.isSignedIn else { return }
          classificationEngine?.configurationChanged(writer: writer)
        })
      // Keep this after `attachWriter` and before `.ready`, so that the first
      // list render and the first sidebar counts show the queued reads as read.
      await syncEngine.applyQueuedReads()
      // The read-only companion is created only once the container is up and
      // bootstrapped. It is a second context on that same container, so there
      // is no separate store to migrate.
      let reader = await DataReader.makeDetached(modelContainer: container)
      return .ready(StoreActors(writer: writer, reader: reader))
    } catch {
      logger.error("Bootstrap failed: \(error.localizedDescription, privacy: .private)")
      return .failed(error.localizedDescription)
    }
  }
}
