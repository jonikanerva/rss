import Foundation
import libxml2

// MARK: - libxml2 front end

/// Parse HTML with the libxml2 HTML parser from the SDK into a value tree, and
/// normalise the tree toward the output of `parseHTMLTreeWithXMLDocument`.
/// A tree that nests too deep becomes one text node. Returns `nil` when
/// libxml2 gives no body or can have dropped input. No pointer that libxml2
/// owns leaves this function.
nonisolated func parseHTMLTreeWithLibXML(_ html: String) -> HTMLElement? {
  _ = LibXML.initialization
  let source = LibXML.bodyPrefix + escapeStrayMarkup(Array(html.utf8))
  guard source.count < Int(Int32.max) else { return nil }
  let document = source.withUnsafeBufferPointer { bytes in
    bytes.withMemoryRebound(to: CChar.self) { chars in
      htmlReadMemory(chars.baseAddress, Int32(chars.count), nil, "UTF-8", LibXML.options)
    }
  }
  guard let document else { return nil }
  defer { xmlFreeDoc(document) }
  guard let body = findBodyNode(below: xmlDocGetRootElement(document)) else { return nil }
  let tree = makeHTMLElement(body)
  let treeDepth = elementDepth(of: tree)
  guard treeDepth < LibXML.parserDepthLimit else {
    releaseLevelByLevel(consume tree)
    return nil
  }
  guard treeDepth <= LibXML.maximumDepth else {
    let flatBody = plainTextBody(of: tree)
    releaseLevelByLevel(consume tree)
    return flatBody
  }
  let normalized = normalizedElement(tree)
  guard elementDepth(of: normalized) <= LibXML.maximumDepth else {
    let flatBody = plainTextBody(of: tree)
    releaseLevelByLevel(consume tree)
    releaseLevelByLevel(consume normalized)
    return flatBody
  }
  releaseLevelByLevel(consume tree)
  return normalized
}

nonisolated private enum LibXML {
  /// `xmlInitParser` must run once before the first parse on any thread.
  static let initialization: Void = xmlInitParser()

  static let bodyPrefix = Array("<html><body>".utf8)

  static let options = Int32(
    HTML_PARSE_RECOVER.rawValue | HTML_PARSE_NOERROR.rawValue | HTML_PARSE_NOWARNING.rawValue
      | HTML_PARSE_NONET.rawValue
  )

  /// The deepest element level below the body that the block walker gets,
  /// before and after the normalisation adds list levels. Keep it below the
  /// depth at which the recursive walker overflows a 512 KB thread stack in
  /// a Debug build.
  static let maximumDepth = 127

  /// libxml2 drops all input after 256 levels below the document root, which
  /// is this level below the body. A tree that reaches it can be incomplete.
  static let parserDepthLimit = 255
}

// MARK: - Input bytes

/// Repair the input where libxml2 and tidy disagree. Escape each `<` that
/// cannot start a tag: tidy keeps it as text, and libxml2 drops the text after
/// it. Read `</br>` as `<br>`, as tidy does. Drop NUL bytes, as tidy does.
nonisolated private func escapeStrayMarkup(_ bytes: [UInt8]) -> [UInt8] {
  var result: [UInt8] = []
  result.reserveCapacity(bytes.count)
  var index = 0
  while index < bytes.count {
    let byte = bytes[index]
    index += 1
    if byte == 0 { continue }
    guard byte == UInt8(ascii: "<") else {
      result.append(byte)
      continue
    }
    let next = index < bytes.count ? bytes[index] : 0
    if !isTagStart(next) {
      result.append(contentsOf: Array("&lt;".utf8))
      continue
    }
    result.append(byte)
    if isBreakEndTag(bytes, slashAt: index) {
      index += 1
    }
  }
  return result
}

nonisolated private func isTagStart(_ byte: UInt8) -> Bool {
  switch byte {
  case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
    UInt8(ascii: "/"), UInt8(ascii: "!"), UInt8(ascii: "?"):
    true
  default:
    false
  }
}

