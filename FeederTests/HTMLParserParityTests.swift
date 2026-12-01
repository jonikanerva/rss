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
/// The macOS output here comes from the tidy of the running macOS, and the
/// libxml2 output from its libxml2, so a macOS update can fail this suite and
/// the per-tag suite without a code change.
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
    "nesting past the walker depth limit": KnownParityDivergence(
      libXMLBlocks: [.paragraph(text: "Before café Deep link After")],
      keepsWords: false
    ),
    "newline at the start of an inline element": KnownParityDivergence(
      libXMLBlocks: [.paragraph(text: "alpha **beta** gamma")],
      keepsWords: true
    ),
    "xml declaration before one element": KnownParityDivergence(
      libXMLBlocks: [.paragraph(text: "Line one line two"), .paragraph(text: "Next")],
      keepsWords: true
    ),
    "input outside a form": KnownParityDivergence(
      libXMLBlocks: [.paragraph(text: "Caption"), .paragraph(text: "words"), .paragraph(text: "Para words")],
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

// MARK: - One case per element and context

/// One small input that puts one element in one context.
nonisolated struct HTMLMarkupCase: Sendable {
  let name: String
  let html: String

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

  /// Each tag inside a paragraph with an attribute, around a paragraph, and
  /// with spaces at both edges of its text.
  static let tagCases: [HTMLMarkupCase] = tags.flatMap { tag in
    [
      HTMLMarkupCase(name: "inline \(tag)", html: "<p>a <\(tag) x=\"1\">b</\(tag)> c</p>"),
      HTMLMarkupCase(name: "block \(tag)", html: "<\(tag)><p>x</p></\(tag)>"),
      HTMLMarkupCase(name: "spaced \(tag)", html: "<p>x<\(tag)> y </\(tag)>z</p>"),
    ]
  }

  /// Each HTML element whose start tag ends an open `p`, with valid content.
  static let paragraphClosers: [(tag: String, content: String)] = [
    ("address", "<p>Body words</p>"), ("article", "<p>Body words</p>"), ("aside", "<p>Body words</p>"),
    ("blockquote", "<p>Body words</p>"), ("details", "<summary>Sum words</summary><p>Body words</p>"),
    ("dialog", "<p>Body words</p>"), ("div", "<p>Body words</p>"), ("dl", "<dt>Term</dt><dd>Def words</dd>"),
    ("fieldset", "<legend>Legend</legend><p>Body words</p>"),
    ("figure", "<img src=\"https://example.com/f.png\" alt=\"f\"><figcaption>Caption words</figcaption>"),
    ("footer", "<p>Body words</p>"), ("form", "<p>Body words</p>"), ("h1", "Head words"), ("h2", "Head words"),
    ("h3", "Head words"), ("h4", "Head words"), ("h5", "Head words"), ("h6", "Head words"),
    ("header", "<p>Body words</p>"), ("hgroup", "<h2>Part</h2><p>Sub words</p>"), ("main", "<p>Body words</p>"),
    ("menu", "<li>Item words</li>"), ("nav", "<p>Body words</p>"), ("ol", "<li>Item words</li>"),
    ("p", "Body words"), ("pre", "code words"), ("search", "<p>Body words</p>"), ("section", "<p>Body words</p>"),
    ("table", "<tr><td>Cell words</td></tr>"), ("ul", "<li>Item words</li>"),
  ]

  /// HTML void elements, which have no end tag.
  static let voidTags = [
    "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr",
  ]

  /// Valid HTML that libxml2 reads with its HTML 4 tag table: an open `p` before
  /// a block element, and a void element before more content.
  static let html5Cases: [HTMLMarkupCase] =
    paragraphClosers.flatMap { closer in
      [
        HTMLMarkupCase(
          name: "open p before \(closer.tag)",
          html: "<p>Intro text here<\(closer.tag)>\(closer.content)</\(closer.tag)><p>After words</p>"
        ),
        HTMLMarkupCase(
          name: "open p in div before \(closer.tag)",
          html: "<div><p>Intro text here<\(closer.tag)>\(closer.content)</\(closer.tag)>Tail words</div>"
        ),
      ]
    }
    + [HTMLMarkupCase(name: "open p before hr", html: "<p>Intro text here<hr><p>After words</p>")]
    + voidTags.flatMap { tag in
      [
        HTMLMarkupCase(
          name: "void \(tag) in div",
          html: "<div>Intro text<\(tag)>more words<h2>Heading</h2><ul><li>one</li></ul></div>"
        ),
        HTMLMarkupCase(
          name: "void \(tag) in blockquote",
          html: "<blockquote>Quote words<\(tag)>more words<p>Para words</p></blockquote>"
        ),
        HTMLMarkupCase(
          name: "void \(tag) in figcaption",
          html: "<figure><figcaption>Caption<\(tag)>words<p>Para words</p></figcaption></figure>"
        ),
        HTMLMarkupCase(
          name: "self-closed void \(tag)",
          html: "<div>Intro text<\(tag)/>more words<h2>Heading</h2></div>"
        ),
      ]
    }
}

/// Derives the tag rules of the libxml2 normalisation from the macOS output:
/// which elements tidy unwraps, keeps, or moves spaces out of, and how an HTML5
/// element that libxml2 does not know ends a paragraph or stays empty.
@MainActor
@Suite("HTML parser parity per tag")
struct HTMLTagParityTests {
  /// Cases where the front ends differ, with the libxml2 blocks pinned. All are
  /// invalid or obsolete HTML, except a form control outside a form.
  static let pinnedLibXMLBlocks: [String: [ArticleBlock]] = [
    "inline area": [.paragraph(text: "a b c")],
    "spaced area": [.paragraph(text: "x y z")],
    "block b": [.paragraph(text: "x")],
    "inline body": [.paragraph(text: "a"), .paragraph(text: "b c")],
    "spaced body": [.paragraph(text: "x"), .paragraph(text: "y z")],
    "block code": [.paragraph(text: "x")],
    "inline col": [.paragraph(text: "a"), .paragraph(text: "b c")],
    "spaced col": [.paragraph(text: "x"), .paragraph(text: "y z")],
    "inline colgroup": [.paragraph(text: "a"), .paragraph(text: "c")],
    "spaced colgroup": [.paragraph(text: "x"), .paragraph(text: "z")],
    "block del": [.paragraph(text: "x")],
    "block em": [.paragraph(text: "x")],
    "inline frame": [.paragraph(text: "a b c")],
    "spaced frame": [.paragraph(text: "x y z")],
    "inline frameset": [.paragraph(text: "a"), .paragraph(text: "c")],
    "spaced frameset": [.paragraph(text: "x"), .paragraph(text: "z")],
    "inline head": [.paragraph(text: "a"), .paragraph(text: "b c")],
    "spaced head": [.paragraph(text: "x"), .paragraph(text: "y z")],
    "inline hr": [.paragraph(text: "a"), .divider, .paragraph(text: "b c")],
    "spaced hr": [.paragraph(text: "x"), .divider, .paragraph(text: "y z")],
    "inline html": [.paragraph(text: "a b c")],
    "spaced html": [.paragraph(text: "x y z")],
    "block i": [.paragraph(text: "x")],
    "inline isindex": [.paragraph(text: "a b c")],
    "spaced isindex": [.paragraph(text: "x y z")],
    "inline layer": [.paragraph(text: "a  c")],
    "spaced layer": [.paragraph(text: "xz")],
    "inline li": [.paragraph(text: "a"), .list(ordered: false, items: ["b"]), .paragraph(text: "c")],
    "block li": [.list(ordered: false, items: ["x"])],
    "spaced li": [.paragraph(text: "x"), .list(ordered: false, items: ["y"]), .paragraph(text: "z")],
    "inline listing": [.paragraph(text: "a"), .paragraph(text: "c")],
    "block listing": [.paragraph(text: "x")],
    "spaced listing": [.paragraph(text: "x"), .paragraph(text: "z")],
    "inline optgroup": [.paragraph(text: "a b c")],
    "spaced optgroup": [.paragraph(text: "x y z")],
    "inline option": [.paragraph(text: "a b c")],
    "spaced option": [.paragraph(text: "x y z")],
    "inline plaintext": [.paragraph(text: "a"), .paragraph(text: "c")],
    "block plaintext": [.paragraph(text: "x")],
    "spaced plaintext": [.paragraph(text: "x"), .paragraph(text: "z")],
    "block pre": [.codeBlock(code: "x")],
    "block s": [.paragraph(text: "x")],
    "inline select": [.paragraph(text: "a  c")],
    "block strike": [.paragraph(text: "x")],
    "block strong": [.paragraph(text: "x")],
    "inline table": [.paragraph(text: "a"), .paragraph(text: "c")],
    "spaced table": [.paragraph(text: "x"), .paragraph(text: "z")],
    "inline tbody": [.paragraph(text: "a"), .paragraph(text: "c")],
    "spaced tbody": [.paragraph(text: "x"), .paragraph(text: "z")],
    "inline tfoot": [.paragraph(text: "a"), .paragraph(text: "c")],
    "spaced tfoot": [.paragraph(text: "x"), .paragraph(text: "z")],
    "inline thead": [.paragraph(text: "a"), .paragraph(text: "c")],
    "spaced thead": [.paragraph(text: "x"), .paragraph(text: "z")],
    "inline title": [.paragraph(text: "a"), .paragraph(text: "c")],
    "spaced title": [.paragraph(text: "x"), .paragraph(text: "z")],
    "inline tr": [.paragraph(text: "a"), .paragraph(text: "c")],
    "spaced tr": [.paragraph(text: "x"), .paragraph(text: "z")],
    "inline xmp": [.paragraph(text: "a"), .paragraph(text: "c")],
    "block xmp": [.paragraph(text: "x")],
    "spaced xmp": [.paragraph(text: "x"), .paragraph(text: "z")],
    "void input in figcaption": [.paragraph(text: "Caption"), .paragraph(text: "words"), .paragraph(text: "Para words")],
  ]

  @Test(arguments: (HTMLMarkupCase.tagCases + HTMLMarkupCase.html5Cases).map(\.name))
  func libXMLGivesTheMacOutputOrThePinnedBlocks(_ name: String) throws {
    let markupCase = try #require((HTMLMarkupCase.tagCases + HTMLMarkupCase.html5Cases).first { $0.name == name })
    let macBlocks = makeArticleBlocks(fromBody: parseHTMLTreeWithXMLDocument(markupCase.html), html: markupCase.html)
    let libXMLBlocks = libXMLArticleBlocks(markupCase.html)
    if let pinned = Self.pinnedLibXMLBlocks[name] {
      #expect(libXMLBlocks == pinned)
      #expect(libXMLBlocks != macBlocks, "\(name) no longer differs")
    } else {
      #expect(libXMLBlocks == macBlocks)
    }
  }

  @Test
  func caseNamesAreUnique() {
    let names = (HTMLMarkupCase.tagCases + HTMLMarkupCase.html5Cases).map(\.name)
    #expect(Set(names).count == names.count)
    #expect(Set(Self.pinnedLibXMLBlocks.keys).isSubset(of: names))
  }
}
