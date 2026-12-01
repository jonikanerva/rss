import Foundation

// MARK: - Parsed HTML value tree

/// One node of a parsed HTML body. Each platform front end builds this tree,
/// and `parseHTMLToBlocks` walks it.
nonisolated enum HTMLNode: Sendable {
  case element(HTMLElement)
  case text(String)
  /// A comment or another node that is not text. Only `stringValue` reads it,
  /// as `XMLNode.stringValue` does on macOS.
  case otherContent(String)

  var stringValue: String {
    switch self {
    case .element(let element): element.stringValue
    case .text(let text), .otherContent(let text): text
    }
  }
}

nonisolated struct HTMLElement: Sendable {
  /// The tag name as the front end reports it. Compare it lowercased.
  let name: String
  /// Attribute values by attribute name. A missing value is an empty string.
  let attributes: [String: String]
  let children: [HTMLNode]

  /// The text of every descendant in document order, comments included.
  var stringValue: String {
    children.map(\.stringValue).joined()
  }
}

/// Free a tree one level at a time. A tree that is freed at once frees each
/// level in a nested call, and a deep tree then overflows a 512 KB thread stack.
nonisolated func releaseLevelByLevel(_ tree: consuming HTMLElement) {
  var pending = tree.children
  _ = consume tree
  while let node = pending.popLast() {
    if case .element(let element) = node {
      pending.append(contentsOf: element.children)
    }
  }
}
