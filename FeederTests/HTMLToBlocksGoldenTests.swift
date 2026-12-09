import Foundation
import Testing

@testable import Feeder

/// Pins the stored output of `parseHTMLToBlocks` on macOS for every fixture.
@MainActor
@Suite("HTML to blocks golden output")
struct HTMLToBlocksGoldenTests {
  @Test(arguments: HTMLFixtures.all)
  func parserOutputMatchesTheGolden(_ fixture: HTMLFixture) {
    #expect(parseHTMLToBlocks(fixture.html) == fixture.expected)
  }

  /// The block walker gets 127 element levels below the body. A deeper tree
  /// gives one paragraph with its text, without the script text.
  @Test
  func nestingPastTheWalkerLimitGivesOneParagraph() async throws {
    let rest = "<p>After &amp; caf&eacute;</p><script>var hidden;</script>"
    let inputs = [
      "<p>Before</p>" + LibXMLHTMLRobustnessTests.nested("div", 126, around: "<h2>Deep</h2>") + rest,
      "<p>Before</p>" + LibXMLHTMLRobustnessTests.nested("div", 127, around: "<h2>Deep</h2>") + rest,
    ]
    let results = try #require(await LibXMLHTMLRobustnessTests.onSmallStack { inputs.map(parseHTMLToBlocks) })
    #expect(
      results == [
        [.paragraph(text: "Before"), .heading(level: 2, text: "Deep"), .paragraph(text: "After & café")],
        [.paragraph(text: "Before Deep After & café")],
      ]
    )
  }

  /// Tidy opens each open inline element again inside each new block, so a
  /// source with 126 repeats nests about 8,000 levels in the tidy tree.
  @Test
  func inlineElementsAroundBlocksGiveOneParagraph() async throws {
    let html = "<p>Before</p>" + String(repeating: "<font><iframe>x", count: 126) + "<p>Deep</p>"
    let blocks = try #require(await LibXMLHTMLRobustnessTests.onSmallStack { parseHTMLToBlocks(html) })
    let words = Set(blocks.classificationText.split(separator: " "))
    #expect(blocks.count == 1)
    #expect(words == ["Before", "x", "Deep"])
  }

  /// Valid HTML can leave out the end tag of the last `rt` element in a
  /// `ruby` element. Tidy keeps such a source shallow.
  @Test
  func rubyAnnotationsWithoutEndTagsKeepTheirBlocks() {
    let html = "<h2>Reading</h2><p>" + String(repeating: "<ruby>漢字<rt>かんじ</ruby>", count: 130) + "</p><p>End</p>"
    #expect(
      parseHTMLToBlocks(html) == [
        .heading(level: 2, text: "Reading"), .paragraph(text: String(repeating: "漢字", count: 65)), .paragraph(text: "End"),
      ]
    )
  }

  /// Tidy nests an `rp` element without an end tag before an `rt`, so this
  /// source nests about 15,000 levels in the tidy tree.
  @Test
  func rubyWithoutEndTagsOfRpGivesOneParagraph() async throws {
    let html = "<p>Before</p>" + String(repeating: "<ruby>漢<rp>(<rt>kan<rp>)</ruby>", count: 5_000) + "<p>Deep</p>"
    let blocks = try #require(await LibXMLHTMLRobustnessTests.onSmallStack { parseHTMLToBlocks(html) })
    let words = Set(blocks.classificationText.split(separator: " "))
    #expect(blocks.count == 1)
    #expect(words.isSuperset(of: ["Before", "Deep"]))
  }

  /// Valid HTML can leave out the end tags of these elements. Tidy keeps
  /// these sources shallow, so the source scan must accept each of them, and
  /// the blocks must equal the blocks of the tidy tree without the scan.
  @Test
  func omittedOptionalEndTagsKeepTheTidyBlocks() throws {
    for html in Self.optionalEndTagInputs(count: 200, seed: 355) {
      let tree = try #require(parseHTMLTreeWithTidy(html))
      #expect(elementDepth(of: tree) <= 16, "\(html.prefix(300))")
      #expect(parseHTMLToBlocks(html) == makeArticleBlocks(fromBody: tree, html: html), "\(html.prefix(300))")
    }
  }

  @Test
  func fixtureNamesAreUnique() {
    let names = HTMLFixtures.all.map(\.name)
    #expect(Set(names).count == names.count)
  }

  // MARK: - Helpers

  /// Shallow sources that leave out optional end tags. Each source repeats
  /// one part, or mixes random parts, 300 times, alone or inside a list, a
  /// table, a description list, or paragraphs. The parts keep the end tag of
  /// an `optgroup`, of an `rp` before an `rt`, and of an `rt` before an `rt`:
  /// tidy or the scan nests these elements.
  private static func optionalEndTagInputs(count: Int, seed: UInt64) -> [String] {
    let phrasing = [
      "Text ", "<b>bold</b> ", "<ruby>漢<rt>かん</ruby>", "<ruby>字<rt>じ</rt></ruby>",
      "<ruby>漢<rp>(</rp><rt>かん<rp>)</rp></ruby>", "<ruby>漢<rp>(</rp><rt>かん</rt><rp>)</rp></ruby>",
      "<ruby>漢<rp>(</rp><rt>かん</rt><rp>)</ruby>",
    ]
    let flow = [
      "<p>Para", "<ul><li>One<li>Two</ul>", "<ul><li><p>One<li><p>Two</ul>", "<ol><li>A<li>B<ol><li>C</ol><li>D</ol>",
      "<dl><dt>Term<dd>Def<dt>Term<dd><p>Def</dl>",
      "<table><caption>Cap<colgroup><col><col><thead><tr><th>H<th>H<tbody><tr><td>A<td><p>B<tr><td>C<td>D<tfoot>"
        + "<tr><td>F<td>G</table>",
      "<table><tr><td>A<td>B<tr><td><ul><li>C<li>D</ul></table>",
      "<select><option>A<option>B<optgroup label=G><option>C<option>D</optgroup></select>",
      "<p>Para <ruby>漢<rt>かん</ruby> end",
    ]
    var generator = SplitMix64(state: seed)
    return (0..<count).map { index in
      let isMixed = index % 2 == 1
      let onePhrasing = phrasing.randomElement(using: &generator)!
      let oneFlow = flow.randomElement(using: &generator)!
      let items = 0..<300
      func nextPhrasing() -> String { isMixed ? phrasing.randomElement(using: &generator)! : onePhrasing }
      func nextFlow() -> String { isMixed ? flow.randomElement(using: &generator)! : oneFlow }
      let body =
        switch (index / 2) % 5 {
        case 0: items.map { _ in nextFlow() }.joined()
        case 1: "<ul>" + items.map { _ in "<li>" + nextFlow() }.joined() + "</ul>"
        case 2: "<table>" + items.map { _ in "<tr><td>" + nextFlow() + "<td>x" }.joined() + "</table>"
        case 3: "<dl>" + items.map { _ in "<dt>T<dd>" + nextFlow() }.joined() + "</dl>"
        default: items.map { _ in "<p>" + nextPhrasing() + nextPhrasing() }.joined()
        }
      return "<h2>Start</h2>" + body + "<p>End"
    }
  }
}
