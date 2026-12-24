import CoreAudio
import Foundation

struct CoreAudioError: LocalizedError {
    let action: String
    let status: OSStatus
    var errorDescription: String? { "Could not \(action) (Core Audio error \(status))." }

    static func check(_ status: OSStatus, _ action: String) throws {
        guard status == noErr else { throw CoreAudioError(action: action, status: status) }
    }
}

/// Typed access to Core Audio's property API.
extension AudioObjectID {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    func read<T>(
        _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        initial: T
    ) -> T? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(self, &address, 0, nil, &size, $0)
        }
        return status == noErr ? value : nil
    }

    func flag(_ selector: AudioObjectPropertySelector) -> Bool { read(selector, initial: UInt32(0)) == 1 }

    func object(_ selector: AudioObjectPropertySelector) -> AudioObjectID? {
        read(selector, initial: AudioObjectID(kAudioObjectUnknown)).flatMap { $0 == kAudioObjectUnknown ? nil : $0 }
    }

    func string(_ selector: AudioObjectPropertySelector) -> String? {
        read(selector, initial: Unmanaged<CFString>?.none)?.map { $0.takeRetainedValue() as String }
    }

    func objects(_ selector: AudioObjectPropertySelector) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(self, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(self, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    /// The object for a value such as a device's UID or a process's pid.
    static func translate<T>(_ value: T, with selector: AudioObjectPropertySelector) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var input = value
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &input) {
            AudioObjectGetPropertyData(.system, &address, UInt32(MemoryLayout<T>.size), $0, &size, &id)
        }
        return status == noErr && id != kAudioObjectUnknown ? id : nil
    }

    static var ownProcess: AudioObjectID? {
        translate(getpid(), with: kAudioHardwarePropertyTranslatePIDToProcessObject)
    }
}

/// Watches one property for as long as it is kept.
final class CoreAudioListener {
    private let object: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let queue: DispatchQueue
    private let block: AudioObjectPropertyListenerBlock

    init(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        queue: DispatchQueue, onChange: @escaping () -> Void
    ) {
        self.object = object
        self.queue = queue
        address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeWildcard, mElement: kAudioObjectPropertyElementWildcard)
        block = { _, _ in onChange() }
        AudioObjectAddPropertyListenerBlock(object, &address, queue, block)
    }

    deinit { AudioObjectRemovePropertyListenerBlock(object, &address, queue, block) }
}
