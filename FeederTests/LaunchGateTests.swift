import Foundation
import SwiftData
import Testing

@testable import Feeder

/// Pins the launch-mode table: which data store, credential store, and
/// account phase each launch environment gets. No test here may call the
/// production engine's account methods: its store is the owner's real Keychain.
@MainActor
@Suite("Launch gates")
struct LaunchGateTests {
  // MARK: - In-memory store gate

  @Test(arguments: [
    ["FEEDER_HEADLESS": "1"]
  ])
  func inMemoryStoresServeTestLaunches(environment: [String: String]) {
    #expect(AppLaunch.usesInMemoryStores(in: environment))
  }

  @Test(arguments: [
    [:],
    ["FEEDER_HEADLESS": "0"],
    ["XCODE_RUNNING_FOR_PREVIEWS": "1"],
    ["XCTestConfigurationFilePath": "/x"],
  ])
  func everyOtherLaunchKeepsTheOnDiskStores(environment: [String: String]) {
    #expect(!AppLaunch.usesInMemoryStores(in: environment))
  }

  // MARK: - Feedbin account gate

  @Test(arguments: [
    ["FEEDER_HEADLESS": "1"],
    ["XCODE_RUNNING_FOR_PREVIEWS": "1"],
  ])
  func headlessAndPreviewsUseNoAccount(environment: [String: String]) {
    #expect(!HeadlessMode.usesFeedbinAccount(in: environment))
  }

  @Test(arguments: [
    [:],
    ["FEEDER_HEADLESS": "0"],
    ["XCTestConfigurationFilePath": "/x"],
  ])
  func everyOtherLaunchUsesAnAccount(environment: [String: String]) {
    #expect(HeadlessMode.usesFeedbinAccount(in: environment))
  }

  // MARK: - One engine per launch mode

  @Test
  func productionLaunchChecksTheKeychainAccount() {
    let engine = AppLaunch.makeSyncEngine(environment: [:])
    #expect(engine.credentialStore is KeychainFeedbinCredentialStore)
    #expect(engine.account == .checking)
    #if os(macOS)
      #expect(engine.setupCompletion == .waitsForStart)
    #else
      #expect(engine.setupCompletion == .atOnce)
    #endif
  }

  // MARK: - Setup hold of the classification engine

  @Test(arguments: [
    [:],
    ["FEEDER_HEADLESS": "0"],
    ["XCTestConfigurationFilePath": "/x"],
  ])
  func productionClassificationStartsWithTheSetupHold(environment: [String: String]) {
    #expect(ClassificationEngine.make(environment: environment).currentHolds == [.setupIncomplete])
  }

  @Test(arguments: [
    ["FEEDER_HEADLESS": "1"],
    ["XCODE_RUNNING_FOR_PREVIEWS": "1"],
  ])
  func headlessAndPreviewClassificationCountAsSetUp(environment: [String: String]) {
    #expect(ClassificationEngine.make(environment: environment).currentHolds.isEmpty)
    #expect(AppLaunch.makeSyncEngine(environment: environment).isSetupComplete)
  }

  @Test
  func headlessLaunchNeverUsesAnAccount() {
    let engine = AppLaunch.makeSyncEngine(environment: ["FEEDER_HEADLESS": "1"])
    #expect(engine.credentialStore is MemoryFeedbinCredentialStore)
    #expect(engine.account == .unused)
  }

  @Test
  func previewEnginesNeverUseTheKeychain() {
    #expect(AppLaunch.makeSyncEngine(environment: ["XCODE_RUNNING_FOR_PREVIEWS": "1"]).account == .unused)

    let preview = SyncEngine.preview()
    #expect(preview.credentialStore is MemoryFeedbinCredentialStore)
    #expect(preview.account == .unused)
    #expect(SyncEngine.preview(account: .noAccount).account == .noAccount)
  }

  // MARK: - Store and bootstrap

  /// Each app keeps its store in its own Application Support folder.
  @Test
  func onDiskStoreIsFeederStoreInApplicationSupport() {
    let configuration = AppLaunch.makeStoreConfiguration(isStoredInMemoryOnly: false)

    #expect(!configuration.isStoredInMemoryOnly)
    #expect(configuration.url.lastPathComponent == "Feeder.store")
    #expect(
      configuration.url.deletingLastPathComponent().standardizedFileURL.path(percentEncoded: false)
        == URL.applicationSupportDirectory.standardizedFileURL.path(percentEncoded: false))
  }

  /// The bootstrap writes the seeded flag to `AppDefaults.current`, which is
  /// the isolated suite only on the headless host.
  @Test(.enabled(if: HeadlessMode.isEnabled))
  func bootstrapAttachesTheWriterAndReturnsBothActors() async throws {
    let isolatedDefaults = try IsolatedDefaults("LaunchGate")
    let container = try AppLaunch.openContainer(AppLaunch.makeStoreConfiguration(isStoredInMemoryOnly: true))
    let engine = SyncEngine(
      defaults: isolatedDefaults.defaults, credentialStore: MemoryFeedbinCredentialStore(), account: .unused
    ) { _ in InertFeedbinClient() }

    let phase = await AppLaunch.bootstrap(container: container, syncEngine: engine, classificationEngine: nil)

    guard case .ready(let store) = phase else {
      Issue.record("Expected a ready bootstrap, got \(phase)")
      return
    }
    #expect(engine.writer === store.writer)
  }
}
