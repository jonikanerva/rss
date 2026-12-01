import Foundation

// MARK: - Normalisation toward the macOS tidy tree

/// Rewrite a libxml2 tree so that the block walker gives the same blocks as for
/// the tidy tree of `parseHTMLTreeWithXMLDocument`. Each rule copies one tidy
/// behaviour that the parity tests pin. Recursive; the libxml2 front end
/// bounds the depth.
nonisolated func normalizedElement(_ element: HTMLElement) -> HTMLElement {
  let nodes = normalizedNodes(element, isInPre: false)
  guard nodes.count == 1, case .element(let result) = nodes[0] else {
    return HTMLElement(name: element.name, attributes: [:], children: nodes)
  }
  return result
}

nonisolated private enum TidyTags {
  /// Elements that tidy keeps. Tidy unwraps every other element: it drops the
  /// tag and keeps the children, for example `nav`, `section`, `svg`, `video`,
  /// and custom elements.
  static let kept: Set<String> = [
    "a", "abbr", "acronym", "address", "applet", "area", "b", "basefont", "bdo", "big", "blink",
    "blockquote", "body", "br", "button", "caption", "center", "cite", "code", "col", "colgroup",
    "comment", "dd", "del", "dfn", "dir", "div", "dl", "dt", "em", "embed", "fieldset", "font", "form",
    "frame", "frameset", "h1", "h2", "h3", "h4", "h5", "h6", "head", "hr", "html", "i", "iframe",
    "ilayer", "img", "input", "ins", "isindex", "kbd", "keygen", "label", "layer", "legend", "li",
    "listing", "map", "marquee", "menu", "multicol", "nobr", "noembed", "noframes", "nolayer",
    "noscript", "object", "ol", "p", "plaintext", "pre", "q", "rb", "rp", "rt", "rtc", "ruby", "s",
    "samp", "script", "select", "server", "small", "spacer", "span", "strike", "strong", "sub", "sup", "table", "tbody", "td", "textarea",
    "tfoot", "th", "thead", "title", "tr", "tt", "u",
    "ul", "var", "wbr", "xmp",
  ]

  /// Elements that tidy removes with their content.
  static let removed: Set<String> = ["style"]

  /// Inline elements whose leading and trailing space tidy moves outside the
  /// element.
  static let spaceMoving: Set<String> = [
    "a", "abbr", "acronym", "b", "bdo", "big", "blink", "cite", "code", "comment", "del", "dfn", "em",
    "font", "i", "ilayer", "ins", "kbd", "label", "legend", "marquee", "nobr", "noembed", "q", "rb",
    "rp", "rt", "rtc", "ruby", "s", "samp", "small", "span", "strike", "strong", "sub", "sup", "tt",
    "u", "var",
  ]

  /// Elements whose leading space tidy drops and whose trailing space tidy
  /// moves outside the element.
  static let trailingSpaceMoving: Set<String> = [
    "applet", "button", "iframe", "map", "nolayer", "noscript", "object",
  ]

  /// Elements around which tidy drops the adjacent spaces of the texts beside
  /// them, as it starts a new line there.
  static let lineBreaking: Set<String> = [
    "address", "blockquote", "br", "caption", "center", "col", "colgroup", "dd", "dir", "div", "dl", "dt",
    "fieldset", "form", "h1", "h2", "h3", "h4", "h5", "h6", "hr", "li", "listing", "menu", "multicol",
    "noframes", "ol", "p", "plaintext", "pre", "table", "tbody", "td", "tfoot", "th", "thead", "tr", "ul",
    "xmp",
  ]

  static let lists: Set<String> = ["ul", "ol", "dir", "menu"]

  /// Elements that tidy reads as empty. libxml2 does not know some of them,
  /// for example `wbr`, and nests the following content inside them.
  static let void: Set<String> = [
    "area", "base", "basefont", "br", "col", "embed", "hr", "img", "input", "isindex", "keygen", "link",
    "meta", "param", "source", "spacer", "track", "wbr",
  ]
}