/// True for the `/br>` or `/br ` of an end tag `</br>`.
nonisolated private func isBreakEndTag(_ bytes: [UInt8], slashAt index: Int) -> Bool {
  guard index + 3 < bytes.count, bytes[index] == UInt8(ascii: "/") else { return false }
  let name = bytes[(index + 1)...(index + 2)].map { $0 | 0x20 }
  let end = bytes[index + 3]
  return name == Array("br".utf8)
    && (end == UInt8(ascii: ">") || end == UInt8(ascii: " ") || end == UInt8(ascii: "\t") || end == UInt8(ascii: "\n"))
}

// MARK: - libxml2 tree to value tree

nonisolated private func findBodyNode(below root: xmlNodePtr?) -> xmlNodePtr? {
  var pending: [xmlNodePtr] = root.map { [$0] } ?? []
  while let node = pending.popLast() {
    if node.pointee.type == XML_ELEMENT_NODE, nodeName(node) == "body" {
      return node
    }
    var child = node.pointee.children
    var children: [xmlNodePtr] = []
    while let current = child {
      children.append(current)
      child = current.pointee.next
    }
    pending.append(contentsOf: children.reversed())
  }
  return nil
}

/// Iterative, so the conversion adds no stack depth per nesting level.
nonisolated private func makeHTMLElement(_ root: xmlNodePtr) -> HTMLElement {
  var stack = [LibXMLElementBuilder(root)]
  while true {
    let last = stack.count - 1
    guard let child = stack[last].nextChild() else {
      let element = stack.removeLast().build()
      guard let parent = stack.indices.last else { return element }
      stack[parent].children.append(.element(element))
      continue
    }
    switch child.pointee.type {
    case XML_ELEMENT_NODE:
      stack.append(LibXMLElementBuilder(child))
    case XML_TEXT_NODE, XML_CDATA_SECTION_NODE:
      stack[last].children.append(.text(nodeContent(child)))
    case XML_COMMENT_NODE:
      stack[last].children.append(.otherContent(nodeContent(child)))
    default:
      break
    }
  }
}

/// The deepest element level below `root`. Iterative.
nonisolated private func elementDepth(of root: HTMLElement) -> Int {
  var deepest = 0
  var pending: [(HTMLElement, Int)] = [(root, 0)]
  while let (element, level) = pending.popLast() {
    deepest = max(deepest, level)
    for case .element(let child) in element.children {
      pending.append((child, level + 1))
    }
  }
  return deepest
}

nonisolated private struct LibXMLElementBuilder {
  let node: xmlNodePtr
  var nextNode: xmlNodePtr?
  var children: [HTMLNode] = []

  init(_ node: xmlNodePtr) {
    self.node = node
    nextNode = node.pointee.children
  }

  mutating func nextChild() -> xmlNodePtr? {
    defer { nextNode = nextNode?.pointee.next }
    return nextNode
  }

  func build() -> HTMLElement {
    var attributes: [String: String] = [:]
    var attribute = node.pointee.properties
    while let current = attribute {
      if let name = current.pointee.name {
        let key = String(cString: name)
        if attributes[key] == nil {
          attributes[key] = textContent(of: current.pointee.children)
        }
      }
      attribute = current.pointee.next
    }
    return HTMLElement(name: nodeName(node), attributes: attributes, children: children)
  }
}

nonisolated private func nodeName(_ node: xmlNodePtr) -> String {
  node.pointee.name.map { String(cString: $0) } ?? ""
}

nonisolated private func nodeContent(_ node: xmlNodePtr) -> String {
  node.pointee.content.map { String(cString: $0) } ?? ""
}

nonisolated private func textContent(of first: xmlNodePtr?) -> String {
  var result = ""
  var node = first
  while let current = node {
    result += nodeContent(current)
    node = current.pointee.next
  }
  return result
}
