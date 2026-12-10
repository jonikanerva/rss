import Foundation
import Testing

@testable import Feeder

/// Pins the map between a record of iCloud and its local values.
@Suite("Category assignment mapping")
struct CategoryAssignmentMappingTests {
  private typealias Mapping = CategoryAssignmentCloudMapping

  @Test("Every record is in the one fixed zone, and a record name holds the decimal entry ID")
  func namesRoundTrip() {
    #expect(Mapping.recordName(entryID: 4_321) == "4321")
    let name = Mapping.cloudName(entryID: 99)
    #expect(name == CategoryAssignmentCloudRecordName(zoneName: Mapping.zoneName, recordName: "99"))
    #expect(Mapping.entryID(name) == 99)
  }

  @Test("A record name that is not a positive decimal is refused", arguments: ["", "0", "-5", "007", "12a", " 12", "1.5"])
  func invalidRecordName(_ name: String) {
    #expect(Mapping.entryID(CategoryAssignmentCloudRecordName(zoneName: Mapping.zoneName, recordName: name)) == nil)
  }

  @Test("A record of another zone is refused", arguments: ["", "other", "assignments-0", "Category-Assignments"])
  func otherZone(_ zone: String) {
    #expect(Mapping.entryID(CategoryAssignmentCloudRecordName(zoneName: zone, recordName: "5")) == nil)
  }

  @Test("A record needs a valid name, a publication time, and a label that is not blank")
  func assignmentValidation() throws {
    let valid = CategoryAssignmentFixtures.record(5, "tech")
    let value = try #require(Mapping.assignment(valid))
    #expect(value == CategoryAssignmentValue(entryID: 5, publishedAt: CategoryAssignmentFixtures.recordDate, label: "tech"))
    #expect(Mapping.cloudRecord(value) == valid)

    #expect(Mapping.assignment(CategoryAssignmentFixtures.record(5, nil)) == nil)
    #expect(Mapping.assignment(CategoryAssignmentFixtures.record(5, " \n")) == nil)
    #expect(Mapping.assignment(CategoryAssignmentFixtures.record(5, "tech", publishedAt: nil)) == nil)
  }
}
