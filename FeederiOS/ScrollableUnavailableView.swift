import SwiftUI

/// A full-screen state, such as `ContentUnavailableView`, that scrolls when its
/// text does not fit, for example at the largest Dynamic Type size. Content
/// that fits stays centred.
struct ScrollableUnavailableView<Content: View>: View {
  @ViewBuilder
  let content: Content

  var body: some View {
    GeometryReader { proxy in
      ScrollView {
        content
          .frame(maxWidth: .infinity, minHeight: proxy.size.height)
      }
    }
  }
}
