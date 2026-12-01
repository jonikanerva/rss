import Foundation

/// The choices of the Sync Schedule settings of both apps.
nonisolated enum SyncSchedule {
  /// Seconds between two periodic syncs.
  static let intervalChoices: [TimeInterval] = [60, 300, 900, 1800, 3600]
  /// Days of article history that the app keeps (`articleKeepDays`).
  static let keepDaysChoices = [1, 3, 7, 14, 30]

  /// The stored interval, limited to the range of the choices. No stored value
  /// gives 300 seconds.
  static func interval(in defaults: UserDefaults = AppDefaults.current) -> TimeInterval {
    defaults.double(forKey: syncIntervalUserDefaultsKey).clamped(to: 60...3600, default: 300)
  }

  /// The periodic sync reads the stored interval at its next start.
  static func storeInterval(_ seconds: TimeInterval, in defaults: UserDefaults = AppDefaults.current) {
    defaults.set(seconds, forKey: syncIntervalUserDefaultsKey)
  }

  static func intervalName(_ seconds: TimeInterval) -> String {
    let minutes = Int(seconds / 60)
    guard minutes % 60 != 0 else {
      let hours = minutes / 60
      return hours == 1 ? "1 hour" : "\(hours) hours"
    }
    return minutes == 1 ? "1 minute" : "\(minutes) minutes"
  }

  static func keepDaysName(_ days: Int) -> String {
    days == 1 ? "1 day" : "\(days) days"
  }
}

extension Double {
  /// Zero, the value of a missing `UserDefaults` key, gives `defaultValue`.
  nonisolated func clamped(to range: ClosedRange<Double>, default defaultValue: Double) -> Double {
    if self == 0 { return defaultValue }
    return min(max(self, range.lowerBound), range.upperBound)
  }
}