/// The nodes that replace `element` in its parent.
nonisolated private func normalizedNodes(_ element: HTMLElement, isInPre: Bool) -> [HTMLNode] {
  let name = element.name.lowercased()
  guard !TidyTags.removed.contains(name) else { return [] }
  let isPre = isInPre || name == "pre"
  var children: [HTMLNode] = []
  for child in element.children {
    switch child {
    case .element(let childElement):
      children.append(contentsOf: normalizedNodes(childElement, isInPre: isPre))
    case .text(let text):
      children.append(.text(isPre ? preformattedText(text) : collapsedWhitespace(text)))
    case .otherContent:
      children.append(child)
    }
  }
  children = isPre ? children : spacedInlineFlow(children)
  if name == "pre" {
    children = tidyPreText(children)
  }
  guard TidyTags.kept.contains(name) else { return children }

  // Content that tidy places after the element instead of inside it.
  var followingNodes: [HTMLNode] = []
  if TidyTags.void.contains(name) {
    followingNodes = children
    children = []
  }
  var normalizedName = element.name
  if TidyTags.lists.contains(name) {
    if children.contains(where: { $0.isElement(named: "li") }) {
      children = itemsWrappingLooseContent(children)
      if name == "dir" || name == "menu" { normalizedName = "ul" }
    } else {
      normalizedName = "div"
    }
  } else {
    children = listsWrappingStrayItems(children)
  }
  if name == "p", let blockIndex = children.firstIndex(where: \.isParagraphEnding) {
    // HTML ends an open `p` at a block element. libxml2 does not, when an
    // HTML5 element that it does not know holds the block.
    followingNodes = Array(children[blockIndex...])
    children = Array(children[..<blockIndex])
  }
  if name == "br" || name == "hr" {
    // Tidy gives these elements a newline child, which `stringValue` reads.
    children = [.text("\n")]
  }
  let normalized = HTMLElement(
    name: normalizedName,
    attributes: tidyAttributes(element.attributes),
    children: children
  )
  guard !isPre else { return [.element(normalized)] + followingNodes }
  if TidyTags.spaceMoving.contains(name) {
    return movingEdgeSpaces(out: normalized, keepsLeadingSpace: true) + followingNodes
  }
  if TidyTags.trailingSpaceMoving.contains(name) {
    return movingEdgeSpaces(out: normalized, keepsLeadingSpace: false) + followingNodes
  }
  return [.element(normalized)] + followingNodes
}

// MARK: - Plain text

/// A body with the text of `element` as one text node, for a tree too deep for
/// the block walker. Leaves out script and style text and comments, and puts a
/// space at the edges of each block element. Iterative.
nonisolated func plainTextBody(of element: HTMLElement) -> HTMLElement {
  enum Step {
    case node(HTMLNode)
    case blockEdge
  }
  var text = ""
  var pending: [Step] = element.children.reversed().map { .node($0) }
  while let step = pending.popLast() {
    switch step {
    case .blockEdge:
      text += " "
    case .node(.text(let value)):
      text += value
    case .node(.otherContent):
      break
    case .node(.element(let child)):
      let name = child.name.lowercased()
      guard name != "script", !TidyTags.removed.contains(name) else { continue }
      let isBlock = TidyTags.lineBreaking.contains(name)
      if isBlock { pending.append(.blockEdge) }
      pending.append(contentsOf: child.children.reversed().map { .node($0) })
      if isBlock { text += " " }
    }
  }
  let collapsed = collapsedWhitespace(text).trimmingCharacters(in: .whitespaces)
  return HTMLElement(name: "body", attributes: [:], children: collapsed.isEmpty ? [] : [.text(collapsed)])
}

// MARK: - Whitespace

/// Collapse each run of ASCII whitespace into one space. Keep the scalar loop:
/// a regular expression is too slow for a large article.
nonisolated private func collapsedWhitespace(_ text: String) -> String {
  var result = String.UnicodeScalarView()
  var isAfterSpace = false
  for scalar in text.unicodeScalars {
    if isASCIIWhitespace(scalar) {
      if !isAfterSpace { result.append(" ") }
      isAfterSpace = true
    } else {
      result.append(scalar)
      isAfterSpace = false
    }
  }
  return String(result)
}

