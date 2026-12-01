import Foundation
import Testing

// MARK: - Async polling helper

/// The longest time that a test waits for a state. The limit only stops a test
/// that hangs: a state that arrives ends the wait at once. Keep the limit long,
/// because the gate runs the unit tests at the lowest priority, also while the
/// iOS Simulator boots, and a slow machine must not fail a test.
let asyncTestWaitLimit: Duration = .seconds(30)

/// Poll `condition` until it returns `true` or `asyncTestWaitLimit` elapses.
/// It records an issue on timeout without throwing, so the calling test decides
/// whether to assert on the post-condition state too.
///
/// `description` is interpolated into that timeout message, so the failure stays
/// specific even though the helper is generic. The closure is `@Sendable`, so a
/// caller reads actor state without crossing isolation by hand.
func waitUntil(
  _ description: String,
  condition: @Sendable () async -> Bool
) async throws {
  let deadline = ContinuousClock.now.advanced(by: asyncTestWaitLimit)
  while await condition() == false {
    if ContinuousClock.now >= deadline {
      Issue.record("Timed out waiting for: \(description)")
      return
    }
    try await Task.sleep(for: .milliseconds(5))
  }
}
