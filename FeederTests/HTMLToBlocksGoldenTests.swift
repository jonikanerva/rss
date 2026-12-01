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

  @Test
  func fixtureNamesAreUnique() {
    let names = HTMLFixtures.all.map(\.name)
    #expect(Set(names).count == names.count)
  }
}