/// Tidy writes each line end in `pre` as a line feed and each no-break space
/// as a space.
nonisolated private func preformattedText(_ text: String) -> String {
  var result = String.UnicodeScalarView()
  var isAfterCarriageReturn = false
  for scalar in text.unicodeScalars {
    defer { isAfterCarriageReturn = scalar == "\r" }
    switch scalar {
    case "\r": result.append("\n")
    case "\n" where isAfterCarriageReturn: break
    case "\u{00A0}": result.append(" ")
    default: result.append(scalar)
    }
  }
  return String(result)
}

nonisolated private func isASCIIWhitespace(_ scalar: Unicode.Scalar) -> Bool {
  switch scalar {
  case " ", "\t", "\n", "\r", "\u{0C}": true
  default: false
  }
}

/// Tidy keeps one space between two texts, and no space beside a line break or
/// a block element.
nonisolated private func spacedInlineFlow(_ nodes: [HTMLNode]) -> [HTMLNode] {
  var result: [HTMLNode] = []
  var isAfterBreak = false
  for node in nodes {
    switch node {
    case .text(var text):
      if isAfterBreak || result.last?.textEndsWithSpace == true {
        text = String(text.drop(while: { $0 == " " }))
      }
      if text.isEmpty { continue }
      isAfterBreak = false
      result.append(.text(text))
    case .element(let element) where TidyTags.lineBreaking.contains(element.name.lowercased()):
      while case .text(let previous) = result.last, previous.hasSuffix(" ") {
        result.removeLast()
        let trimmed = String(previous.dropLast())
        if !trimmed.isEmpty { result.append(.text(trimmed)) }
      }
      result.append(node)
      isAfterBreak = true
    case .element:
      isAfterBreak = false
      result.append(node)
    case .otherContent:
      result.append(node)
    }
  }
  return result
}

/// Move one leading and one trailing space of an inline element to its parent.
/// Tidy removes an inline element that has no children left.
nonisolated private func movingEdgeSpaces(out element: HTMLElement, keepsLeadingSpace: Bool) -> [HTMLNode] {
  var children = element.children
  var hasLeadingSpace = false
  var hasTrailingSpace = false
  if case .text(let first) = children.first, first.hasPrefix(" ") {
    hasLeadingSpace = keepsLeadingSpace
    children[0] = .text(String(first.dropFirst()))
  }
  if case .text(let last) = children.last, last.hasSuffix(" ") {
    hasTrailingSpace = true
    children[children.count - 1] = .text(String(last.dropLast()))
  }
  children.removeAll { $0.isEmptyText }
  var result: [HTMLNode] = hasLeadingSpace ? [.text(" ")] : []
  if !children.isEmpty {
    result.append(.element(HTMLElement(name: element.name, attributes: element.attributes, children: children)))
  }
  if hasTrailingSpace, !(children.isEmpty && hasLeadingSpace) {
    result.append(.text(" "))
  }
  return result
}

/// Tidy drops the newline that follows `<pre>`. When the `pre` holds text of
/// its own, tidy ends it with a newline, also after a last element or comment.
nonisolated private func tidyPreText(_ nodes: [HTMLNode]) -> [HTMLNode] {
  var result = nodes
  if case .text(let first) = result.first, first.hasPrefix("\n") {
    result[0] = .text(String(first.dropFirst()))
  }
  if case .text(let last) = result.last {
    result[result.count - 1] = .text(last + "\n")
  } else if result.contains(where: { !$0.isEmptyText && $0.isText }) {
    result.append(.text("\n"))
  }
  return result
}

// MARK: - Lists

/// Tidy wraps each run of content that is not an `li` inside a list in an `li`.
nonisolated private func itemsWrappingLooseContent(_ nodes: [HTMLNode]) -> [HTMLNode] {
  var result: [HTMLNode] = []
  var run: [HTMLNode] = []
  func closeRun() {
    if run.contains(where: \.isVisibleContent) {
      result.append(.element(HTMLElement(name: "li", attributes: [:], children: run)))
    } else {
      result.append(contentsOf: run)
    }
    run = []
  }
  for node in nodes {
    if node.isElement(named: "li") {
      closeRun()
      result.append(node)
    } else {
      run.append(node)
    }
  }
  closeRun()
  return result
}

