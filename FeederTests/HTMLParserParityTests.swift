import Foundation
import Testing

@testable import Feeder

/// The blocks of the libxml2 front end, which every platform except macOS
/// stores.
nonisolated func libXMLArticleBlocks(_ html: String) -> [ArticleBlock] {
  makeArticleBlocks(fromBody: parseHTMLTreeWithLibXML(html), html: html)
}

/// A fixture for which the libxml2 front end gives other blocks than the
/// stored macOS output. `keepsWords` is false when a word of the macOS output
/// is missing from the libxml2 output.
nonisolated struct KnownParityDivergence: Sendable {
  let libXMLBlocks: [ArticleBlock]
  let keepsWords: Bool
}

/// Compares the libxml2 front end with the macOS output for every golden
/// fixture. Runs on the main thread, as the deepest fixture needs a large stack.
@MainActor
@Suite("HTML parser parity")
struct HTMLParserParityTests {
  /// Provisional: the owner has not yet accepted these differences from
  /// feature parity. Each entry pins the libxml2 output of one fixture.
  static let knownDivergences: [String: KnownParityDivergence] = [
    "pre with tabs": KnownParityDivergence(
      libXMLBlocks: [.codeBlock(code: "\tfunc main() {\n\t\treturn\n\t}\nab\tc\n")],
      keepsWords: true
    ),
    "nesting past the libxml2 depth limit": KnownParityDivergence(
      libXMLBlocks: [.paragraph(text: "Before Deep paragraph After")],
      keepsWords: true
    ),
    "misnested inline formatting": KnownParityDivergence(
      libXMLBlocks: [.paragraph(text: "**bold *both*** italic")],
      keepsWords: true
    ),
    "emphasis around a paragraph": KnownParityDivergence(
      libXMLBlocks: [.paragraph(text: "Before"), .paragraph(text: "Editor note"), .paragraph(text: "After")],
      keepsWords: true
    ),
    "rule inside inline code": KnownParityDivergence(
      libXMLBlocks: [.paragraph(text: "`first\nsecond`")],
      keepsWords: true
    ),
    "cdata section": KnownParityDivergence(
      libXMLBlocks: [.paragraph(text: "Beforeafter")],
      keepsWords: false
    ),
    "control character in a short lone paragraph": KnownParityDivergence(
      libXMLBlocks: [.paragraph(text: "ab")],
      keepsWords: false
    ),
    "carriage return in a short lone paragraph": KnownParityDivergence(
      libXMLBlocks: [.paragraph(text: "a b")],
      keepsWords: true
    ),
  ]

  @Test(arguments: HTMLFixtures.all)
  func libXMLGivesTheMacOutput(_ fixture: HTMLFixture) {
    let expected = Self.knownDivergences[fixture.name]?.libXMLBlocks ?? fixture.expected
    #expect(libXMLArticleBlocks(fixture.html) == expected)
  }

  @Test(arguments: HTMLFixtures.all)
  func libXMLKeepsTheWordsOfTheMacOutput(_ fixture: HTMLFixture) {
    let missingWords = Self.words(of: fixture.expected).subtracting(Self.words(of: libXMLArticleBlocks(fixture.html)))
    let keepsWords = Self.knownDivergences[fixture.name]?.keepsWords ?? true
    #expect(missingWords.isEmpty == keepsWords, "missing words: \(missingWords.sorted())")
  }

  @Test
  func everyKnownDivergenceNamesAFixtureThatStillDiverges() throws {
    for (name, divergence) in Self.knownDivergences {
      let fixture = try #require(HTMLFixtures.all.first { $0.name == name }, "no fixture named \(name)")
      #expect(divergence.libXMLBlocks != fixture.expected, "\(name) no longer diverges")
    }
  }

  /// Letters and digits only, so a change in Markdown marks or spaces keeps
  /// the words, and two words that run together lose both.
  private static func words(of blocks: [ArticleBlock]) -> Set<String> {
    Set(blocks.classificationText.split { !$0.isLetter && !$0.isNumber }.map(String.init))
  }
}

// MARK: - One case per tag

