import Carbon.HIToolbox
import Foundation

/// The key that types "v" with Command held, resolved ahead of the paste. Reading the keyboard
/// layout must happen on the main thread, so resolving it at paste time costs a main-thread
/// hop between the transcript and the paste; it is resolved while recording instead. A layout
/// switch clears the value, so the paste then resolves it again as it always did.
final class PasteKeyCodeCache: @unchecked Sendable {
  private let lock = NSLock()
  private var keyCode: CGKeyCode?
  /// Bumped by every layout change, so a resolve that was already running stores nothing stale.
  private var generation = 0
  private var observer: NSObjectProtocol?

  /// `observesLayoutChanges`: clear the value when the selected keyboard layout changes.
  init(observesLayoutChanges: Bool = true) {
    guard observesLayoutChanges else { return }
    observer = DistributedNotificationCenter.default().addObserver(
      forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
      object: nil,
      queue: nil
    ) { [weak self] _ in self?.invalidate() }
  }

  deinit {
    if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
  }

  /// The cached key, or nil when none has been resolved for the current layout.
  var value: CGKeyCode? { lock.withLock { keyCode } }

  /// Resolves the key with `resolve` and keeps it, unless the layout changed meanwhile.
  @discardableResult
  func resolve(with resolve: () -> CGKeyCode) -> CGKeyCode {
    let startedAt = lock.withLock { generation }
    let resolved = resolve()
    lock.withLock {
      guard generation == startedAt else { return }
      keyCode = resolved
    }
    return resolved
  }

  func invalidate() {
    lock.withLock {
      keyCode = nil
      generation += 1
    }
  }
}