/// Tidy wraps each run of `li` elements outside a list in a `ul`. Blank text
/// between the items stays inside the run.
nonisolated private func listsWrappingStrayItems(_ nodes: [HTMLNode]) -> [HTMLNode] {
  guard nodes.contains(where: { $0.isElement(named: "li") }) else { return nodes }
  var result: [HTMLNode] = []
  var items: [HTMLNode] = []
  var blanks: [HTMLNode] = []
  func closeItems() {
    if !items.isEmpty {
      result.append(.element(HTMLElement(name: "ul", attributes: [:], children: items)))
    }
    result.append(contentsOf: blanks)
    items = []
    blanks = []
  }
  for node in nodes {
    if node.isElement(named: "li") {
      items.append(contentsOf: blanks)
      blanks = []
      items.append(node)
    } else if !items.isEmpty, !node.isVisibleContent {
      blanks.append(node)
    } else {
      closeItems()
      result.append(node)
    }
  }
  closeItems()
  return result
}

// MARK: - Attributes

nonisolated private func tidyAttributes(_ attributes: [String: String]) -> [String: String] {
  Dictionary(
    uniqueKeysWithValues: attributes.map { name, value in
      let lowercasedName = name.lowercased()
      let isURL = lowercasedName == "href" || lowercasedName == "src"
      return (name, isURL ? tidyURL(value) : collapsedWhitespace(value))
    }
  )
}

/// Tidy drops line breaks and form feeds in a URL, collapses spaces and tabs,
/// trims the URL, writes `\` as `/`, and percent-encodes space, `<`, `>`, and
/// every non-ASCII character as UTF-8.
nonisolated private func tidyURL(_ value: String) -> String {
  var collapsed: [Unicode.Scalar] = []
  var isAfterSpace = false
  for scalar in value.unicodeScalars {
    switch scalar {
    case "\n", "\r", "\u{0C}":
      isAfterSpace = false
    case " ", "\t":
      if !isAfterSpace { collapsed.append(" ") }
      isAfterSpace = true
    default:
      collapsed.append(scalar)
      isAfterSpace = false
    }
  }
  let trimmed = collapsed.drop(while: { $0 == " " }).reversed().drop(while: { $0 == " " }).reversed()
  var result = ""
  for scalar in trimmed {
    switch scalar {
    case " ", "<", ">":
      appendPercentEncoded(scalar, to: &result)
    case "\\":
      result.append("/")
    default:
      if scalar.isASCII {
        result.unicodeScalars.append(scalar)
      } else {
        appendPercentEncoded(scalar, to: &result)
      }
    }
  }
  return result
}

nonisolated private func appendPercentEncoded(_ scalar: Unicode.Scalar, to result: inout String) {
  let hexDigits = Array("0123456789ABCDEF")
  for byte in String(scalar).utf8 {
    result.append("%")
    result.append(hexDigits[Int(byte >> 4)])
    result.append(hexDigits[Int(byte & 0x0F)])
  }
}

// MARK: - Node queries

extension HTMLNode {
  nonisolated fileprivate func isElement(named name: String) -> Bool {
    guard case .element(let element) = self else { return false }
    return element.name.lowercased() == name
  }

  /// A block element, which ends an open `p`.
  nonisolated fileprivate var isParagraphEnding: Bool {
    guard case .element(let element) = self else { return false }
    let name = element.name.lowercased()
    return name != "br" && TidyTags.lineBreaking.contains(name)
  }

  nonisolated fileprivate var isText: Bool {
    guard case .text = self else { return false }
    return true
  }

  nonisolated fileprivate var isEmptyText: Bool {
    guard case .text(let text) = self else { return false }
    return text.isEmpty
  }

  nonisolated fileprivate var textEndsWithSpace: Bool {
    guard case .text(let text) = self else { return false }
    return text.hasSuffix(" ")
  }

  /// An element, or text that is not blank.
  nonisolated fileprivate var isVisibleContent: Bool {
    switch self {
    case .element: true
    case .text(let text): !text.allSatisfy(\.isWhitespace)
    case .otherContent: false
    }
  }
}
