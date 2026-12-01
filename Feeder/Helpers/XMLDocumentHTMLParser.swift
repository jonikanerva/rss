#if os(macOS)
  import Foundation

  // MARK: - macOS front end

  /// Parse HTML with `XMLDocument` and its tidy option into a value tree.
  /// Returns `nil` when the parse fails. Its output is the stored output on
  /// macOS, so a change here needs a migration stage (`STACK.md` § 5).
  nonisolated func parseHTMLTreeWithXMLDocument(_ html: String) -> HTMLElement? {
    guard
      let document = try? XMLDocument(xmlString: html, options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever]),
      let body = (try? document.nodes(forXPath: "//body").first as? XMLElement) ?? document.rootElement()
    else { return nil }
    return makeHTMLElement(body)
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
