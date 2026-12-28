import CoreAudio
import Foundation

/// The name of the Mac's sound output, such as AirPods, for the music view.
/// The built-in speakers are no news, so they have no name here.
@MainActor
final class SoundOutput {
    private(set) var name: String?
    var onChange: (() -> Void)?
    private let read: @MainActor () -> String?
    private let watch: @MainActor (@escaping @MainActor () -> Void) -> () -> Void
    private var stopWatching: (() -> Void)?

    init(read: @escaping @MainActor () -> String? = SoundOutput.current,
         watch: @escaping @MainActor (@escaping @MainActor () -> Void) -> () -> Void = SoundOutput.watchDefault) {
        self.read = read
        self.watch = watch
    }

    /// Only while something plays. Nothing asks Core Audio otherwise.
    func listen(_ on: Bool) {
        guard on != (stopWatching != nil) else { return }
        guard on else {
            stopWatching?()
            stopWatching = nil
            name = nil
            return
        }
        stopWatching = watch { [weak self] in self?.update() }
        name = read()
    }

    private func update() {
        guard stopWatching != nil else { return }
        let next = read()
        guard next != name else { return }
        name = next
        onChange?()
    }

    nonisolated static func label(name: String?, transport: UInt32?, port: UInt32?) -> String? {
        // Wired headphones are a built-in device too, on another port.
        if transport == kAudioDeviceTransportTypeBuiltIn, port == nil || port == 0x6973_706B { return nil } // 'ispk'
        let clean = name?.components(separatedBy: .controlCharacters.union(.newlines)).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces) ?? ""
        if clean.count > 24 { return clean.prefix(23) + "…" }
        return clean.isEmpty ? nil : clean
    }

    static func current() -> String? {
        guard let device: AudioObjectID = value(of: AudioObjectID(kAudioObjectSystemObject), defaultOutput, 0),
              device != kAudioObjectUnknown else { return nil }
        var address = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: name))
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name) == noErr else { return nil }
        return label(name: name?.takeRetainedValue() as String?,
                     transport: value(of: device, property(kAudioDevicePropertyTransportType), 0),
                     port: value(of: device, property(kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput), 0))
    }

    static func watchDefault(_ changed: @escaping @MainActor () -> Void) -> () -> Void {
        var address = defaultOutput
        let block: AudioObjectPropertyListenerBlock = { _, _ in MainActor.assumeIsolated { changed() } }
        let system = AudioObjectID(kAudioObjectSystemObject)
        AudioObjectAddPropertyListenerBlock(system, &address, .main, block)
        return {
            var address = defaultOutput
            AudioObjectRemovePropertyListenerBlock(system, &address, .main, block)
        }
    }

    nonisolated private static var defaultOutput: AudioObjectPropertyAddress { property(kAudioHardwarePropertyDefaultOutputDevice) }

    nonisolated private static func property(_ selector: AudioObjectPropertySelector,
                                             _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
        -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    nonisolated private static func value(of object: AudioObjectID, _ property: AudioObjectPropertyAddress,
                                          _ empty: UInt32) -> UInt32? {
        var property = property, value = empty
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }
}
