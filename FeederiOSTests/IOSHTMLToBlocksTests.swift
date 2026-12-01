import Foundation
import Testing

@testable import Feeder

/// Pins the stored output of `parseHTMLToBlocks` on iOS for every fixture. iOS
/// stores the libxml2 output, so a fixture with a known divergence expects its
/// pinned libxml2 blocks, and every other fixture expects the macOS blocks.
/// Runs on the main thread, as the deepest fixture needs a large stack.
@MainActor
@Suite("HTML to blocks on iOS")
struct IOSHTMLToBlocksTests {
  @Test(arguments: HTMLFixtures.all)
  func parserOutputMatchesTheExpectedBlocks(_ fixture: HTMLFixture) {
    let expected = HTMLParserParityTests.knownDivergences[fixture.name]?.libXMLBlocks ?? fixture.expected
    #expect(parseHTMLToBlocks(fixture.html) == expected)
  }
}
