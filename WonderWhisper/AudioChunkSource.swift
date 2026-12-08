import Foundation

/// Hands PCM16 chunks from the audio callback to a streaming provider's sender task.
/// Chunks come out whole and in order; empty chunks are ignored. Safe to call from any thread.
final class AudioChunkSource: @unchecked Sendable {
  enum SendResult {
    case enqueued
    case dropped
    case terminated
  }

  private let bufferingPolicy: AsyncStream<Data>.Continuation.BufferingPolicy
  private let lock = NSLock()
  private var continuation: AsyncStream<Data>.Continuation?

  init(bufferingPolicy: AsyncStream<Data>.Continuation.BufferingPolicy = .unbounded) {
    self.bufferingPolicy = bufferingPolicy
  }

  func startSession() -> AsyncStream<Data> {
    lock.lock()
    continuation?.finish()
    continuation = nil
    lock.unlock()

    return AsyncStream(bufferingPolicy: bufferingPolicy) { [weak self] continuation in
      self?.lock.lock()
      self?.continuation = continuation
      self?.lock.unlock()
    }
  }

  @discardableResult
  func send(_ data: Data) -> SendResult {
    guard !data.isEmpty else { return .enqueued }
    lock.lock()
    let continuation = continuation
    lock.unlock()
    guard let continuation else { return .terminated }
    switch continuation.yield(data) {
    case .enqueued:
      return .enqueued
    case .dropped:
      return .dropped
    case .terminated:
      return .terminated
    @unknown default:
      return .terminated
    }
  }

  func finish() {
    lock.lock()
    let continuation = continuation
    self.continuation = nil
    lock.unlock()
    continuation?.finish()
  }
}
