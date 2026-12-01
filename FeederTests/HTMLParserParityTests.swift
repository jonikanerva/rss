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
