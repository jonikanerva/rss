import Foundation

/// Persists which sidebar folders the user has collapsed.
///
/// It stores the collapsed labels, not the expanded ones, so the empty default
/// means every folder is expanded and a newly synced folder is visible without
/// the user touching Settings.
///
/// One storage key holds a JSON array of labels, so renaming or deleting a
/// folder needs no cleanup: a stale label in the set is inert.
nonisolated struct SidebarCollapsedFolders: RawRepresentable, Equatable, Sendable {
  var labels: Set<String>

  var rawValue: String {
    let sorted = labels.sorted()
    guard let data = try? JSONEncoder().encode(sorted),
      let json = String(data: data, encoding: .utf8)
    else { return "[]" }
    return json
  }

  init(labels: Set<String> = []) {
    self.labels = labels
  }

  init?(rawValue: String) {
    guard let data = rawValue.data(using: .utf8),
      let decoded = try? JSONDecoder().decode([String].self, from: data)
    else { return nil }
    self.labels = Set(decoded)
  }

  /// Whether one folder is expanded. A binding to the store gives a
  /// `Binding<Bool>` for `DisclosureGroup(isExpanded:)` through this key path.
  subscript(isExpanded label: String) -> Bool {
    get { !contains(label) }
    set { set(label, collapsed: !newValue) }
  }

  func contains(_ label: String) -> Bool {
    labels.contains(label)
  }

  mutating func set(_ label: String, collapsed: Bool) {
    if collapsed {
      labels.insert(label)
    } else {
      labels.remove(label)
    }
  }
}
