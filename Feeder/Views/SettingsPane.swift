import Foundation

/// A pane of the Settings window. The raw value is the stored identifier, so
/// renaming a case resets a stored pane to `default`.
nonisolated enum SettingsPane: String, Sendable {
  case account
  case appearance
  case sync
  case categories
  case classification

  static let userDefaultsKey = "settings_pane"
  static let `default`: Self = .account

  static func persist(_ pane: Self, in defaults: UserDefaults = AppDefaults.current) {
    defaults.set(pane.rawValue, forKey: userDefaultsKey)
  }
}

/// The context of a settings pane. The setup variant hides every control that
/// starts or reports work: no work starts before the setup is complete.
nonisolated enum SettingsPaneVariant: Sendable {
  case settings
  case setup

  /// The Settings window also uses the setup variant while the account phase
  /// belongs to the Set Up Feeder window.
  init(phase: FeedbinAccountPhase) {
    self = SetupWindowRoute(phase: phase) == .setup ? .setup : .settings
  }
}
