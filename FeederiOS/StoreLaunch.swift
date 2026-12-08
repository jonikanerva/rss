import Foundation
import OSLog
import SwiftData
import UIKit

private let logger = Logger(subsystem: "com.calmdonut.feeder", category: "App")

/// Tells whether the files that Feeder reads at launch are readable. The store,
/// the `UserDefaults` queues, and the Feedbin account item become readable at
/// the first unlock after a restart (`STACK.md § 9`).
struct ProtectedDataProbe {
  let isAvailable: @MainActor () -> Bool

  /// An in-memory store needs no protected file.
  static let alwaysAvailable = ProtectedDataProbe { true }

  /// `isProtectedDataAvailable` is false on every locked device, also after
  /// the first unlock. A locked device that reads the first byte of the store
  /// file is past its first unlock. Any failed read counts as unavailable.
  static func live(storeURL: URL) -> ProtectedDataProbe {
    ProtectedDataProbe {
      UIApplication.shared.isProtectedDataAvailable || canReadFirstByte(of: storeURL)
    }
  }

  nonisolated static func canReadFirstByte(of url: URL) -> Bool {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
    defer { try? handle.close() }
    return (try? handle.read(upToCount: 1))?.count == 1
  }
}

/// Owns the store open and the bootstrap of the iPhone app. The scene and the
/// background refresh share one owner, so a launch opens the store once and
/// runs one bootstrap, whichever starts first. Nothing opens the store while
/// protected data is unavailable: that open would fail and offer Start Over.
@MainActor
@Observable
final class StoreLaunch {
  let configuration: ModelConfiguration
  /// `nil` until the store opens. `StoreRecovery` sets the phase, and a failed
  /// open keeps every store file.
  private(set) var storePhase: StorePhase?
  private(set) var bootstrapPhase: BootstrapPhase = .pending

  @ObservationIgnored
  private let protectedData: ProtectedDataProbe
  @ObservationIgnored
  private let openStore: @MainActor (ModelConfiguration) -> StorePhase
  @ObservationIgnored
  private let startOverStore: @MainActor (ModelConfiguration) -> StorePhase
  @ObservationIgnored
  private let runBootstrap: @MainActor (ModelContainer) async -> BootstrapPhase
  /// The bootstrap of the current store open. A second caller waits for it.
  @ObservationIgnored
  private var bootstrapRun: Task<BootstrapPhase, Never>?

  init(
    configuration: ModelConfiguration,
    protectedData: ProtectedDataProbe,
    openStore: @escaping @MainActor (ModelConfiguration) -> StorePhase = AppLaunch.openStore,
    startOverStore: @escaping @MainActor (ModelConfiguration) -> StorePhase = AppLaunch.startOver,
    runBootstrap: @escaping @MainActor (ModelContainer) async -> BootstrapPhase
  ) {
    self.configuration = configuration
    self.protectedData = protectedData
    self.openStore = openStore
    self.startOverStore = startOverStore
    self.runBootstrap = runBootstrap
  }

  // MARK: - Store

  /// Opens the store once, synchronously on the main actor. Returns false, and
  /// opens nothing, while protected data is unavailable. A scene that
  /// waits calls it again when it becomes active, on an unlocked device.
  @discardableResult
  func openStoreIfAvailable() -> Bool {
    if storePhase != nil { return true }
    guard protectedData.isAvailable() else {
      logger.info("Store open waits for protected data")
      return false
    }
    storePhase = openStore(configuration)
    return true
  }

  func startOver() {
    bootstrapRun = nil
    bootstrapPhase = .pending
    storePhase = startOverStore(configuration)
  }

  // MARK: - Bootstrap

  /// Runs the bootstrap once for each store open and returns the store actors.
  /// Nil means that the store is not open or the bootstrap failed.
  func bootstrap() async -> StoreActors? {
    guard case .ready(let container) = storePhase else { return nil }
    let run =
      bootstrapRun
      ?? Task {
        let phase = await runBootstrap(container)
        bootstrapPhase = phase
        return phase
      }
    bootstrapRun = run
    guard case .ready(let store) = await run.value else { return nil }
    return store
  }
}
