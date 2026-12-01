import SwiftUI

extension View {
  /// Asks whether to reclassify the existing articles with `target` while
  /// `target` is not nil, with the copy of the Mac prompt. `onDismiss` runs
  /// when the alert closes, also after Reclassify.
  func reclassificationAlert(
    target: String?, onReclassify: @escaping () -> Void, onDismiss: @escaping () -> Void
  ) -> some View {
    alert(
      "Reclassify Articles?",
      isPresented: Binding(get: { target != nil }, set: { if !$0 { onDismiss() } }),
      presenting: target
    ) { _ in
      Button("Reclassify", role: .destructive, action: onReclassify)
      Button("Cancel", role: .cancel) {}
    } message: { target in
      Text("Reclassify existing articles with \(target)? This replaces their category assignments.")
    }
  }
}

// MARK: - Previews

#Preview("Reclassify Prompt") {
  NavigationStack {
    Form {}
      .navigationTitle("Classification")
  }
  .reclassificationAlert(target: "JEV through Vercel AI Gateway", onReclassify: {}, onDismiss: {})
}
