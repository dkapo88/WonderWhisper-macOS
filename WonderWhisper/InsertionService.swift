import Foundation
import AppKit
import Carbon.HIToolbox

/// What `DictationController` needs from text insertion; tests substitute a recorder of calls.
protocol DictationTextInserting: AnyObject {
    var useAXInsertion: Bool { get set }
    /// Returns how the text was handed over, for the dictation timing line.
    @discardableResult
    func insert(_ text: String, targetProcessIdentifier: pid_t?) -> DictationPasteMethod
    /// Does the slow parts of a paste ahead of it, while the user is still talking. It may
    /// block, so it is called off the dictation's critical path; skipping it changes nothing
    /// but the paste's speed.
    func prepareInsertion(targetBundleIdentifier: String?)
    /// Releases whatever `prepareInsertion` kept, when no paste will use it.
    func discardPreparedInsertion()
}

extension DictationTextInserting {
    func prepareInsertion(targetBundleIdentifier: String?) {}
    func discardPreparedInsertion() {}
}

final class InsertionService: DictationTextInserting {
    var useAXInsertion: Bool = false
    private static let syntheticPasteSuppressionDuration: TimeInterval = 0.35
    private let preparedClipboard = PreparedPasteboardSnapshot()
    private let pasteKeyCache = PasteKeyCodeCache()
    private let pasteScript = PasteAppleScript.shared

    /// Reads the clipboard (to restore it after the paste), resolves the Command-V key for the
    /// current keyboard layout and, for an app pasted into through System Events, compiles the
    /// paste script when Automation is already granted. Nothing is sent to any other app, so
    /// no permission prompt can appear because of it.
    func prepareInsertion(targetBundleIdentifier: String?) {
        preparedClipboard.prepare()
        pasteKeyCache.resolve(with: Self.currentLayoutPasteKeyCode)
        if let targetBundleIdentifier, prefersAppleScript(for: targetBundleIdentifier) {
            pasteScript.prepare(permission: PasteAppleScript.currentAutomationPermission())
        }
    }

    func discardPreparedInsertion() {
        preparedClipboard.discard()
    }

