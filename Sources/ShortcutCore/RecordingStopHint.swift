import Foundation

extension ShortcutBinding {
    /// Short form for the recording overlay: "Fn", "⌘Fn", "Right ⌥".
    var compactName: String {
        var name = displayName
        for (long, short) in [("Cmd ⌘", "⌘"), ("Ctrl ⌃", "⌃"), ("Option ⌥", "⌥"), ("Shift ⇧", "⇧"), ("Fn 🌐", "Fn")] {
            name = name.replacingOccurrences(of: long, with: short)
        }
        return name.replacingOccurrences(of: " + ", with: "")
    }
}

enum RecordingStopHint {
    static func text(for binding: ShortcutBinding) -> String {
        binding.isDisabled ? "Locked" : "\(binding.compactName) to stop"
    }
}
