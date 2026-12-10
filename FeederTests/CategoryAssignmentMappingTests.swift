import Foundation
import Testing

@testable import Feeder

/// Pins the map between a record of iCloud and its local values, and the
/// generation rule (`STACK.md § 5 → Category assignment sync`).
@Suite("Category assignment mapping")
struct CategoryAssignmentMappingTests {
  private typealias Mapping = CategoryAssignmentCloudMapping

  @Test("A zone name holds the generation, and a record name holds the decimal entry ID")
  func namesRoundTrip() {
    #expect(Mapping.zoneName(generation: 7) == "assignments-7")
    #expect(Mapping.generation(zoneName: "assignments-0") == 0)
    #expect(Mapping.generation(zoneName: "assignments-12") == 12)
    #expect(Mapping.recordName(entryID: 4_321) == "4321")
    #expect(Mapping.entryID(recordName: "4321") == 4_321)
    let id = CategoryAssignmentRecordID(generation: 3, entryID: 99)
    #expect(Mapping.recordID(Mapping.cloudName(id)) == id)
  }

  @Test(
    "A zone name of another form is refused",
    arguments: [
      "", "assignments-", "assignments-01", "assignments--1", "assignments-+1", "assignments-1a",
      "Assignments-1", "taxonomy-1", "assignments-\(Int.max)", "assignments-99999999999999999999",
    ])
  func invalidZoneName(_ name: String) {
    #expect(Mapping.generation(zoneName: name) == nil)
  }

  @Test("A record name that is not a positive decimal is refused", arguments: ["", "0", "-5", "007", "12a", " 12", "1.5"])
  func invalidRecordName(_ name: String) {
    #expect(Mapping.entryID(recordName: name) == nil)
  }

  @Test("A record needs a valid name, a publication time, and a label that is not blank")
  func assignmentValidation() throws {
    let valid = CategoryAssignmentFixtures.record(5, "tech", generation: 2)
    let (id, value) = try #require(Mapping.assignment(valid))
    #expect(id == CategoryAssignmentRecordID(generation: 2, entryID: 5))
    #expect(value == CategoryAssignmentValue(entryID: 5, publishedAt: CategoryAssignmentFixtures.recordDate, label: "tech"))
    #expect(Mapping.cloudRecord(id, value) == valid)

    #expect(Mapping.assignment(CategoryAssignmentFixtures.record(5, nil)) == nil)
    #expect(Mapping.assignment(CategoryAssignmentFixtures.record(5, " \n")) == nil)
    #expect(Mapping.assignment(CategoryAssignmentFixtures.record(5, "tech", publishedAt: nil)) == nil)
    let badZone = CategoryAssignmentCloudRecord(
      name: CategoryAssignmentCloudRecordName(zoneName: "other", recordName: "5"), publishedAt: .now, label: "tech")
    #expect(Mapping.assignment(badZone) == nil)
  }

  @Test("The target generation is the highest seen, or one above a deleted current zone")
  func targetGeneration() {
    #expect(Mapping.targetGeneration(current: 2, existing: [], deleted: []) == 2)
    #expect(Mapping.targetGeneration(current: 2, existing: [0, 1, 2], deleted: [0]) == 2)
    #expect(Mapping.targetGeneration(current: 2, existing: [4], deleted: []) == 4)
    #expect(Mapping.targetGeneration(current: 2, existing: [], deleted: [2]) == 3)
    #expect(Mapping.targetGeneration(current: 2, existing: [5], deleted: [2]) == 5)
    #expect(Mapping.targetGeneration(current: 2, existing: [3], deleted: [3]) == 4)
    #expect(Mapping.targetGeneration(current: 2, existing: [1], deleted: [1]) == 2)
  }
}
