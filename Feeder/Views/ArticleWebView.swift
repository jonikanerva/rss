import SwiftUI
import WebKit

// MARK: - Bare-key routing

/// Where a bare keypress inside the article web view routes. `nonisolated`, so
/// the classifier below and its tests can use the `Equatable` conformance.
nonisolated enum BareKeyRoute: Equatable, Sendable {
  case j, k, r, b, m, c
}

/// Decides whether a key event is one of the app's bare-key shortcuts, with
/// shift allowed, or belongs to the web view. Any other modifier, any
/// non-matching character, and Tab, Escape and the mark-all-read chord all
/// return `nil`, so the event falls through to the superclass.
///
/// It lives in the interface layer because it speaks `NSEvent.ModifierFlags`,
/// and is `nonisolated` so the truth table is testable without AppKit plumbing.
nonisolated func bareKeyRoute(
  characters: String?,
  modifiers: NSEvent.ModifierFlags
) -> BareKeyRoute? {
  guard modifiers.intersection([.command, .option, .control]).isEmpty else {
    return nil
  }
  switch characters {
  case "j", "J": return .j
  case "k", "K": return .k
  case "r", "R": return .r
  case "b", "B": return .b
  case "m", "M": return .m
  case "c", "C": return .c
  default: return nil
  }
}

// MARK: - Bare-key forwarding web view

/// `WKWebView` subclass that routes the app's bare-key shortcuts to the same
/// actions the SwiftUI handlers use.
///
/// Once the user clicks into the article the web view is first responder, so
/// key events travel the AppKit responder chain and never reach SwiftUI. The
/// interception therefore lives in this wrapped adapter (`STACK.md § 2`). A
/// handled action consumes the event; anything else falls through, so
/// scrolling, selection and copy stay untouched. Tab, Escape and the
/// mark-all-read chord are not forwarded.
private final class BareKeyForwardingWebView: WKWebView {
  var bareKeyActions = BareKeyActions()

  override func keyDown(with event: NSEvent) {
    guard
      let route = bareKeyRoute(
        characters: event.characters, modifiers: event.modifierFlags)
    else {
      super.keyDown(with: event)
      return
    }
    let result: KeyPress.Result =
      switch route {
      case .j: bareKeyActions.onJ()
      case .k: bareKeyActions.onK()
      case .r: bareKeyActions.onR()
      case .b: bareKeyActions.onB()
      case .m: bareKeyActions.onM()
      case .c: bareKeyActions.onC()
      }
    if result != .handled {
      super.keyDown(with: event)
    }
  }
}

// MARK: - Article Web View

struct ArticleWebView: NSViewRepresentable {
  let entry: Entry
  /// Pre-rendered article HTML. The host computes it on a background task, so
  /// the sanitisation and template injection stay off MainActor.
  let renderedHTML: String
  /// A command with a new sequence scrolls the page by one page.
  let pageCommand: DetailPageCommand
  /// The same actions the SwiftUI handlers dispatch, forwarded into the AppKit
  /// subclass above so the shortcuts keep working while the web view is first
  /// responder.
  @Environment(\.bareKeyActions)
  private var bareKeyActions
  @Environment(ArticleWebConfiguration.self)
  private var webConfiguration

  func makeCoordinator() -> Coordinator {
    Coordinator(openLink: { NSWorkspace.shared.open($0) }, configuration: webConfiguration)
  }

  func makeNSView(context: Context) -> WKWebView {
    let config = context.coordinator.configuration.make()
    let webView = BareKeyForwardingWebView(frame: .zero, configuration: config)
    // The link preview stays off: `STACK.md § 8 → Article resources`.
    webView.allowsLinkPreview = false
    webView.bareKeyActions = bareKeyActions
    webView.navigationDelegate = context.coordinator
    context.coordinator.webView = webView
    // A new web view, for example after a view mode switch, does not run the
    // command that was current before it existed.
    context.coordinator.pageSequence = pageCommand.sequence
    return webView
  }

  func updateNSView(_ webView: WKWebView, context: Context) {
    // Refresh the forwarded actions before the reload guard below: the
    // environment rebuilds its closures even when the entry and HTML are
    // unchanged.
    (webView as? BareKeyForwardingWebView)?.bareKeyActions = bareKeyActions
    if context.coordinator.pageSequence != pageCommand.sequence {
      context.coordinator.pageSequence = pageCommand.sequence
      // The standard AppKit page actions scroll the page without a script,
      // and the web view keeps its own page size and animation.
      let action =
        switch pageCommand.direction {
        case .down: #selector(NSResponder.scrollPageDown(_:))
        case .up: #selector(NSResponder.scrollPageUp(_:))
        }
      webView.tryToPerform(action, with: nil)
    }
    // Re-load when the entry changes or the rendered HTML changes. Hashing the
    // HTML keeps the guard cheap: comparing the strings would allocate on every
    // diff.
    let entryID = entry.feedbinEntryID
    let htmlHash = renderedHTML.hashValue
    guard
      context.coordinator.currentEntryID != entryID
        || context.coordinator.currentHTMLHash != htmlHash
    else { return }
    context.coordinator.currentEntryID = entryID
    context.coordinator.currentHTMLHash = htmlHash

    context.coordinator.load(renderedHTML, baseURL: URL(string: entry.url))
  }

  // MARK: - Coordinator

  /// The shared coordinator. A user click on an http or https link opens the
  /// default browser.
  typealias Coordinator = ArticleWebCoordinator
}
