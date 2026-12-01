import Foundation

/// The writer and the read-only reader of one store. `AppLaunch.bootstrap`
/// builds both on the same container. The Mac app passes them to the window.
nonisolated struct StoreActors: Sendable {
  let writer: DataWriter
  let reader: DataReader
}
