import Foundation

// MARK: - Pure helpers shared between DataWriter and display layers

/// Strip HTML tags and decode entities to produce plain text.
nonisolated func stripHTMLToPlainText(_ html: String) -> String {
  guard !html.isEmpty else { return "" }
  var text = html.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
  text = text.replacingOccurrences(of: "&amp;", with: "&")
  text = text.replacingOccurrences(of: "&lt;", with: "<")
  text = text.replacingOccurrences(of: "&gt;", with: ">")
  text = text.replacingOccurrences(of: "&quot;", with: "\"")
  text = text.replacingOccurrences(of: "&#39;", with: "'")
  text = text.replacingOccurrences(of: "&nbsp;", with: " ")
  text = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
  return text.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// English ordinal suffix for a day-of-month number (1 → "st", 2 → "nd", 11 → "th", …).
nonisolated func ordinalSuffix(forDay day: Int) -> String {
  switch day {
  case 11, 12, 13: return "th"
  default:
    switch day % 10 {
    case 1: return "st"
    case 2: return "nd"
    case 3: return "rd"
    default: return "th"
    }
  }
}

/// Format the time of day for an article-list row. Built from value-type
/// components, so no shared mutable formatter exists.
nonisolated func formatEntryTime(_ date: Date) -> String {
  let components = Calendar.current.dateComponents([.hour, .minute], from: date)
  let hour = components.hour ?? 0
  let minute = components.minute ?? 0
  return String(format: "%02d.%02d", hour, minute)
}

/// The day that contains a date, seen from another instant.
nonisolated enum RelativeDay: Equatable, Sendable {
  case today
  case yesterday
}

/// Today or yesterday for the day that contains `date`, seen from `now` in
/// `calendar` and its time zone, or nil for any other day. The rule is
/// Foundation's `isDateInToday` and `isDateInYesterday` with `now` in place of
/// the clock: yesterday is the day that contains the instant 60 s before today
/// starts.
nonisolated func relativeDay(of date: Date, now: Date, calendar: Calendar) -> RelativeDay? {
  if calendar.isDate(date, inSameDayAs: now) { return .today }
  guard let today = calendar.dateInterval(of: .day, for: now) else { return nil }
  return calendar.isDate(date, inSameDayAs: today.start.addingTimeInterval(-60)) ? .yesterday : nil
}

/// "Today" or "Yesterday" for the day that contains `date`, seen from `now` in
/// `Calendar.current`, or nil for any other day.
private nonisolated func relativeDayName(for date: Date, now: Date) -> String? {
  switch relativeDay(of: date, now: now, calendar: .current) {
  case .today: "Today"
  case .yesterday: "Yesterday"
  case nil: nil
  }
}

/// Format a date for display, for example "Today, 5th Mar, 21:24", "Yesterday,
/// 4th Mar, 09:05", or "Monday, 2nd Mar, 18:30" in an English locale with a
/// 24-hour clock. `now` decides Today and Yesterday.
nonisolated func formatEntryDate(_ date: Date, now: Date = .now) -> String {
  let calendar = Calendar.current
  let time = date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
  let day = calendar.component(.day, from: date)
  let suffix = ordinalSuffix(forDay: day)
  let month = date.formatted(.dateTime.month(.abbreviated))
  let dayName = relativeDayName(for: date, now: now) ?? date.formatted(.dateTime.weekday(.wide))
  return "\(dayName), \(day)\(suffix) \(month), \(time)"
}

/// Extract display domain from a URL string, stripping the `www.` prefix.
/// e.g., "https://www.theverge.com/rss" → "theverge.com"
nonisolated func extractDomain(from urlString: String) -> String {
  guard let host = URL(string: urlString)?.host() else { return "" }
  return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
}

/// Hard cap for `rowExcerpt`, bounding the DTO's memory when a summary-less
/// article falls back to the full body. A data-size bound, not visual
/// truncation: the row's line limit governs what the user sees.
private nonisolated let rowExcerptMaxLength = 500

/// Row excerpt for the article list: the write-time `summaryPlainText`, or the
/// `plainText` fallback, trimmed and capped at `rowExcerptMaxLength`. A caller
/// that must not fault `plainText` passes "" for it when the summary is
/// non-empty.
nonisolated func rowExcerpt(summaryPlainText: String, plainText: String) -> String {
  let source = summaryPlainText.isEmpty ? plainText : summaryPlainText
  let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
  return String(trimmed.prefix(rowExcerptMaxLength))
}

/// Fallback initial for a feed's favicon slot: the feed title's first letter,
/// uppercased, or "?" when the feed or its title is absent.
nonisolated func feedInitial(from feedTitle: String?) -> String {
  guard let feedTitle, let first = feedTitle.first else { return "?" }
  return String(first).uppercased()
}

/// Format the article list's day-section label for the day that contains
/// `date`. `now` decides Today and Yesterday.
nonisolated func entryListSectionLabel(for date: Date, now: Date) -> String {
  if let dayName = relativeDayName(for: date, now: now) { return dayName }
  let weekday = date.formatted(.dateTime.weekday(.wide))
  let day = Calendar.current.component(.day, from: date)
  let month = date.formatted(.dateTime.month(.wide))
  let year = date.formatted(.dateTime.year())
  return "\(weekday) \(day). \(month) \(year)"
}

// Probe for the UI Checks start rule. Not for merge.