nonisolated struct HTMLTagCase: Sendable, CustomTestStringConvertible {
  enum Form: String, Sendable, CaseIterable {
    /// The element inside a paragraph, with an attribute.
    case inline
    /// The element around a paragraph.
    case block
    /// The element with spaces at both edges of its text.
    case spaced
  }

  let tag: String
  let form: Form

  var html: String {
    switch form {
    case .inline: "<p>a <\(tag) x=\"1\">b</\(tag)> c</p>"
    case .block: "<\(tag)><p>x</p></\(tag)>"
    case .spaced: "<p>x<\(tag)> y </\(tag)>z</p>"
    }
  }

  var testDescription: String { "\(form.rawValue) \(tag)" }

  static let tags = [
    "a", "abbr", "acronym", "address", "applet", "area", "article", "aside", "audio", "b", "base", "basefont",
    "bdi", "bdo", "bgsound", "big", "blink", "blockquote", "body", "br", "button", "canvas", "caption", "center",
    "cite", "code", "col", "colgroup", "comment", "custom-el", "data", "datalist", "dd", "del", "details", "dfn",
    "dialog", "dir", "div", "dl", "dt", "em", "embed", "fieldset", "figcaption", "figure", "font", "foo", "footer",
    "form", "frame", "frameset", "h1", "head", "header", "hgroup", "hr", "html", "i", "iframe", "ilayer", "image",
    "img", "input", "ins", "isindex", "kbd", "keygen", "label", "layer", "legend", "li", "link", "listing", "main",
    "map", "mark", "marquee", "math", "menu", "meta", "meter", "multicol", "nav", "nextid", "nobr", "noembed",
    "noframes", "noindex", "nolayer", "noscript", "object", "ol", "optgroup", "option", "output", "p", "param",
    "picture", "plaintext", "pre", "progress", "q", "rb", "rp", "rt", "rtc", "ruby", "s", "samp", "script",
    "search", "section", "select", "server", "slot", "small", "source", "spacer", "span", "strike", "strong",
    "style", "sub", "summary", "sup", "svg", "table", "tbody", "td", "template", "textarea", "tfoot", "th", "thead",
    "time", "title", "tr", "track", "tt", "u", "ul", "var", "video", "wbr", "xmp",
  ]

  /// Forms where the front ends differ. Each is invalid or obsolete HTML.
  static let differingForms: [String: Set<Form>] = {
    var forms: [String: Set<Form>] = [:]
    // An inline formatting element around a block element.
    for tag in ["b", "code", "del", "em", "i", "s", "strike", "strong"] { forms[tag] = [.block] }
    // A block element inside `pre`, and the obsolete elements that tidy reads as `pre`.
    forms["pre"] = [.block]
    for tag in ["listing", "plaintext", "xmp"] { forms[tag] = Set(Form.allCases) }
    // A list item outside a list.
    forms["li"] = Set(Form.allCases)
    // Content inside a paragraph that tidy moves out or drops: table parts,
    // content of a void element, document and frame elements, obsolete layout
    // elements, and form options outside a selection.
    for tag in [
      "table", "tbody", "tfoot", "thead", "tr", "col", "colgroup", "area", "embed", "hr", "isindex", "keygen",
      "spacer", "body", "head", "html", "title", "frame", "frameset", "noframes", "layer", "multicol", "optgroup",
      "option",
    ] {
      forms[tag] = [.inline, .spaced]
    }
    forms["select"] = [.inline]
    forms["wbr"] = [.spaced]
    return forms
  }()

  static let matchingCases: [HTMLTagCase] = tags.flatMap { tag in
    Form.allCases.filter { !(differingForms[tag] ?? []).contains($0) }.map { HTMLTagCase(tag: tag, form: $0) }
  }

  static let differingCases: [HTMLTagCase] = tags.flatMap { tag in
    Form.allCases.filter { (differingForms[tag] ?? []).contains($0) }.map { HTMLTagCase(tag: tag, form: $0) }
  }
}

/// Derives the tag rules of the libxml2 normalisation from the macOS output:
/// which elements tidy unwraps, keeps, or moves spaces out of.
@MainActor
@Suite("HTML parser parity per tag")
struct HTMLTagParityTests {
  @Test(arguments: HTMLTagCase.matchingCases)
  func libXMLGivesTheMacOutput(_ tagCase: HTMLTagCase) {
    let macBlocks = makeArticleBlocks(fromBody: parseHTMLTreeWithXMLDocument(tagCase.html), html: tagCase.html)
    #expect(libXMLArticleBlocks(tagCase.html) == macBlocks)
  }

  @Test(arguments: HTMLTagCase.differingCases)
  func everyDifferingFormStillDiffers(_ tagCase: HTMLTagCase) {
    let macBlocks = makeArticleBlocks(fromBody: parseHTMLTreeWithXMLDocument(tagCase.html), html: tagCase.html)
    #expect(libXMLArticleBlocks(tagCase.html) != macBlocks)
  }
}
