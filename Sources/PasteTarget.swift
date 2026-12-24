import AppKit
import ApplicationServices

/// Where a dictation started, so its text can go back there.
final class PasteTarget {
    /// Written and read only on `FocusInspector`'s queue.
    fileprivate var focus: FocusInspector.Focus?
}

enum PasteDestination {
    /// Cmd-V now lands where it should. `field` and `precedingCharacter` are
    /// nil when the app does not expose them.
    case paste(field: AXUIElement?, precedingCharacter: Character?)
    /// Nowhere safe to paste: leave the text on the clipboard.
    case keepOnClipboard
}

/// All accessibility traffic for pasting runs here, off the main thread, so a
/// hung app can never freeze this one.
enum FocusInspector {
    private static let queue = DispatchQueue(label: "com.vishk23.rhapsode.focus", qos: .userInteractive)
    private static let messagingTimeout: Float = 0.25

    fileprivate struct Focus {
        let pid: pid_t
        let element: AXUIElement?
        let window: AXUIElement?
        let kind: FieldKind
    }

    static func captureStart() -> PasteTarget {
        let target = PasteTarget()
        queue.async { target.focus = currentFocus() }
        return target
    }

    /// Works out where the text should go, moving focus back to the starting
    /// field if needed. Calls `completion` on the main thread.
    static func resolve(start: PasteTarget?, completion: @escaping (PasteDestination) -> Void) {
        queue.async {
            let destination = destination(start: start?.focus)
            DispatchQueue.main.async { completion(destination) }
        }
    }

    private static func destination(start: Focus?) -> PasteDestination {
        let current = currentFocus()
        var facts = PasteFocusFacts(start: start?.kind, current: current?.kind ?? .unknown)
        if let start, let current {
            facts.sameApp = start.pid == current.pid
            facts.sameWindow = both(start.window, current.window).map { CFEqual($0, $1) }
            facts.sameElement = both(start.element, current.element).map { isSameField($0, $1) }
        }
        if let element = start?.element {
            facts.startElementAlive = string(element, kAXRoleAttribute) != nil
        }

        switch facts.decision {
        case .pasteHere:
            return paste(into: current?.element)
        case .returnToStart:
            guard let start, restore(start) else { return .keepOnClipboard }
            return paste(into: start.element)
        case .keepOnClipboard:
            return .keepOnClipboard
        }
    }

    private static func paste(into field: AXUIElement?) -> PasteDestination {
        .paste(field: field, precedingCharacter: field.flatMap(characterBeforeInsertionPoint))
    }

    /// Gives focus back to the starting element and confirms it arrived.
    private static func restore(_ start: Focus) -> Bool {
        guard let element = start.element else { return false }
        let app = appElement(start.pid)
        if let window = start.window, value(window, kAXMinimizedAttribute) as? Bool == true {
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        // Both, because macOS may ignore activate() from a background app.
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        NSRunningApplication(processIdentifier: start.pid)?.activate()

        let deadline = Date().addingTimeInterval(1)
        repeat {
            if let window = start.window {
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
            }
            AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            Thread.sleep(forTimeInterval: 0.06)
            if let now = currentFocus(), now.pid == start.pid,
               let focused = now.element, isSameField(focused, element) {
                return true
            }
        } while Date() < deadline
        return false
    }

    private static func currentFocus() -> Focus? {
        let frontmost = DispatchQueue.main.sync { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        // System-wide first: panels like Spotlight take the keyboard without
        // becoming the frontmost app. It waits on whichever app has focus for
        // seconds, so skip it when the front app is not answering.
        let frontmostAnswers = frontmost.map { string(appElement($0), kAXRoleAttribute) != nil } ?? true
        let systemWide = frontmostAnswers
            ? element(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute)
            : nil
        var pid = frontmost
        if let systemWide {
            var owner: pid_t = 0
            // Web content lives in helper processes that are not apps themselves.
            if AXUIElementGetPid(systemWide, &owner) == .success,
               let policy = NSRunningApplication(processIdentifier: owner)?.activationPolicy,
               policy != .prohibited {
                pid = owner
            }
        }
        guard let pid else { return nil }
        let app = appElement(pid)
        let focused = systemWide ?? element(app, kAXFocusedUIElementAttribute)
        var kind = FieldKind.unknown
        if let focused {
            kind = FieldKind.classify(
                role: string(focused, kAXRoleAttribute),
                hasTextSelection: value(focused, kAXSelectedTextRangeAttribute) != nil,
                bundleIdentifier: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
            )
        }
        return Focus(pid: pid, element: focused, window: element(app, kAXFocusedWindowAttribute), kind: kind)
    }

    /// Some apps hand out a new element object for the same field on each
    /// query, so an identical role and frame also counts.
    private static func isSameField(_ a: AXUIElement, _ b: AXUIElement) -> Bool {
        if CFEqual(a, b) { return true }
        guard let frameA = frame(a), let frameB = frame(b) else { return false }
        return frameA == frameB && string(a, kAXRoleAttribute) == string(b, kAXRoleAttribute)
    }

    private static func frame(_ element: AXUIElement) -> CGRect? {
        guard let position = value(element, kAXPositionAttribute),
              let size = value(element, kAXSizeAttribute),
              CFGetTypeID(position) == AXValueGetTypeID(),
              CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        var extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    /// Lets the paste decide whether it needs a leading space. nil at position 0
    /// or when the app has no text accessibility (secure fields included).
    private static func characterBeforeInsertionPoint(_ field: AXUIElement) -> Character? {
        guard let rawRange = value(field, kAXSelectedTextRangeAttribute),
              CFGetTypeID(rawRange) == AXValueGetTypeID() else { return nil }
        var selection = CFRange()
        guard AXValueGetValue(rawRange as! AXValue, .cfRange, &selection),
              selection.location > 0 else { return nil }

        var beforeRange = CFRange(location: selection.location - 1, length: 1)
        guard let beforeValue = AXValueCreate(.cfRange, &beforeRange) else { return nil }
        var stringRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            field,
            kAXStringForRangeParameterizedAttribute as CFString,
            beforeValue,
            &stringRef
        ) == .success, let string = stringRef as? String else { return nil }
        return string.first
    }

    private static func both<T>(_ a: T?, _ b: T?) -> (T, T)? {
        guard let a, let b else { return nil }
        return (a, b)
    }

    private static func appElement(_ pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, messagingTimeout)
        return app
    }

    private static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        value(element, attribute) as? String
    }

    /// The timeout is per element reference, so every one handed out gets it.
    private static func element(_ parent: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let value = value(parent, attribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = value as! AXUIElement
        AXUIElementSetMessagingTimeout(element, messagingTimeout)
        return element
    }
}
