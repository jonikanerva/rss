import Foundation
import OSLog

// MARK: - HTML to ArticleBlock conversion

private enum HTMLConstants {
  nonisolated static let logger = Logger(subsystem: "com.calmdonut.feeder", category: "HTMLToBlocks")

  /// Tags that are known-safe to skip silently (no content loss).
  nonisolated static let knownSkipTags: Set<String> = [
    "script", "style", "noscript", "nav", "footer", "header",
    "aside", "form", "iframe", "svg", "video", "audio", "button",
    "input", "select", "textarea", "label", "fieldset", "legend",
    "meta", "link", "head", "title", "colgroup", "col", "caption",
    "table", "thead", "tbody", "tfoot", "tr", "td", "th",
  ]

  /// Tags that are transparent containers — recurse into children at block level.
  nonisolated static let containerTags: Set<String> = [
    "div", "section", "article", "main", "figure", "figcaption",
    "dl", "dd", "dt", "details", "summary", "center",
  ]

  /// Inline formatting tags — handled inside extractInlineMarkdown,
  /// and also treated as implicit paragraphs when they appear at block level.
  nonisolated static let inlineTags: Set<String> = [
    "strong", "b", "em", "i", "a", "code", "br", "img", "span",
    "sub", "sup", "mark", "del", "s", "small", "abbr", "time",
    "cite", "q", "dfn", "var", "samp", "kbd", "wbr", "u",
    "strike", "ins", "address",
  ]
}

/// Convert an HTML string into structured article blocks.
/// Falls back to a single paragraph with stripped text when the parse fails or
/// gives no blocks.
nonisolated func parseHTMLToBlocks(_ html: String) -> [ArticleBlock] {
  guard !html.isEmpty else { return [] }
  #if os(macOS)
    return makeArticleBlocks(fromBody: parseHTMLTreeWithXMLDocument(html), html: html)
  #else
    return makeArticleBlocks(fromBody: parseHTMLTreeWithLibXML(html), html: html)
  #endif
}

/// The deepest element level below the body that the block walker gets. Each
/// front end gives a deeper body as one text node (`plainTextBody`). Keep it
/// below the depth at which the recursive walker overflows a 512 KB thread
/// stack in a Debug build.
nonisolated let maximumBlockWalkerDepth = 127

/// The deepest element level below `root`. Iterative.
nonisolated func elementDepth(of root: HTMLElement) -> Int {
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

/// Walk a parsed body into blocks, and free the body. `html` is the source of
/// the fallback.
nonisolated func makeArticleBlocks(fromBody body: consuming HTMLElement?, html: String) -> [ArticleBlock] {
  guard let root = consume body else { return fallbackBlocks(html) }
  var blocks: [ArticleBlock] = []
  walkChildren(of: root, into: &blocks)
  releaseLevelByLevel(consume root)
  return blocks.isEmpty ? fallbackBlocks(html) : blocks
}

// MARK: - DOM walking

nonisolated private func walkChildren(of element: HTMLElement, into blocks: inout [ArticleBlock]) {
  for child in element.children {
    switch child {
    case .element(let el):
      processElement(el, into: &blocks)
    case .text(let text):
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty {
        blocks.append(.paragraph(text: trimmed))
      }
    case .otherContent:
      break
    }
  }
}

nonisolated private func processElement(_ element: HTMLElement, into blocks: inout [ArticleBlock]) {
  let tag = element.name.lowercased()

  switch tag {
  // Block content tags
  case "p":
    let text = extractInlineMarkdown(from: element)
    if !text.isEmpty {
      blocks.append(.paragraph(text: text))
    }

  case "h1", "h2", "h3", "h4", "h5", "h6":
    let level = tag.last.flatMap { Int(String($0)) } ?? 2
    let text = extractInlineMarkdown(from: element)
    if !text.isEmpty {
      blocks.append(.heading(level: level, text: text))
    }

  case "img":
    if let src = element.attributes["src"], !src.isEmpty {
      let alt = element.attributes["alt"] ?? ""
      blocks.append(.image(url: src, alt: alt))
    }

  case "ul":
    let items = extractListItems(from: element)
    if !items.isEmpty {
      blocks.append(.list(ordered: false, items: items))
    }

  case "ol":
    let items = extractListItems(from: element)
    if !items.isEmpty {
      blocks.append(.list(ordered: true, items: items))
    }

  case "blockquote":
    // Blockquote may contain <p> children — walk them as sub-blocks
    // and join their text with newlines for a single blockquote.
    var subBlocks: [ArticleBlock] = []
    walkChildren(of: element, into: &subBlocks)
    let text = subBlocks.compactMap { block in
      switch block {
      case .paragraph(let t), .heading(_, let t), .blockquote(let t):
        return t
      case .list(_, let items):
        return items.joined(separator: "\n")
      default:
        return nil
      }
    }.joined(separator: "\n\n")
    if !text.isEmpty {
      blocks.append(.blockquote(text: text))
    }

  case "pre":
    let code = element.stringValue
    if !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      blocks.append(.codeBlock(code: code))
    }

  case "hr":
    blocks.append(.divider)

  case "br":
    break

  default:
    // Containers — recurse into children
    if HTMLConstants.containerTags.contains(tag) {
      walkChildren(of: element, into: &blocks)
      return
    }

    // Inline tags at block level (e.g. <strong>text</strong> without <p> wrapper)
    // — treat as an implicit paragraph
    if HTMLConstants.inlineTags.contains(tag) {
      let text = extractInlineMarkdown(from: element)
      if !text.isEmpty {
        blocks.append(.paragraph(text: text))
      }
      return
    }

    // Known skip tags — silently ignore
    if HTMLConstants.knownSkipTags.contains(tag) {
      return
    }

    // Unknown tag — skip and log for debugging
    HTMLConstants.logger.debug("Skipping unknown HTML tag: <\(tag)>")
  }
}

