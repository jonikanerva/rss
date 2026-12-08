import SwiftUI

/// The system bottom toolbar of the scope list, the article list, and the
/// article view. Each screen fills the same three slots, so only the items
/// change between screens. An `EmptyView` slot adds no item.
struct FeederBottomBar<Leading: View, Center: View, Trailing: View>: ToolbarContent {
  let leading: Leading
  let center: Center
  let trailing: Trailing

  init(
    @ViewBuilder leading: () -> Leading, @ViewBuilder center: () -> Center, @ViewBuilder trailing: () -> Trailing
  ) {
    self.leading = leading()
    self.center = center()
    self.trailing = trailing()
  }

  var body: some ToolbarContent {
    if Leading.self != EmptyView.self {
      ToolbarItemGroup(placement: .bottomBar) { leading }
    }
    ToolbarSpacer(.flexible, placement: .bottomBar)
    ToolbarItemGroup(placement: .bottomBar) { center }
    ToolbarSpacer(.flexible, placement: .bottomBar)
    if Trailing.self != EmptyView.self {
      ToolbarItemGroup(placement: .bottomBar) { trailing }
    }
  }
}

extension View {
  /// Adds the bottom bar with a visible bar background, so the bar reads as
  /// one static bar also where the content scrolls under it.
  func feederBottomBar<Leading: View, Center: View, Trailing: View>(
    @ViewBuilder leading: () -> Leading, @ViewBuilder center: () -> Center, @ViewBuilder trailing: () -> Trailing
  ) -> some View {
    let bar = FeederBottomBar(leading: leading, center: center, trailing: trailing)
    return toolbar { bar }
      .toolbarBackgroundVisibility(.visible, for: .bottomBar)
  }
}
