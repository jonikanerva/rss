import Foundation
import SwiftData

/// The live `CloudSyncState` is whatever the latest `VersionedSchema`
/// declares. See `Entry.swift` for the typealias-to-latest pattern.
typealias CloudSyncState = FeederSchemaV5.CloudSyncState