// MARK: - Inline Markdown extraction

/// Recursively extracts text from an element, converting inline HTML tags
/// to Markdown syntax (bold, italic, links, inline code).
/// Block-level tags encountered inline (e.g. <p> inside <blockquote>)
/// are recursed into transparently.
nonisolated private func extractInlineMarkdown(from element: HTMLElement) -> String {
  var result = ""
  for child in element.children {
    switch child {
    case .text(let text):
      result += text
    case .otherContent:
      break
    case .element(let el):
      let tag = el.name.lowercased()
      switch tag {
      case "strong", "b":
        let inner = extractInlineMarkdown(from: el)
        if !inner.isEmpty { result += "**\(inner)**" }
      case "em", "i":
        let inner = extractInlineMarkdown(from: el)
        if !inner.isEmpty { result += "*\(inner)*" }
      case "strike", "s", "del":
        let inner = extractInlineMarkdown(from: el)
        if !inner.isEmpty { result += "~~\(inner)~~" }
      case "ins", "u":
        // No standard Markdown for underline — render as plain text
        result += extractInlineMarkdown(from: el)
      case "a":
        let inner = extractInlineMarkdown(from: el)
        let href = el.attributes["href"] ?? ""
        if !inner.isEmpty, !href.isEmpty {
          result += "[\(inner)](\(href))"
        } else {
          result += inner
        }
      case "code":
        let inner = el.stringValue
        if !inner.isEmpty { result += "`\(inner)`" }
      case "br":
        result += "\n"
      case "img":
        if let src = el.attributes["src"], !src.isEmpty {
          let alt = el.attributes["alt"] ?? ""
          result += "![\(alt)](\(src))"
        }
      default:
        // Block tags appearing inline (e.g. <p> inside <li>, <ul> inside <blockquote>)
        // and other inline/container tags — recurse transparently
        if HTMLConstants.inlineTags.contains(tag)
          || HTMLConstants.containerTags.contains(tag)
          || isBlockContentTag(tag)
        {
          result += extractInlineMarkdown(from: el)
        } else if !HTMLConstants.knownSkipTags.contains(tag) {
          HTMLConstants.logger.debug("Skipping unknown inline tag: <\(tag)>")
        }
      }
    }
  }
  return result.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Block content tags that may appear nested inside inline contexts.
nonisolated private func isBlockContentTag(_ tag: String) -> Bool {
  switch tag {
  case "p", "h1", "h2", "h3", "h4", "h5", "h6",
    "ul", "ol", "li", "blockquote", "pre":
    return true
  default:
    return false
  }
}

// MARK: - List extraction

nonisolated private func extractListItems(from listElement: HTMLElement) -> [String] {
  listElement.children.compactMap { child in
    guard case .element(let li) = child, li.name.lowercased() == "li" else { return nil }
    let text = extractInlineMarkdown(from: li)
    return text.isEmpty ? nil : text
  }
}

// MARK: - Fallback

nonisolated private func fallbackBlocks(_ html: String) -> [ArticleBlock] {
  let text = stripHTMLToPlainText(html)
  guard !text.isEmpty else { return [] }
  return [.paragraph(text: text)]
}

// MARK: - HTML Escaping

extension String {
  /// Escape characters that are special in HTML to prevent injection.
  nonisolated var htmlEscaped: String {
    self
      .replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
      .replacingOccurrences(of: "\"", with: "&quot;")
  }
}
