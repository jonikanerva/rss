import Foundation
import Testing

@testable import Feeder

/// Runs the libxml2 front end, and the stored parser of each platform, on
/// hostile input, on a thread with the 512 KB stack of a dispatch worker
/// thread, where `DataWriter` parses. A stack
/// overflow stops the whole test host; it does not fail one test.
@MainActor
@Suite("libxml2 HTML robustness")
struct LibXMLHTMLRobustnessTests {
  /// On macOS `parseHTMLToBlocks` uses `XMLDocument`. On iOS it uses libxml2,
  /// so there the test shows only that the small stack survives the input.
  @Test
  func edgeInputGivesTheStoredOutput() async throws {
    let inputs = ["", "\0", "\0\0\0", "   ", "<", ">", "&", "<p", "</p>", "<!--", "<![CDATA[", "<?", "&#", "\u{1}"]
    let results = try #require(await Self.onSmallStack { inputs.map(libXMLArticleBlocks) })
    for (input, blocks) in zip(inputs, results) {
      #expect(blocks == parseHTMLToBlocks(input), "input \(input.debugDescription)")
    }
  }

  @Test(arguments: [127, 200, 5_000])
  func deepNestingFallsBackToTheTextOfTheWholeInput(depth: Int) async throws {
    let html = "<p>Before</p>" + Self.nested("div", depth, around: "<h2>Deep</h2>") + "<p>After</p>"
    let blocks = try #require(await Self.onSmallStack { libXMLArticleBlocks(html) })
    #expect(blocks == [.paragraph(text: "Before Deep After")])
  }

  @Test
  func deepInlineNestingFallsBackToTheTextOfTheWholeInput() async throws {
    let html = "<p>Before " + Self.nested("span", 5_000, around: "<strong>Deep</strong>") + "</p>"
    let blocks = try #require(await Self.onSmallStack { libXMLArticleBlocks(html) })
    #expect(blocks == [.paragraph(text: "Before Deep")])
  }

