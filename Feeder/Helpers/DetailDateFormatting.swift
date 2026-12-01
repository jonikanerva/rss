import Foundation

// MARK: - Shared Detail Date Formatting

/// Shared date formatting for the article detail surfaces. `nonisolated`, so
/// the HTML renderer can call it from a background task, and built from
/// value-type format styles so there is no mutable state to make `Sendable`.
enum DetailDateFormatting {
  nonisolated static func formatDate(_ date: Date) -> String {
    let posix = Locale(identifier: "en_US_POSIX")
    let weekday = date.formatted(.dateTime.weekday(.wide).locale(posix))
    let day = Calendar.current.component(.day, from: date)
    let month = date.formatted(.dateTime.month(.wide).locale(posix))
    let year = date.formatted(.dateTime.year(.defaultDigits).locale(posix))
    let time = date.formatted(
      .dateTime
        .hour(.twoDigits(amPM: .omitted))
        .minute(.twoDigits)
        .locale(posix)
    )
    return "\(weekday) \(day). \(month) \(year) at \(time)"
  }
}
