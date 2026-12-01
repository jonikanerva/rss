import AppKit
import Foundation
import Testing

@testable import Feeder

extension SyncEngineTests {
  /// The window reads were pushed and retired, but no flush wrote them to the
  /// store. An offline relaunch still shows them as read.
  @Test
  func quitRecordsTheUnflushedReadsAndAnOfflineRelaunchShowsThemRead() async throws {
    let writer = try await DataWriterTestSupport.makeWriter()
    try await seedUnreadEntries([1, 2, 3, 4], in: writer)
    let quitting = makeEngine(writer: writer)
    quitting.recordPendingReads([1, 2], forWindow: UUID())
    quitting.recordPendingReads([3], forWindow: UUID())
    let delegate = FeederAppDelegate()
    delegate.syncEngine = quitting

    delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))

    let relaunched = makeEngine(writer: writer)
    await relaunched.applyQueuedReads()
    for id in 1...3 {
      #expect(try await isRead(id, in: writer) == true, "entry \(id)")
    }
    #expect(try await isRead(4, in: writer) == false)
    #expect(defaults.object(forKey: unflushedReadIDsUserDefaultsKey) == nil)
  }

  /// The quit record is not a push intent: a pushed read is not sent again.
  @Test
  func quitSendsNoSecondPushForAPushedRead() async throws {
    let client = FakeFeedbinClient()
    let (engine, _) = try await makeEngine(with: client)
    engine.recordPendingReads([1], forWindow: UUID())
    engine.queueReadIDs([1])
    await engine.pushPendingReads()
    let delegate = FeederAppDelegate()
    delegate.syncEngine = engine

    delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))

    await engine.pushPendingReads()
    #expect(await client.deleteUnreadEntriesCallLog == [[1]])
    #expect(queuedReadIDs.isEmpty)
  }
}