    @discardableResult
    func insert(_ text: String, targetProcessIdentifier: pid_t? = nil) -> DictationPasteMethod {
        let initialFront = NSWorkspace.shared.frontmostApplication
        AppLog.insertion.log("Insertion start targetPid=\(targetProcessIdentifier ?? -1, privacy: .public) frontmost=\(initialFront?.bundleIdentifier ?? "?", privacy: .public) textChars=\(text.count, privacy: .public)")
        let targetWasFrontmost = targetProcessIdentifier != nil
            && initialFront?.processIdentifier == targetProcessIdentifier
        let activatedTarget = activateTargetApplicationIfNeeded(processIdentifier: targetProcessIdentifier)
        let activeFront = NSWorkspace.shared.frontmostApplication
        AppLog.insertion.log("Insertion active target=\(activatedTarget, privacy: .public) alreadyFrontmost=\(targetWasFrontmost, privacy: .public) frontmost=\(activeFront?.bundleIdentifier ?? "?", privacy: .public)")
        #if DEBUG
        // QA only: never paste anywhere but the designated QA target app.
        if AppConfig.isQABuild,
           let allowed = AppConfig.defaults.string(forKey: QADefaultsKey.insertionTargetBundle),
           !allowed.isEmpty,
           activeFront?.bundleIdentifier != allowed {
            let front = activeFront?.bundleIdentifier ?? "?"
            AppLog.insertion.error("Insertion: QA guard skipped paste into \(front, privacy: .public)")
            return .qaGuard
        }
        #endif
        // Let a freshly activated app settle before pasting. A target that was already
        // frontmost needs no settling, so it skips the wait.
        if Self.needsActivationSettle(activatedTarget: activatedTarget, targetWasFrontmost: targetWasFrontmost) {
            Thread.sleep(forTimeInterval: 0.08)
        }

        // Special-case: if our app is frontmost, insert directly into the first responder text view
        if let bundleID = Bundle.main.bundleIdentifier,
           NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID,
           targetProcessIdentifier == nil || activatedTarget,
           insertIntoFirstResponder(text) {
            AppLog.dictation.log("Insertion: inserted into WonderWhisper first responder")
            return .firstResponder
        }
        // Strategy 1: AX direct insertion when enabled
        if useAXInsertion, setFocusedAXValue(text) {
            AppLog.dictation.log("Insertion: AX direct value set succeeded")
            return .axValue
        }
        // Fallback: write to pasteboard (optionally as rich text) + Command-V with clipboard restore
        let pb = NSPasteboard.general
        // The complete clipboard, to put back afterwards: the one read while recording when the
        // clipboard has not changed since, otherwise read now.
        let (snapshot, wasPrepared) = preparedClipboard.take(for: pb)
        AppLog.insertion.log("Insertion clipboard snapshot prepared=\(wasPrepared, privacy: .public)")
        pb.clearContents()

        // Prefer rich text (HTML/RTF) if enabled; always include plain text as a fallback
        let preferFormatted = AppConfig.defaults.bool(forKey: "insertion.pasteFormatted")
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        // Mark as transient to avoid cluttering clipboard history (Raycast, Paste, etc.)
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"))

        if preferFormatted, !Self.needsPlainText(text), let htmlData = Self.htmlForPaste(from: text) {
            // public.html
            item.setData(htmlData, forType: .html)
            // Some apps (Electron/web) explicitly look for text/html
            item.setData(htmlData, forType: NSPasteboard.PasteboardType("text/html"))
            // Deliberately no RTF: Cocoa text views prefer RTF over HTML when both are
            // present, and Apple's HTML importer builds real NSTextLists from <ul>/<ol>,
            // so HTML-only gives every target its best rendition.
        }
        pb.writeObjects([item])

        let ourChange = pb.changeCount
        // Paste strategy selection:
        // - Prefer AppleScript for known-problematic apps (Slack/Electron/Chromium/UpNote)
        // - Otherwise try AX menu Paste first
        // - Always fall back to synthesized Command+V if the chosen method fails
        let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
        AppLog.insertion.log("Insertion pasteboard prepared changeCount=\(ourChange, privacy: .public) frontBundle=\(frontBundle, privacy: .public)")
        let preferAppleScript = prefersAppleScript(for: frontBundle)
        // Ordered paste-method fallback. Each entry carries its own success logs for the
        // primary (first-tried) and fallback (second-tried) positions, so the messages match
        // the previous explicit branches exactly.
        let appleScriptStep = (
            method: DictationPasteMethod.appleScript,
            run: { self.pasteUsingAppleScript() },
            primaryLog: "Insertion: AppleScript paste succeeded",
            fallbackLog: "Insertion: AppleScript paste succeeded after AX failed"
        )
        let axStep = (
            method: DictationPasteMethod.axMenu,
            run: { self.axPressPasteInFrontApp() },
            primaryLog: "Insertion: AX menu paste succeeded",
            fallbackLog: "Insertion: AX menu paste succeeded after AppleScript failed"
        )
        let steps = preferAppleScript ? [appleScriptStep, axStep] : [axStep, appleScriptStep]
        let allFailedLog = preferAppleScript
            ? "Insertion: AppleScript and AX paste failed; synthesized Cmd+V"
            : "Insertion: AX and AppleScript paste failed; synthesized Cmd+V"
        var method: DictationPasteMethod?
        for (index, step) in steps.enumerated() {
            if step.run() {
                AppLog.dictation.log("\(index == 0 ? step.primaryLog : step.fallbackLog, privacy: .public)")
                method = step.method
                break
            }
        }
        let used: DictationPasteMethod
        if let method {
            used = method
        } else {
            used = synthesizeCmdV() ? .cgEvent : .notTrusted
            AppLog.dictation.log("\(allFailedLog, privacy: .public)")
        }
        let fast = AppConfig.defaults.bool(forKey: "insertion.fastMode")
        let delay: TimeInterval = fast ? 0.12 : 0.45
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.restorePasteboard(snapshot, ifChangeCountEquals: ourChange, orContentMatches: text)
        }
        return used
    }

    static func needsActivationSettle(activatedTarget: Bool, targetWasFrontmost: Bool) -> Bool {
        activatedTarget && !targetWasFrontmost
    }

    private func activateTargetApplicationIfNeeded(processIdentifier: pid_t?) -> Bool {
        guard let processIdentifier else { return false }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == processIdentifier { return true }
        guard let app = NSRunningApplication(processIdentifier: processIdentifier) else {
            AppLog.insertion.warning("Insertion: target app no longer running pid=\(processIdentifier, privacy: .public)")
            return false
        }
        if let bundleID = Bundle.main.bundleIdentifier, app.bundleIdentifier == bundleID { return false }

        let activate = {
            _ = app.activate(options: [])
        }

        if Thread.isMainThread {
            activate()
        } else {
            DispatchQueue.main.sync { activate() }
        }

        let deadline = Date().addingTimeInterval(0.6)
        while Date() < deadline {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == processIdentifier {
                AppLog.insertion.log("Insertion: reactivated target app \(app.bundleIdentifier ?? "?", privacy: .public) pid=\(processIdentifier, privacy: .public)")
                return true
            }
            usleep(20_000)
        }
        AppLog.insertion.warning("Insertion: target app did not become frontmost \(app.bundleIdentifier ?? "?", privacy: .public) pid=\(processIdentifier, privacy: .public)")
        return false
    }

    /// Whether `bundleID` is pasted into through System Events first (a known app, or the
    /// user's "always use AppleScript paste" setting).
    private func prefersAppleScript(for bundleID: String) -> Bool {
        shouldPreferAppleScript(for: bundleID)
            || AppConfig.defaults.bool(forKey: "insertion.useAppleScriptPaste")
    }

    private func shouldPreferAppleScript(for bundleID: String) -> Bool {
        // Known apps where CGEvent Cmd+V can be ignored intermittently
        let prefer: Set<String> = [
            "com.tinyspeck.slackmacgap",     // Slack
            "com.google.Chrome",             // Chrome
            "com.brave.Browser",             // Brave
            "com.microsoft.edgemac",         // Edge
            "org.mozilla.firefox",           // Firefox
            "com.getupnote.desktop",         // UpNote (Electron)
            "com.todesktop.230313mzl4w4u92", // Cursor
            "com.microsoft.VSCode"           // VS Code
        ]
        if prefer.contains(bundleID) { return true }
        // Heuristic: Electron-based apps often have bundle IDs containing "electron"
        return bundleID.lowercased().contains("electron")
    }

    private func pasteUsingAppleScript() -> Bool {
        // A declined Automation permission fails every time, so the next method runs at once.
        guard !pasteScript.isAutomationDenied else {
            AppLog.insertion.log("AppleScript paste skipped: Automation for System Events was declined")
            return false
        }
        suppressSyntheticPasteHotkeys()
        // Requires Automation (Apple Events) permission to control System Events
        return pasteScript.paste()
    }

    private func insertIntoFirstResponder(_ text: String) -> Bool {
        var success = false
        let insertBlock = {
            if let responder = NSApp.keyWindow?.firstResponder as? NSTextView {
                responder.insertText(text, replacementRange: responder.selectedRange())
                success = true
            }
        }
        if Thread.isMainThread {
            insertBlock()
        } else {
            DispatchQueue.main.sync {
                insertBlock()
            }
        }
        return success
    }

    private func setFocusedAXValue(_ text: String) -> Bool {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.25)
        var focused: AnyObject?
        let err = AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &focused)
        guard err == .success,
              let element = focused,
              CFGetTypeID(element) == AXUIElementGetTypeID() else { return false }
        let axElement = (element as! AXUIElement)
        AXUIElementSetMessagingTimeout(axElement, 0.25)
        let res = AXUIElementSetAttributeValue(axElement, kAXValueAttribute as CFString, text as CFTypeRef)
        return res == .success
    }

    /// False when the key event was not sent because Accessibility is not trusted.
    private func synthesizeCmdV() -> Bool {
        guard AccessibilityTrust.canPostSyntheticEvents() else {
            AppLog.insertion.error("Insertion: skipped Cmd+V, Accessibility not trusted (no-prompt mode)")
            return false
        }
        AppLog.insertion.log("Insertion: synthesizing Cmd+V")
        suppressSyntheticPasteHotkeys()
        let src = CGEventSource(stateID: .hidSystemState)
        let keyV = resolvePasteKeyCode()
        let keyCmd: CGKeyCode = 0x37 // left Command virtual key

        // Detect currently held modifiers that could interfere with paste (not Command)
        let modsToTempRelease: [CGKeyCode] = [
            CGKeyCode(kVK_Control), CGKeyCode(kVK_RightControl),
            CGKeyCode(kVK_Option),  CGKeyCode(kVK_RightOption),
            CGKeyCode(kVK_Shift),   CGKeyCode(kVK_RightShift)
        ].filter { CGEventSource.keyState(.hidSystemState, key: $0) }

        // Temporarily release interfering modifiers (do NOT touch Command)
        for code in modsToTempRelease {
            let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)
            up?.post(tap: .cghidEventTap)
        }

        // Explicit Command down
        let cmdDown = CGEvent(keyboardEventSource: src, virtualKey: keyCmd, keyDown: true)
        cmdDown?.post(tap: .cghidEventTap)

        // V down/up with Command flag set
        let vDown = CGEvent(keyboardEventSource: src, virtualKey: keyV, keyDown: true)
        vDown?.flags = .maskCommand
        vDown?.post(tap: .cghidEventTap)

        let vUp = CGEvent(keyboardEventSource: src, virtualKey: keyV, keyDown: false)
        vUp?.flags = .maskCommand
        vUp?.post(tap: .cghidEventTap)

        // Command up
        let cmdUp = CGEvent(keyboardEventSource: src, virtualKey: keyCmd, keyDown: false)
        cmdUp?.post(tap: .cghidEventTap)

        // Restore previously held modifiers — but ONLY those the user is still physically
        // holding. Re-pressing a modifier the user has since released (common when the dictation
        // hotkey itself is a modifier let go to end push-to-talk) would leave it stuck down.
        for code in modsToTempRelease {
            guard CGEventSource.keyState(.hidSystemState, key: code) else { continue }
            let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)
            down?.post(tap: .cghidEventTap)
        }
        return true
    }

    /// The key that types "v" with Command held under the current keyboard layout, so the
    /// Cmd+V fallback still pastes on Dvorak, AZERTY and similar. Resolved while recording
    /// (`prepareInsertion`); resolved here only when that did not happen or the layout changed.
    private func resolvePasteKeyCode() -> CGKeyCode {
        pasteKeyCache.value ?? pasteKeyCache.resolve(with: Self.currentLayoutPasteKeyCode)
    }

    /// Reads the current keyboard layout. Input-source APIs must run on the main thread.
    private static func currentLayoutPasteKeyCode() -> CGKeyCode {
        var keyCode = CGKeyCode(kVK_ANSI_V)
        let resolve = {
            guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else { return }
            keyCode = pasteKeyCode(inputSource: source)
        }
        if Thread.isMainThread {
            resolve()
        } else {
            DispatchQueue.main.sync { resolve() }
        }
        return keyCode
    }

    static func pasteKeyCode(inputSource: TISInputSource) -> CGKeyCode {
        guard let raw = TISGetInputSourceProperty(inputSource, kTISPropertyUnicodeKeyLayoutData) else {
            return CGKeyCode(kVK_ANSI_V)
        }
        let layoutData = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        return pasteKeyCode(layoutData: layoutData)
    }

    static func pasteKeyCode(layoutData: Data) -> CGKeyCode {
        layoutData.withUnsafeBytes { buffer -> CGKeyCode in
            guard let base = buffer.baseAddress, buffer.count >= MemoryLayout<UCKeyboardLayout>.size else {
                return CGKeyCode(kVK_ANSI_V)
            }
            let layout = base.assumingMemoryBound(to: UCKeyboardLayout.self)
            return pasteKeyCode { keyCode in
                var deadKeyState: UInt32 = 0
                var length = 0
                var chars = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(
                    layout, keyCode, UInt16(kUCKeyActionDown), UInt32((cmdKey >> 8) & 0xFF),
                    UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask),
                    &deadKeyState, chars.count, &length, &chars
                )
                return status == noErr ? String(utf16CodeUnits: chars, count: length) : nil
            }
        }
    }

    /// First key code whose Command character is "v", trying the ANSI V key first. Layouts
    /// with no such key (some non-Latin ones) keep the ANSI V key, which macOS also uses.
    static func pasteKeyCode(commandCharacter: (CGKeyCode) -> String?) -> CGKeyCode {
        let ansiV = CGKeyCode(kVK_ANSI_V)
        let candidates = [ansiV] + (0..<128).map { CGKeyCode($0) }.filter { $0 != ansiV }
        return candidates.first { commandCharacter($0)?.lowercased() == "v" } ?? ansiV
    }

    private func suppressSyntheticPasteHotkeys() {
        HotkeyManager.suppressActivation(for: Self.syntheticPasteSuppressionDuration)
    }

    private func axPressPasteInFrontApp() -> Bool {
        // Requires Accessibility permission; works under sandbox
        FrontmostAppMenu.pressEditMenuItem { item in
            // Looks like Paste: by title or by its Cmd+V shortcut
            var titleObj: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(item, kAXTitleAttribute as CFString, &titleObj)
            let title = (titleObj as? String)?.lowercased() ?? ""
            var cmdCharObj: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(item, kAXMenuItemCmdCharAttribute as CFString, &cmdCharObj)
            let cmdChar = (cmdCharObj as? String)?.lowercased()
            return title.contains("paste") || cmdChar == "v"
        }
    }

    // MARK: - Formatting helpers
    /// A leading space or a final line break (spoken-command output) would be lost in HTML,
    /// which trims both, so such text is pasted as plain text only.
    static func needsPlainText(_ text: String) -> Bool {
        text.first?.isWhitespace == true || text.hasSuffix("\n")
    }

    /// Markdown-ish dictation output → paste-ready HTML. Line-oriented: `- ` / `* ` bullets
    /// and `1. ` numbered items become real <ul>/<ol> lists (contiguous runs), everything
    /// else becomes paragraphs (blank line = paragraph break). Inline **bold**, *italic*,
    /// and `code` are converted; all other text is HTML-escaped. Static and pure for tests.
    static func htmlForPaste(from text: String) -> Data? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        let lines = trimmed
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")

        var body = ""
        var bullets: [String] = []
        var numbered: [String] = []
        var paragraph: [String] = []

        func flushLists() {
            if !bullets.isEmpty {
                body += "<ul>" + bullets.map { "<li>\($0)</li>" }.joined() + "</ul>"
                bullets.removeAll()
            }
            if !numbered.isEmpty {
                body += "<ol>" + numbered.map { "<li>\($0)</li>" }.joined() + "</ol>"
                numbered.removeAll()
            }
        }
        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            body += "<p>" + paragraph.joined(separator: "<br>") + "</p>"
            paragraph.removeAll()
        }

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                flushLists()
                flushParagraph()
                continue
            }
            if let bullet = listItemText(line, markers: ["- ", "* ", "• "]) {
                flushParagraph()
                if !numbered.isEmpty { flushLists() }
                bullets.append(inlineHTML(bullet))
                continue
            }
            if let item = orderedItemText(line) {
                flushParagraph()
                if !bullets.isEmpty { flushLists() }
                numbered.append(inlineHTML(item))
                continue
            }
            flushLists()
            paragraph.append(inlineHTML(line))
        }
        flushLists()
        flushParagraph()

        let html = """
        <!doctype html><html><head><meta charset="utf-8"></head><body>\(body)</body></html>
        """
        return html.data(using: .utf8)
    }

    private static func listItemText(_ line: String, markers: [String]) -> String? {
        for marker in markers where line.hasPrefix(marker) {
            return String(line.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    /// `1. text` / `2) text` → "text"; anything else nil.
    private static func orderedItemText(_ line: String) -> String? {
        guard let range = line.range(of: #"^\d{1,3}[.)]\s+"#, options: .regularExpression)
        else { return nil }
        return String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
    }

    /// Escape HTML, then convert **bold**, *italic*/_italic_, and `code` spans.
    static func inlineHTML(_ text: String) -> String {
        var escaped = text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        // Paired-token replacement; non-greedy so multiple spans on one line stay separate.
        for (pattern, tag) in [(#"\*\*(.+?)\*\*"#, "strong"),
                               (#"`([^`]+)`"#, "code"),
                               (#"(?<!\w)\*(\S(?:[^*\n]*\S)?)\*(?!\w)"#, "em"),
                               (#"(?<![\w])_([^_]+)_(?![\w])"#, "em")] {
            escaped = escaped.replacingOccurrences(
                of: pattern,
                with: "<\(tag)>$1</\(tag)>",
                options: .regularExpression
            )
        }
        return escaped
    }

    // MARK: - Clipboard restore
    private func restorePasteboard(_ snapshot: PasteboardSnapshot, ifChangeCountEquals changeCount: Int, orContentMatches text: String) {
        let pb = NSPasteboard.general
        // Do not clobber user clipboard if they copied something else since
        // If change count changed, check if the content is still effectively what we pasted.
        // This handles cases where clipboard managers or system events bump the count without content change.
        if pb.changeCount != changeCount {
             let current = pb.string(forType: .string)
             if current != text {
                 return
             }
        }
        snapshot.restore(to: pb)
    }
}
