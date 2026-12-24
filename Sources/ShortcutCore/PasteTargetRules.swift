import Foundation

/// What a focused accessibility element is, as far as it can be told.
enum FieldKind: Equatable {
    case text
    /// Certainly somewhere typing goes nowhere.
    case notText
    /// Missing or ambiguous accessibility info, common in Electron apps.
    case unknown

    static func classify(role: String?, hasTextSelection: Bool, bundleIdentifier: String?) -> FieldKind {
        guard let role else { return .unknown }
        if ["AXTextField", "AXTextArea", "AXComboBox"].contains(role) { return .text }
        if hasTextSelection { return .unknown }
        // Deliberately short. Spreadsheets, canvases and remote desktops take a
        // paste while reporting tables, groups or images.
        if ["AXButton", "AXCheckBox", "AXRadioButton", "AXSlider", "AXMenuButton",
            "AXPopUpButton", "AXDisclosureTriangle", "AXLink", "AXColorWell"].contains(role) {
            return .notText
        }
        // The desktop and file lists. Renaming a file reports a text field.
        if bundleIdentifier == "com.apple.finder",
           ["AXScrollArea", "AXGroup", "AXList", "AXOutline", "AXTable", "AXBrowser"].contains(role) {
            return .notText
        }
        return .unknown
    }
}

enum PasteDecision: Equatable {
    case pasteHere
    case returnToStart
    case keepOnClipboard
}

/// Focus at paste time compared with focus when dictation started.
struct PasteFocusFacts: Equatable {
    /// nil when nothing was recorded at the start (setting off, Paste Again).
    var start: FieldKind?
    var current: FieldKind
    var sameApp = true
    /// nil when either side is unknown.
    var sameWindow: Bool?
    var sameElement: Bool?
    /// The starting element still answers, so focus can be given back to it.
    var startElementAlive = false

    var decision: PasteDecision {
        let here: PasteDecision = current == .notText ? .keepOnClipboard : .pasteHere
        // Started with nowhere to type: wherever the user is now is the intent.
        guard let start, start != .notText else { return here }
        let back: PasteDecision = startElementAlive ? .returnToStart : .keepOnClipboard

        if !sameApp { return back }
        if sameElement == true { return .pasteHere }
        if sameWindow == false { return back }
        // Same window: only two live, distinct text fields prove a move. A dead
        // original is usually the same field rebuilt by a web view.
        if start == .text, startElementAlive {
            if current == .text, sameElement == false { return .returnToStart }
            if current == .notText { return .returnToStart }
        }
        return here
    }
}
