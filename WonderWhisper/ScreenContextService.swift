import Foundation
import ApplicationServices
import AppKit
import Carbon.HIToolbox

final class ScreenContextService {
    private let termsCache = ScreenContextTermsCache()
    private let clipboardQueue = DispatchQueue(label: "com.wonderwhisper.screencontext.clipboard", qos: .userInitiated)
    
    func frontmostAppNameAndBundle() -> (name: String?, bundleId: String?) {
        let app = NSWorkspace.shared.frontmostApplication
        return (app?.localizedName, app?.bundleIdentifier)
    }

    func activeTextField() -> ActiveTextFieldContext? {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.25)
        var focused: AnyObject?
        let err = AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &focused)
        guard err == .success, let element = focused,
              CFGetTypeID(element) == AXUIElementGetTypeID() else {
            return nil
        }

        // CFGetTypeID check above ensures this is an AXUIElement
        let axElement = (element as! AXUIElement)
        AXUIElementSetMessagingTimeout(axElement, 0.25)
        // Avoid reading from secure inputs
        if isSecureTextElement(axElement) { return nil }

        // If there is already a selection, prefer that and avoid altering selection state
        if let existingSelection = selectedTextFast(), !existingSelection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            AppLog.dictation.log("Active text field: skipping because selected text exists (\(existingSelection.count) chars)")
            return nil
        }

        // The cursor belongs to the focused element, so it is only reported with that
        // element's own text.
        if let direct = copyValueAttribute(from: axElement) {
            return ActiveTextFieldContext(text: direct, cursorLocation: cursorLocation(in: axElement))
        }

        if let entireRange = copyEntireRangeValue(from: axElement) {
            return ActiveTextFieldContext(text: entireRange, cursorLocation: cursorLocation(in: axElement))
        }

        if let childValue = copyValueFromChildren(from: axElement) {
            return ActiveTextFieldContext(text: childValue, cursorLocation: nil)
        }

        if let selection = copySelectedValue(from: axElement), !selection.isEmpty {
            return ActiveTextFieldContext(text: selection, cursorLocation: nil)
        }

        return nil
    }

    /// The insertion point's UTF-16 offset in the element's text, when the element reports one.
    private func cursorLocation(in element: AXUIElement) -> Int? {
        var rangeValue: AnyObject?
        guard AXUIElementCopyAttributeValue(
            element, kAXSelectedTextRangeAttribute as CFString, &rangeValue
        ) == .success else { return nil }
        return Self.range(from: rangeValue)?.location
    }

    private static func range(from value: AnyObject?) -> CFRange? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange(location: 0, length: 0)
        // CFGetTypeID check above ensures this is an AXValue
        guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return range
    }

    private func copyValueFromChildren(from element: AXUIElement, depth: Int = 0) -> String? {
        if depth > 1 { return nil }

        AXUIElementSetMessagingTimeout(element, 0.25)
        var childrenObj: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenObj)
        guard err == .success, let children = childrenObj as? [AXUIElement] else { return nil }

        for child in children {
            if let val = copyValueAttribute(from: child), !val.isEmpty {
                return val
            }
            if let val = copyEntireRangeValue(from: child), !val.isEmpty {
                return val
            }
        }

        if depth == 0 {
            for child in children {
                if let val = copyValueFromChildren(from: child, depth: depth + 1) {
                    return val
                }
            }
        }
        return nil
    }

    private func copyValueAttribute(from element: AXUIElement) -> String? {
        var value: AnyObject?
        let err = AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value)
        guard err == .success else { return nil }
        return extractString(from: value)
    }

    private func copyEntireRangeValue(from element: AXUIElement) -> String? {
        guard let lengthNumber = numberOfCharacters(in: element) else { return nil }
        if lengthNumber <= 0 { return "" }

        var range = CFRange(location: 0, length: CFIndex(lengthNumber))
        guard let rangeValue = AXValueCreate(.cfRange, &range) else { return nil }
        var value: AnyObject?
        let err = AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXStringForRangeParameterizedAttribute as CFString,
            rangeValue,
            &value
        )
        guard err == .success else { return nil }
        return extractString(from: value)
    }

    private func copySelectedValue(from element: AXUIElement) -> String? {
        var selected: AnyObject?
        let err = AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &selected)
        guard err == .success else { return nil }
        return extractString(from: selected)
    }

    private func numberOfCharacters(in element: AXUIElement) -> Int? {
        var lengthValue: AnyObject?
        let lenErr = AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &lengthValue)
        guard lenErr == .success else { return nil }
        return (lengthValue as? NSNumber)?.intValue
    }

    private func isSecureTextElement(_ element: AXUIElement) -> Bool {
        var roleObj: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleObj)
        let role = roleObj as? String ?? ""
        if role == "AXSecureTextField" { return true }

        var subroleObj: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleObj) == .success {
            let subrole = subroleObj as? String ?? ""
            if subrole.localizedCaseInsensitiveContains("secure") { return true }
        }
        return false
    }

    private func extractString(from value: AnyObject?) -> String? {
        if let string = value as? String {
            return string
        }
        if let attributed = value as? NSAttributedString {
            return attributed.string
        }
        return nil
    }

    func selectedText() -> String? {
        // Try Accessibility APIs first (fast, non-destructive)
        let ax = readAXSelection()
        if let text = ax.text { return text }
        guard ax.canFallBack else { return nil }
        // AX could not read this app's selection at all; copy it through the pasteboard instead.
        return clipboardQueue.sync(execute: copySelectedTextNonDestructively)
    }

    func selectedTextFast() -> String? {
        // Fast path: AX only, no 600ms pasteboard fallback
        // Used during recording start for minimal latency
        readAXSelection().text
    }

    /// Whether an AX error means the app does not expose the asked-for value through
    /// Accessibility at all, which is the only case the pasteboard copy fallback is for.
    /// Success (even with nothing selected), Accessibility being off, or a bad argument are
    /// answers in their own right and never start a synthetic Command-C.
    static func axCannotRead(_ error: AXError) -> Bool {
        switch error {
        case .attributeUnsupported, .parameterizedAttributeUnsupported, .noValue,
             .notImplemented, .cannotComplete, .failure:
            return true
        default:
            return false
        }
    }

    /// Whether the pasteboard copy fallback may run after an AX read that returned no text.
    /// `rangeLength` is the selection range's length when AX reported the range.
    static func selectionNeedsCopyFallback(
        selectedText: AXError, selectedRange: AXError, rangeLength: Int?
    ) -> Bool {
        if selectedRange == .success, let rangeLength {
            // AX knows the selection: empty means nothing is selected; non-empty means text is
            // selected but its string could not be read.
            return rangeLength > 0
        }
        // No range. An empty selected-text answer is still an answer.
        if selectedText == .success { return false }
        return axCannotRead(selectedText) && axCannotRead(selectedRange)
    }

    /// AX-only read of the focused element's selection. `canFallBack` is true only when
    /// Accessibility could not read the selection (see `selectionNeedsCopyFallback`), never
    /// when it answered that nothing is selected.
    private func readAXSelection() -> (text: String?, canFallBack: Bool) {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.25)
        var focused: AnyObject?
        let err = AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &focused)
        guard err == .success, let element = focused else {
            return (nil, Self.axCannotRead(err))
        }
        guard CFGetTypeID(element) == AXUIElementGetTypeID() else { return (nil, false) }
        let axElement = (element as! AXUIElement)
        AXUIElementSetMessagingTimeout(axElement, 0.25)

        // Direct selected text
        var sel: AnyObject?
        let res = AXUIElementCopyAttributeValue(axElement, kAXSelectedTextAttribute as CFString, &sel)
        if res == .success, let s = sel as? String, !s.isEmpty { return (s, true) }

        // Range-based selected text
        var rangeValue: AnyObject?
        let res2 = AXUIElementCopyAttributeValue(axElement, kAXSelectedTextRangeAttribute as CFString, &rangeValue)
        if res2 == .success, let axRange = rangeValue {
            var strForRange: AnyObject?

            let paramRes = AXUIElementCopyParameterizedAttributeValue(
                axElement,
                kAXStringForRangeParameterizedAttribute as CFString,
                axRange,
                &strForRange
            )
            if paramRes == .success, let s = strForRange as? String, !s.isEmpty { return (s, true) }
        }
        let needsCopy = Self.selectionNeedsCopyFallback(
            selectedText: res,
            selectedRange: res2,
            rangeLength: Self.range(from: rangeValue)?.length
        )
        return (nil, needsCopy)
    }

    /// Captures the screen, reads its text and distils spelling terms from it.
    ///
    /// `onLocalTerms` receives the locally extracted terms as soon as the screen has been read,
    /// before the slower Apple Intelligence pass; the return value is the best result. Terms
    /// captured for this same window within the last few seconds are returned at once.
    /// The work runs in its own task, and cancelling the caller cancels that task, which stops
    /// the text recognition request and the on-device model instead of leaving them running.
    func captureFullScreenContextTerms(
        preferAccurate: Bool,
        onLocalTerms: @escaping @Sendable (ScreenContextPreprocessingResult) -> Void
    ) async -> ScreenContextPreprocessingResult? {
        let windowKey = ScreenContextWindowKey.frontmost()
        if let windowKey, let cached = termsCache.result(for: windowKey) {
            AppLog.screen.log("Screen context: reusing terms captured moments ago for this window")
            return cached
        }
        let cache = termsCache
        return await Self.runCancellable {
            let capture = ScreenCaptureService()
            let correctionHints = ScreenContextPreprocessor.defaultCorrectionHints()
            let preprocessor = ScreenContextPreprocessor(correctionHints: correctionHints)
            let result = await Self.screenContextTerms(
                capture: { await capture.captureActiveDisplayImage() },
                recognize: {
                    await capture.recognizeText(
                        in: $0, preferAccurate: preferAccurate, customWords: correctionHints
                    )
                },
                preprocess: { await preprocessor.preprocess(ocrText: $0, onLocalTerms: $1) },
                onLocalTerms: onLocalTerms
            )
            // Only a capture that ran to the end is worth reusing.
            if let windowKey, let result, !Task.isCancelled {
                cache.store(result, for: windowKey)
            }
            return result
        }
    }

    /// Runs `operation` in a task of its own at user-initiated priority (the caller may run
    /// lower) and ties its life to the caller's: cancelling the caller cancels `operation`.
    static func runCancellable<Value: Sendable>(
        _ operation: @escaping @Sendable () async -> Value
    ) async -> Value {
        let work = Task.detached(priority: .userInitiated, operation: operation)
        return await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
    }

    /// The capture pipeline, one stage after another, stopping between stages once cancelled.
    static func screenContextTerms<Image>(
        capture: () async -> Image?,
        recognize: (Image) async -> String?,
        preprocess: (String, @escaping (ScreenContextPreprocessingResult) -> Void) async
            -> ScreenContextPreprocessingResult?,
        onLocalTerms: @escaping (ScreenContextPreprocessingResult) -> Void
    ) async -> ScreenContextPreprocessingResult? {
        guard !Task.isCancelled, let image = await capture() else { return nil }
        guard !Task.isCancelled, let text = await recognize(image),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        guard !Task.isCancelled else { return nil }
        return await preprocess(text, onLocalTerms)
    }
}

