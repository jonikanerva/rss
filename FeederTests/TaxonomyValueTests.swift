import Foundation
import Testing

@testable import Feeder

/// Pins the one iCloud value of the taxonomy sync: its fields, its checks,
/// and that it carries no article data (`VISION.md → Persistence and Privacy
/// Posture`).
@Suite("Taxonomy value")
struct TaxonomyValueTests {
  private typealias Fixtures = TaxonomySyncFixtures

  @Test("A valid value survives an encode and a decode")
  func roundTrip() throws {
    let value = Fixtures.remoteValue()
    #expect(try TaxonomyValue.decode(value.encoded()).get() == value)
  }

  @Test("The decode sorts the items by label, so the order of the bytes does not matter")
  func decodeSortsItems() throws {
    let json = """
      {"format":1,"folders":[],"fallback":{"description":"d"},
       "categories":[
        {"label":"b","displayName":"B","description":"","sortOrder":0},
        {"label":"a","displayName":"A","description":"","sortOrder":1}]}
      """
    let value = try TaxonomyValue.decode(Data(json.utf8)).get()
    #expect(value.categories.map(\.label) == ["a", "b"])
  }

  @Test("A value with keywords in a category and in the fallback decodes to the same taxonomy as without them")
  func decodeIgnoresKeywords() throws {
    let value = Fixtures.remoteValue()
    let data = try Fixtures.encodedWithKeywords(value)
    #expect(String(decoding: data, as: UTF8.self).contains("\"keywords\""))
    #expect(try TaxonomyValue.decode(data).get() == value)
  }

  @Test("Bytes that are not a taxonomy value, or another format, decode to a failure")
  func refusesOtherData() {
    #expect(TaxonomyValue.decode(Data("not json".utf8)) == .failure(.notJSON))
    #expect(TaxonomyValue.decode(Data(#"{"format":1}"#.utf8)) == .failure(.notJSON))
    #expect(TaxonomyValue.decode(Data(#"{"format":2,"anything":true}"#.utf8)) == .failure(.otherFormat))
  }

  @Test(
    "One bad item refuses the whole value",
    arguments: [
      (
        TaxonomyValue(
          folders: [], categories: [Fixtures.category("", name: "Blank", folder: nil)], fallback: Fixtures.fallback),
        TaxonomyValueViolation.blankLabel
      ),
      (
        TaxonomyValue(
          folders: [], categories: [Fixtures.category(" ", name: "Blank", folder: nil)], fallback: Fixtures.fallback),
        .blankLabel
      ),
      (
        TaxonomyValue(
          folders: [TaxonomyValue.Folder(label: "\t", displayName: "Blank", sortOrder: 0)], categories: [],
          fallback: Fixtures.fallback),
        .blankLabel
      ),
      (
        TaxonomyValue(
          folders: [],
          categories: [Fixtures.category("a", name: "A", folder: nil), Fixtures.category("a", name: "B", folder: nil)],
          fallback: Fixtures.fallback),
        .duplicateLabel
      ),
      (
        TaxonomyValue(
          folders: [], categories: [Fixtures.category(uncategorizedLabel, name: "U", folder: nil)],
          fallback: Fixtures.fallback),
        .fallbackInCategories
      ),
      (
        TaxonomyValue(
          folders: [TaxonomyValue.Folder(label: "f", displayName: " \t", sortOrder: 0)], categories: [],
          fallback: Fixtures.fallback),
        .blankName
      ),
      (
        TaxonomyValue(
          folders: [], categories: [Fixtures.category("a", name: "A", folder: "missing")], fallback: Fixtures.fallback),
        .unknownFolder
      ),
    ])
  func refusesInvalidValue(value: TaxonomyValue, violation: TaxonomyValueViolation) throws {
    #expect(value.violation == violation)
    #expect(TaxonomyValue.decode(try value.encoded()) == .failure(.invalid(violation)))
  }

  @Test("The value of a store with articles holds only the taxonomy fields")
  func valueCarriesNoArticleData() async throws {
    let writer = try await DataWriterTestSupport.makeWriter()
    _ = try await writer.bootstrap()
    try await writer.syncFeeds([try FeedbinFixtures.subscription(id: 1, feedId: 100, siteUrl: "https://private.example")])
    _ = try await writer.persistEntries(
      [try FeedbinFixtures.entry(id: 7, feedId: 100, title: "Private Title", url: "https://private.example/post")],
      unreadIDs: [7])

    let data = try await writer.taxonomySnapshot().value.encoded()
    let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    let text = String(decoding: data, as: UTF8.self)

    #expect(Set(object.keys) == ["format", "folders", "categories", "fallback"])
    let categories = try #require(object["categories"] as? [[String: Any]])
    #expect(
      categories.allSatisfy {
        Set($0.keys).isSubset(of: ["label", "displayName", "description", "sortOrder", "folderLabel"])
      })
    let folders = try #require(object["folders"] as? [[String: Any]])
    #expect(folders.allSatisfy { Set($0.keys) == ["label", "displayName", "sortOrder"] })
    let fallback = try #require(object["fallback"] as? [String: Any])
    #expect(Set(fallback.keys) == ["description"])
    #expect(!text.contains("keywords"))
    #expect(!text.contains("Private Title"))
    #expect(!text.contains("private.example"))
  }
}