  /// The deepest element that the front end keeps is 127 levels below the
  /// body, also after the list repairs. Each input reaches that level with
  /// another kind of nesting.
  @Test
  func nestingAtTheLimitKeepsTheBlocks() async throws {
    let inputs = [
      "<p>Before</p>" + Self.nested("div", 126, around: "<h2>Deep</h2>"),
      "<p>Before " + Self.nested("span", 125, around: "<strong>Deep</strong>") + "</p>",
      String(repeating: "<ul><li>", count: 63) + "Deep" + String(repeating: "</li></ul>", count: 63),
      "<p>Before</p>" + String(repeating: "<div><li>", count: 42) + "<p>Deep</p>",
    ]
    let results = try #require(await Self.onSmallStack { inputs.map(libXMLArticleBlocks) })
    #expect(
      results == [
        [.paragraph(text: "Before"), .heading(level: 2, text: "Deep")],
        [.paragraph(text: "Before **Deep**")],
        [.list(ordered: false, items: ["Deep"])],
        [.paragraph(text: "Before"), .list(ordered: false, items: ["Deep"])],
      ]
    )
  }

  /// A stray `li` gets a `ul`, so each repeat adds a level that libxml2 does
  /// not count. Past the limit, the input becomes one plain paragraph.
  @Test(arguments: ["<div><li>", "<span><li>", "<blockquote><li>", "<li><div>", "<ul><li>x</li><div>"], [43, 63, 5_000])
  func listRepairsPastTheLimitGiveOneParagraph(unit: String, count: Int) async throws {
    let html = "<p>Before</p>" + String(repeating: unit, count: count) + "<p>Deep</p>"
    let blocks = try #require(await Self.onSmallStack { libXMLArticleBlocks(html) })
    let words = blocks.classificationText.split(separator: " ").filter { $0 != "x" }
    #expect(blocks.count == 1)
    #expect(words == ["Before", "Deep"])
  }

  @Test
  func flatTextOfATooDeepTreeLeavesOutScriptAndStyle() async throws {
    let html =
      "<p>Caf&eacute; <b>bold</b>ly</p>" + Self.nested("div", 150, around: "<p>Deep</p><script>var hidden;</script>")
      + "<style>p { color: red; }</style><p>After</p>"
    let blocks = try #require(await Self.onSmallStack { libXMLArticleBlocks(html) })
    #expect(blocks == [.paragraph(text: "Café boldly Deep After")])
  }

  /// The stored parser of each platform. Tidy on macOS opens each open inline
  /// element again inside each new block, so `<font><iframe>` nests faster
  /// than the source.
  @Test(arguments: ["<div>", "<span>", "<blockquote><li>", "<td><li>", "<font><iframe>x"], [5_000, 100_000])
  func deepNestingGivesOneParagraphWithTheText(unit: String, count: Int) async throws {
    let html = "<p>Before</p>" + String(repeating: unit, count: count) + "<p>Deep</p>"
    let blocks = try #require(await Self.onSmallStack { parseHTMLToBlocks(html) })
    let words = Set(blocks.classificationText.split(separator: " "))
    #expect(blocks.count == 1)
    #expect(words.isSuperset(of: ["Before", "Deep"]))
  }

  /// Tidy nests each `optgroup` without an end tag in the open `optgroup`
  /// of one `select`.
  @Test
  func optgroupsWithoutEndTagsGiveOneParagraph() async throws {
    let html = "<p>Before</p><select>" + String(repeating: "<optgroup><option>x", count: 5_000) + "</select><p>Deep</p>"
    let blocks = try #require(await Self.onSmallStack { parseHTMLToBlocks(html) })
    #expect(blocks == [.paragraph(text: "Before " + String(repeating: "x ", count: 5_000) + "Deep")])
  }

  /// A survival test: the stored parser of each platform, on random tag
  /// sequences that nest to several depths, returns on a 512 KB stack.
  @Test
  func randomDeepNestingParsesOnASmallStack() async throws {
    let inputs = Self.randomNestingInputs(count: 200, seed: 355)
    let results = try #require(await Self.onSmallStack { inputs.map(parseHTMLToBlocks) })
    #expect(results.count == inputs.count)
  }

  @Test
  func randomMalformedInputGivesTheSameBlocksEachTime() async throws {
    let inputs = Self.randomMalformedInputs(count: 500, seed: 351)
    let first = try #require(await Self.onSmallStack { inputs.map(libXMLArticleBlocks) })
    let second = try #require(await Self.onSmallStack { inputs.map(libXMLArticleBlocks) })
    #expect(first.count == inputs.count)
    #expect(first == second)
  }

  // MARK: - Helpers

  static func nested(_ tag: String, _ depth: Int, around content: String) -> String {
    String(repeating: "<\(tag)>", count: depth) + content + String(repeating: "</\(tag)>", count: depth)
  }

  /// Run `work` on a new thread with a 512 KB stack, and return its result.
  nonisolated static func onSmallStack<Result: Sendable>(
    _ work: @escaping @Sendable () -> Result
  ) async -> Result? {
    let (results, continuation) = AsyncStream.makeStream(of: Result.self)
    let thread = Thread {
      continuation.yield(work())
      continuation.finish()
    }
    thread.stackSize = 512 * 1024
    thread.start()
    for await result in results {
      return result
    }
    return nil
  }

  /// Short runs of start and end tags, each repeated to one of several
  /// depths, so a failure reproduces from the seed.
  private static func randomNestingInputs(count: Int, seed: UInt64) -> [String] {
    let tags = [
      "a", "b", "big", "blockquote", "button", "center", "code", "dd", "dir", "div", "dl", "dt", "em", "fieldset",
      "font", "form", "h2", "i", "iframe", "label", "li", "map", "menu", "nobr", "object", "ol", "p", "pre", "q",
      "section", "select", "small", "span", "strong", "table", "td", "th", "tr", "tt", "u", "ul",
    ]
    let repeats = [60, 130, 254, 2_000]
    var generator = SplitMix64(state: seed)
    return (0..<count).map { index in
      let length = Int.random(in: 1...6, using: &generator)
      let unit =
        (0..<length).map { _ in
          let tag = tags[Int.random(in: 0..<tags.count, using: &generator)]
          return Int.random(in: 0..<4, using: &generator) == 0 ? "</\(tag)>" : "<\(tag)>"
        }.joined() + "x"
      return "<p>Before</p>" + String(repeating: unit, count: repeats[index % repeats.count]) + "<p>Deep</p>"
    }
  }

  /// Fragments of broken markup, joined in a fixed pseudo-random order, so a
  /// failure reproduces from the seed.
  private static func randomMalformedInputs(count: Int, seed: UInt64) -> [String] {
    let fragments = [
      "<", ">", "</", "<p>", "</p>", "<div>", "</div>", "<ul>", "</ul>", "<li>", "<ol>", "<pre>", "</pre>",
      "<b>", "</b>", "<i>", "<em>", "</em>", "<a href=\"", "\">", "</a>", "&", "&amp;", "&#", "&#x1F600;",
      "&nbsp;", "<!--", "-->", "<![CDATA[", "]]>", "<br>", "</br>", "<hr>", "<table>", "<td>", "<tr>", "\0",
      "\u{1}", "\r\n", "\r", "\t", " ", "word", "ä", "😀", "<script>", "</script>", "<style>", "<?", "?>",
      "<!DOCTYPE html>", "<svg>", "<math>", "<select>", "<option>", "=", "\"", "'", "<img src=\"x\" alt=\"",
      "<p", "<3", "< b", "<code>", "</code>", "<blockquote>", "<h2>", "<video>", "<nav>", "<font>",
    ]
    var generator = SplitMix64(state: seed)
    return (0..<count).map { _ in
      let length = Int.random(in: 1...40, using: &generator)
      return (0..<length).map { _ in fragments[Int.random(in: 0..<fragments.count, using: &generator)] }.joined()
    }
  }
}

/// A fixed-seed generator, so the random inputs are the same in every run.
nonisolated struct SplitMix64: RandomNumberGenerator {
  var state: UInt64

  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var value = state
    value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
    value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
    return value ^ (value >> 31)
  }
}
