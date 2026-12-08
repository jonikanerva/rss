import SwiftData
import SwiftUI

/// Clears the article selection of the window when the engine reports that
/// the selected entry is deleted, for example by the retention purge that
/// another window started. A live `Entry` model must not outlive its row.
///
/// A leaf `View`, for the rule of `TimelineSyncSignalRouter`: the window body
/// must not read the per-page counter.
struct DeletedEntrySelectionGuard: View {
  @Environment(SyncEngine.self)
  private var syncEngine
  @Binding
  var selectedEntryID: PersistentIdentifier?

  var body: some View {
    Color.clear
      .frame(width: 0, height: 0)
      .accessibilityHidden(true)
      .onChange(of: syncEngine.lastPersistedPageVersion) {
        guard let id = selectedEntryID, syncEngine.isDeletedEntry(id) else { return }
        selectedEntryID = nil
      }
  }
}
