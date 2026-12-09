#if os(macOS)
  import Foundation

  // MARK: - macOS front end

  /// Parse HTML with `XMLDocument` and its tidy option into a value tree.
  /// A tree that nests too deep becomes one text node. Returns `nil` when the
  /// parse fails or when the source nests too deep to parse. Its output is the
  /// stored output on macOS, so a change here needs a migration stage
  /// (`STACK.md` § 5).
  nonisolated func parseHTMLTreeWithXMLDocument(_ html: String) -> HTMLElement? {
    guard sourceNesting(of: html, staysBelow: XMLDocumentLimit.sourceDepth) else { return nil }
    return parseHTMLTreeWithTidy(html)
  }

  /// `parseHTMLTreeWithXMLDocument` without the source scan. Call it only on
  /// source that the scan accepts, or on a thread with a large stack.
  nonisolated func parseHTMLTreeWithTidy(_ html: String) -> HTMLElement? {
    guard
      let document = try? XMLDocument(xmlString: html, options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever]),
      let body = (try? document.nodes(forXPath: "//body").first as? XMLElement) ?? document.rootElement()
    else { return nil }
    let tree = makeHTMLElement(body)
    guard elementDepth(of: tree) <= maximumBlockWalkerDepth else {
      let flatBody = plainTextBody(of: tree)
      releaseLevelByLevel(consume tree)
      return flatBody
    }
    return tree
  }

  nonisolated private enum XMLDocumentLimit {
    /// The tidy parse, and the release of its document, recurse once for each
    /// level of the tree and overflow a 512 KB thread stack on a deep tree.
    /// The scan cost estimates the tidy depth and proves no bound on it.
    static let sourceDepth = 255

    /// Elements that hold no content.
    static let voidTags: Set<String> = [
      "area", "base", "basefont", "bgsound", "br", "col", "embed", "frame", "hr", "img", "input", "isindex",
      "keygen", "link", "meta", "param", "source", "spacer", "track", "wbr",
    ]

    /// Elements that the scan does not count, as each document has them once.
    static let documentTags: Set<String> = ["html", "head", "body"]

    /// Inline elements. Tidy keeps an open inline element open across the end
    /// of the block that holds it.
    static let inlineTags: Set<String> = [
      "a", "abbr", "acronym", "b", "bdo", "big", "blink", "cite", "code", "del", "dfn", "em", "font", "i",
      "ins", "kbd", "label", "mark", "nobr", "q", "s", "samp", "small", "span", "strike", "strong", "sub",
      "sup", "time", "tt", "u", "var",
    ]

    /// Elements that an end tag of an element outside them does not close.
    static let scopeTags: Set<String> = [
      "applet", "caption", "html", "marquee", "object", "table", "td", "template", "th",
    ]

    /// Table elements. Their end tags close the other table elements up to the
    /// table that holds them.
    static let tableTags: Set<String> = ["caption", "table", "tbody", "td", "tfoot", "th", "thead", "tr"]
    static let tableScopeTags: Set<String> = ["html", "table", "template"]

    /// For each element whose end tag valid HTML can leave out, the open
    /// elements that its start tag closes. An end tag of an element that
    /// holds one of them closes it too. `optgroup` is not here: tidy nests an
    /// `optgroup` in an open `optgroup` and keeps it open past `</select>`.
    static let closedByStartTag: [String: Set<String>] = [
      "p": ["p"], "li": ["li"], "dt": ["dt", "dd"], "dd": ["dt", "dd"],
      "td": ["td", "th"], "th": ["td", "th"], "tr": ["tr", "td", "th"],
      "thead": ["thead", "tbody", "tfoot", "tr", "td", "th"], "tbody": ["thead", "tbody", "tfoot", "tr", "td", "th"],
      "tfoot": ["thead", "tbody", "tfoot", "tr", "td", "th"], "colgroup": ["colgroup"], "caption": ["caption"],
      "option": ["option"],
    ]
  }

  // MARK: - Source scan

  /// True when the cost of the open elements of `html` stays below `limit`.
  /// For valid HTML, the cost is the element depth of its tree, plus the
  /// count of open inline elements at each block element. The scan also
  /// counts the tags in comments and in script and style content, as tidy can
  /// read them as markup.
  nonisolated private func sourceNesting(of html: String, staysBelow limit: Int) -> Bool {
    var scanner = SourceScanner(bytes: Array(html.utf8))
    var openTags = OpenTags()
    while let tagStart = scanner.nextTagStart() {
      let isAfterCutTag = scanner.isTagCut
      scanner.isTagCut = false
      switch scanner.bytes[tagStart + 1] {
      case UInt8(ascii: "!"), UInt8(ascii: "?"):
        scanner.skipTag()
      case UInt8(ascii: "/"):
        if !isAfterCutTag {
          openTags.close(scanner.tagName(from: tagStart + 2))
        }
        scanner.skipTag()
      case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"):
        let name = scanner.tagName(from: tagStart + 1)
        let isSelfClosing = scanner.skipTag()
        guard !isSelfClosing else { continue }
        openTags.open(name)
        if openTags.cost >= limit { return false }
      default:
        continue
      }
    }
    return true
  }

  /// The open elements of the source scan, in the order of their start tags.
  /// Tidy opens each open inline element again inside a new block element, so
  /// a block element costs one level for itself and one for each open inline
  /// element.
  nonisolated private struct OpenTags {
    private var entries: [(name: String, cost: Int)] = []
    private var openInlineCount = 0
    private(set) var cost = 0

    mutating func open(_ name: String) {
      guard !XMLDocumentLimit.voidTags.contains(name), !XMLDocumentLimit.documentTags.contains(name) else { return }
      let isInline = XMLDocumentLimit.inlineTags.contains(name)
      if !isInline, entries.last?.name == "p" {
        removeLast()
      }
      if let closed = XMLDocumentLimit.closedByStartTag[name] {
        while let last = entries.last, closed.contains(last.name) {
          removeLast()
        }
      }
      append((name, isInline ? 1 : 1 + openInlineCount))
    }

    /// An inline end tag closes only its own element. Another end tag closes
    /// its element and the elements after it whose end tag valid HTML can
    /// leave out, and keeps the inline elements open. An end tag closes
    /// nothing past an open scope element or another element.
    mutating func close(_ name: String) {
      if name == "ruby", isRubyAnnotationOpen {
        removeLast()
      }
      let scope = XMLDocumentLimit.tableTags.contains(name) ? XMLDocumentLimit.tableScopeTags : XMLDocumentLimit.scopeTags
      guard let match = entries.lastIndex(where: { $0.name == name }),
        entries[(match + 1)...].allSatisfy({ entry in
          !scope.contains(entry.name)
            && (XMLDocumentLimit.inlineTags.contains(entry.name)
              || XMLDocumentLimit.closedByStartTag[entry.name] != nil)
        })
      else { return }
      if XMLDocumentLimit.inlineTags.contains(name) {
        cost -= entries.remove(at: match).cost
        openInlineCount -= 1
        return
      }
      let keptInline = entries[(match + 1)...].filter { XMLDocumentLimit.inlineTags.contains($0.name) }
      while entries.count > match {
        removeLast()
      }
      for entry in keptInline {
        append(entry)
      }
    }

    /// True when the last open element is an `rt` or an `rp` in a `ruby`.
    /// Tidy closes only such an annotation at `</ruby>`.
    private var isRubyAnnotationOpen: Bool {
      entries.count >= 2 && entries[entries.count - 2].name == "ruby"
        && ["rp", "rt"].contains(entries[entries.count - 1].name)
    }

    private mutating func append(_ entry: (name: String, cost: Int)) {
      entries.append(entry)
      cost += entry.cost
      if XMLDocumentLimit.inlineTags.contains(entry.name) { openInlineCount += 1 }
    }

    private mutating func removeLast() {
      let entry = entries.removeLast()
      cost -= entry.cost
      if XMLDocumentLimit.inlineTags.contains(entry.name) { openInlineCount -= 1 }
    }
  }

  /// Reads the source bytes forward. Each search starts at or after the
  /// previous one, so a byte that one search does not find is not searched
  /// again, and the scan stays linear in the source length.
  nonisolated private struct SourceScanner {
    let bytes: [UInt8]
    var position = 0
    /// True when the last tag ended at a `<` and not at a `>`.
    var isTagCut = false
    private var missingBytes: Set<UInt8> = []

    init(bytes: [UInt8]) {
      self.bytes = bytes
    }

    /// The index of the next `<` that has a byte after it. Moves past it.
    mutating func nextTagStart() -> Int? {
      guard let tagStart = bytes[position...].firstIndex(of: UInt8(ascii: "<")), tagStart + 1 < bytes.count else {
        return nil
      }
      position = tagStart + 1
      return tagStart
    }

    /// Moves past the `>` that ends the tag. A quoted attribute value can hold
    /// a `>` or a `<`. Returns true when a `/` comes before the `>`. A `<`
    /// outside a quoted value cuts the tag before it, so the scan counts the
    /// start tag that follows. Tidy can read the next tag as a part of the cut
    /// tag, so an end tag after a cut tag closes nothing. Without a closing
    /// quote, the tag ends at the next `>` or `<`.
    @discardableResult
    mutating func skipTag() -> Bool {
      var index = position
      var isAfterEquals = false
      while index < bytes.count {
        let byte = bytes[index]
        if byte == UInt8(ascii: ">") {
          position = index + 1
          return bytes[index - 1] == UInt8(ascii: "/")
        }
        if byte == UInt8(ascii: "<") {
          position = index
          isTagCut = true
          return false
        }
        if isAfterEquals, byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
          guard let valueEnd = nextIndex(of: byte, after: index) else { break }
          index = valueEnd + 1
          isAfterEquals = false
          continue
        }
        if byte == UInt8(ascii: "=") {
          isAfterEquals = true
        } else if !Self.isSpace(byte) {
          isAfterEquals = false
        }
        index += 1
      }
      let tagEnd =
        bytes[position...].firstIndex(where: { $0 == UInt8(ascii: ">") || $0 == UInt8(ascii: "<") }) ?? bytes.count
      isTagCut = bytes.indices.contains(tagEnd) && bytes[tagEnd] == UInt8(ascii: "<")
      position = isTagCut ? tagEnd : min(tagEnd + 1, bytes.count)
      return false
    }

    /// The index of the next `byte` after `start`. Remembers a byte that is
    /// missing, so a later search for it ends at once.
    private mutating func nextIndex(of byte: UInt8, after start: Int) -> Int? {
      guard !missingBytes.contains(byte), start + 1 < bytes.count,
        let found = bytes[(start + 1)...].firstIndex(of: byte)
      else {
        missingBytes.insert(byte)
        return nil
      }
      return found
    }

    /// The lowercased tag name that starts at `start`.
    func tagName(from start: Int) -> String {
      var end = start
      while end < bytes.count, Self.isTagNameByte(bytes[end]) {
        end += 1
      }
      return String(decoding: bytes[start..<end], as: UTF8.self).lowercased()
    }

    static func isSpace(_ byte: UInt8) -> Bool {
      byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") || byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r")
    }

    static func isTagNameByte(_ byte: UInt8) -> Bool {
      switch byte {
      case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
        UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: ":"):
        true
      default:
        false
      }
    }
  }

  /// Iterative, so the conversion adds no stack depth per nesting level to the
  /// recursive block walk.
  nonisolated private func makeHTMLElement(_ root: XMLElement) -> HTMLElement {
    var stack = [HTMLElementBuilder(root)]
    while true {
      let last = stack.count - 1
      guard let child = stack[last].nextChild() else {
        let element = stack.removeLast().build()
        guard let parent = stack.indices.last else { return element }
        stack[parent].children.append(.element(element))
        continue
      }
      if let childElement = child as? XMLElement {
        stack.append(HTMLElementBuilder(childElement))
      } else if child.kind == .text {
        stack[last].children.append(.text(child.stringValue ?? ""))
      } else {
        stack[last].children.append(.otherContent(child.stringValue ?? ""))
      }
    }
  }

  nonisolated private struct HTMLElementBuilder {
    let element: XMLElement
    let sourceChildren: [XMLNode]
    var nextIndex = 0
    var children: [HTMLNode] = []

    init(_ element: XMLElement) {
      self.element = element
      sourceChildren = element.children ?? []
    }

    mutating func nextChild() -> XMLNode? {
      guard nextIndex < sourceChildren.count else { return nil }
      defer { nextIndex += 1 }
      return sourceChildren[nextIndex]
    }

    func build() -> HTMLElement {
      let attributes = (element.attributes ?? []).map { ($0.name ?? "", $0.stringValue ?? "") }
      return HTMLElement(
        name: element.name ?? "",
        attributes: Dictionary(attributes, uniquingKeysWith: { first, _ in first }),
        children: children
      )
    }
  }
#endif
