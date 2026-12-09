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

  @Test
  func fixtureNamesAreUnique() {
    let names = HTMLFixtures.all.map(\.name)
    #expect(Set(names).count == names.count)
  }
}
