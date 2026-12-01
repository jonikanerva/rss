import SwiftUI

struct PlaceholderView: View {
  var body: some View {
    ContentUnavailableView(
      "Feeder",
      systemImage: "newspaper",
      description: Text("This version of Feeder for iPhone does not show articles.")
    )
  }
}

#Preview {
  PlaceholderView()
}
