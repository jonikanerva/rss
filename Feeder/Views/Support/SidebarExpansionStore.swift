import SwiftUI

extension SidebarCollapsedFolders {
  /// A `Binding<Bool>` for whether one folder is expanded, for
  /// `DisclosureGroup(isExpanded:)`. It reads and writes through the supplied
  /// outer binding.
  static func expansionBinding(
    for label: String,
    store: Binding<SidebarCollapsedFolders>
  ) -> Binding<Bool> {
    store[isExpanded: label]
  }
}
