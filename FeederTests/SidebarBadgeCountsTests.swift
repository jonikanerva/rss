import Testing

@testable import Feeder

/// The unread badges of the scopes: the cached snapshot less the optimistic
/// reads, floored at zero, with no double count for an ID that is no longer
/// unread in the snapshot.
struct SidebarBadgeCountsTests {
  private static let snapshot = UnreadCountsSnapshot(
    categoryCounts: ["apple": 2, "world": 1],
    folderCounts: ["technology": 2],
    unreadFeedbinEntryIDs: [1, 2, 3, 4],
    unreadIDByCategory: ["apple": [1, 2], "world": [3]],
    unreadIDByFolder: ["technology": [1, 2]],
    totalUnread: 4)

  @Test
  func noPendingReadsShowTheSnapshot() {
    let counts = SidebarBadgeCounts(snapshot: Self.snapshot, pendingReadIDs: [])
    #expect(counts.allArticles == 4)
    #expect(counts.byFolder == ["technology": 2])
    #expect(counts.byCategory == ["apple": 2, "world": 1])
  }

  @Test
  func pendingReadsLeaveEveryAxis() {
    let counts = SidebarBadgeCounts(snapshot: Self.snapshot, pendingReadIDs: [1, 3])
    #expect(counts.allArticles == 2)
    #expect(counts.byFolder == ["technology": 1])
    #expect(counts.byCategory == ["apple": 1])
  }

  /// ID 9 is not unread in the snapshot, for example after a read on another
  /// device, so it subtracts nothing.
  @Test
  func pendingReadOutsideTheSnapshotSubtractsNothing() {
    let counts = SidebarBadgeCounts(snapshot: Self.snapshot, pendingReadIDs: [9])
    #expect(counts.allArticles == 4)
    #expect(counts.byCategory == ["apple": 2, "world": 1])
  }
}
