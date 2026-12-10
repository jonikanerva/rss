import Foundation

extension Task where Failure == Never {
  /// The value of the task, or nil at once when the calling task is cancelled.
  /// The task keeps running, and the watcher task ends when it ends.
  func valueUnlessCancelled() async -> Success? {
    let (values, continuation) = AsyncStream<Success>.makeStream()
    Task<Void, Never> {
      continuation.yield(await value)
      continuation.finish()
    }
    for await value in values { return value }
    return nil
  }
}
