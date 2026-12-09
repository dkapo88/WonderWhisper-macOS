import Carbon.HIToolbox
import Foundation
import Testing
@testable import WonderWhisper

/// The parts of a paste that are worked out ahead of it: the System Events script (and a
/// remembered Automation denial), the Command-V key for the keyboard layout, and which menu is
/// Edit. No script runs and no event is sent in these tests.
struct PastePreparationTests {
  final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 1_000
    var now: TimeInterval { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
  }

  /// Stands in for the script: answers with scripted error numbers and counts its runs.
  final class Script: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [Int?]
    private var runCount = 0
    private var compileCount = 0

    init(_ answers: [Int?]) { self.answers = answers }

    var runs: Int { lock.withLock { runCount } }
    var compiles: Int { lock.withLock { compileCount } }

    func run() -> Int? {
      lock.withLock { () -> Int? in
        runCount += 1
        return answers.isEmpty ? nil : answers.removeFirst()
      }
    }

    func compile() { lock.withLock { compileCount += 1 } }
  }

  private static func paste(_ script: Script, clock: Clock = Clock()) -> PasteAppleScript {
    PasteAppleScript(
      run: { script.run() }, precompile: { script.compile() }, denialLifetime: 300, clock: { clock.now }
    )
  }

  @Test func aDeniedScriptIsNotRunAgain() {
    let script = Script([PasteAppleScript.automationDeniedError, nil])
    let paste = Self.paste(script)
    #expect(!paste.isAutomationDenied)

    #expect(!paste.paste())
    #expect(paste.isAutomationDenied)
    #expect(script.runs == 1)

    // Every later paste skips the script, so the next paste method is tried at once.
    #expect(!paste.paste())
    #expect(!paste.paste())
    #expect(script.runs == 1)
  }

  @Test func otherFailuresAreNotRememberedAsADenial() {
    // -1712 is a timeout, 0 an error without a number: both may succeed next time.
    let script = Script([-1_712, 0, nil])
    let paste = Self.paste(script)
    #expect(!paste.paste())
    #expect(!paste.isAutomationDenied)
    #expect(!paste.paste())
    #expect(!paste.isAutomationDenied)
    #expect(paste.paste())
    #expect(script.runs == 3)
  }

  @Test func aDenialIsRetriedAfterItsLifetime() {
    let clock = Clock()
    let script = Script([PasteAppleScript.automationDeniedError, nil])
    let paste = Self.paste(script, clock: clock)
    #expect(!paste.paste())
    clock.advance(299)
    #expect(paste.isAutomationDenied)
    #expect(!paste.paste())
    #expect(script.runs == 1)

    // The user may have granted it in System Settings since.
    clock.advance(1)
    #expect(!paste.isAutomationDenied)
    #expect(paste.paste())
    #expect(script.runs == 2)
  }

  /// Preparing while recording never runs the script: it compiles only when Automation is
  /// already granted, and otherwise sends nothing that could raise the consent prompt.
  @Test func preparingNeverRunsTheScript() {
    let script = Script([])
    let paste = Self.paste(script)

    paste.prepare(permission: .unknown)
    #expect(script.compiles == 0)
    #expect(!paste.isAutomationDenied)

    paste.prepare(permission: .denied)
    #expect(script.compiles == 0)
    #expect(paste.isAutomationDenied)
    #expect(!paste.paste())

    paste.prepare(permission: .granted)
    #expect(script.compiles == 1)
    #expect(!paste.isAutomationDenied)
    #expect(script.runs == 0)
    #expect(paste.paste())
    #expect(script.runs == 1)
  }

  @Test func aGrantSeenWhilePreparingClearsARememberedDenial() {
    let script = Script([PasteAppleScript.automationDeniedError, nil])
    let paste = Self.paste(script)
    #expect(!paste.paste())
    #expect(paste.isAutomationDenied)
    paste.prepare(permission: .granted)
    #expect(paste.paste())
    #expect(script.runs == 2)
  }

  @Test func thePasteScriptSendsCommandVThroughSystemEvents() {
    #expect(PasteAppleScript.source.contains("tell application \"System Events\""))
    #expect(PasteAppleScript.source.contains("keystroke \"v\" using command down"))
    #expect(PasteAppleScript.automationDeniedError == -1_743)
  }

  @Test func thePasteKeyIsResolvedOnceUntilTheLayoutChanges() {
    let cache = PasteKeyCodeCache(observesLayoutChanges: false)
    #expect(cache.value == nil)
    var resolves = 0
    let dvorakV = CGKeyCode(kVK_ANSI_Period)
    let first = cache.resolve {
      resolves += 1
      return dvorakV
    }
    #expect(first == dvorakV)
    #expect(cache.value == dvorakV)
    #expect(resolves == 1)

    // A layout switch clears it; the paste then resolves again.
    cache.invalidate()
    #expect(cache.value == nil)
    let qwertyV = CGKeyCode(kVK_ANSI_V)
    let second = cache.resolve {
      resolves += 1
      return qwertyV
    }
    #expect(second == qwertyV)
    #expect(cache.value == qwertyV)
    #expect(resolves == 2)
  }

  /// A layout switch that lands while the key is being read must not leave the old key cached.
  @Test func aResolveThatRacedALayoutChangeIsNotKept() {
    let cache = PasteKeyCodeCache(observesLayoutChanges: false)
    let stale = CGKeyCode(kVK_ANSI_Period)
    let returned = cache.resolve {
      cache.invalidate()
      return stale
    }
    #expect(returned == stale)
    #expect(cache.value == nil)
  }

  @Test func theEditMenuIsFoundByTitleAmongTheMenuBarTitles() {
    #expect(FrontmostAppMenu.editMenuIndex(inTitles: ["Apple", "Notes", "File", "Edit", "View"]) == 3)
    #expect(FrontmostAppMenu.editMenuIndex(inTitles: [nil, "Safari", nil, "Edit"]) == 3)
    #expect(FrontmostAppMenu.editMenuIndex(inTitles: ["Apple", "Game", "Window"]) == nil)
    #expect(FrontmostAppMenu.editMenuIndex(inTitles: []) == nil)
    // Exact title only: "Editor" or "Edition" is another menu.
    #expect(FrontmostAppMenu.editMenuIndex(inTitles: ["Apple", "Editor", "Edition"]) == nil)
  }
}