private extension ScreenContextService {
    func restorePasteboard(_ snapshot: PasteboardSnapshot, ifChangeCountEquals changeCount: Int) {
        let pb = NSPasteboard.general
        guard pb.changeCount == changeCount else { return }
        snapshot.restore(to: pb)
    }

    func copySelectedTextNonDestructively() -> String? {
        // Avoid copying from ourselves
        if let bundleID = Bundle.main.bundleIdentifier,
           NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID {
            return nil
        }
        let pb = NSPasteboard.general
        let snap = PasteboardSnapshot()

        // Clear to isolate next copy
        pb.clearContents()
        let afterClear = pb.changeCount

        // Try AX menu "Copy" first; fallback to synthesizing Cmd+C
        if !axPressCopyInFrontApp() {
            synthesizeCmdC()
        }

        // Wait for the pasteboard to change (up to ~350ms) rather than a fixed sleep
        _ = waitForPasteboardChange(since: afterClear, timeout: 0.35)

        // Read best-effort string from pasteboard (plain text -> RTF)
        if let s = readStringFromPasteboard(), !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let observed = pb.changeCount
            restorePasteboard(snap, ifChangeCountEquals: observed)
            return s
        }

        // Retry once with a direct Cmd+C (some apps ignore the AX menu path intermittently)
        pb.clearContents()
        let afterClear2 = pb.changeCount
        synthesizeCmdC()
        _ = waitForPasteboardChange(since: afterClear2, timeout: 0.25)
        if let s2 = readStringFromPasteboard(), !s2.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let observed2 = pb.changeCount
            restorePasteboard(snap, ifChangeCountEquals: observed2)
            return s2
        }

        // Nothing captured; restore original clipboard if still untouched
        let observedFinal = pb.changeCount
        restorePasteboard(snap, ifChangeCountEquals: observedFinal)
        return nil
    }

    private func waitForPasteboardChange(since base: Int, timeout: TimeInterval) -> Int? {
        let pb = NSPasteboard.general
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let c = pb.changeCount
            if c > base { return c }
            usleep(10_000) // 10ms
        }
        return nil
    }

    private func readStringFromPasteboard() -> String? {
        let pb = NSPasteboard.general
        guard pb.pasteboardItems?.isEmpty == false else { return nil }
        if let s = pb.string(forType: .string), !s.isEmpty { return s }
        if let rtfData = pb.data(forType: .rtf),
           let attr = try? NSAttributedString(
                data: rtfData,
                options: [.documentType: NSAttributedString.DocumentType.rtf],
                documentAttributes: nil
           ) {
            let text = attr.string
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        }
        return nil
    }

    func axPressCopyInFrontApp() -> Bool {
        FrontmostAppMenu.pressItem { item in
            var titleObj: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(item, kAXTitleAttribute as CFString, &titleObj)
            let t = titleObj as? String ?? ""
            return t == "Copy" || t.localizedCaseInsensitiveContains("Copy")
        }
    }

    func synthesizeCmdC() {
        guard AccessibilityTrust.canPostSyntheticEvents() else { return }
        let src = CGEventSource(stateID: .hidSystemState)
        let keyC: CGKeyCode = CGKeyCode(kVK_ANSI_C)
        let down = CGEvent(keyboardEventSource: src, virtualKey: keyC, keyDown: true)
        down?.flags = .maskCommand
        let up = CGEvent(keyboardEventSource: src, virtualKey: keyC, keyDown: false)
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
}
