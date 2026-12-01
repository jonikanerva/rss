import SwiftUI

/// The iPhone app. It opens no store, reads no Keychain item, and starts no
/// network request.
@main
struct FeederiOSApp: App {
  var body: some Scene {
    WindowGroup {
      PlaceholderView()
    }
  }
}
