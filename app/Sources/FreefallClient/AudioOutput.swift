import CoreAudio
import Foundation

/// Where Freefall's voice comes out, for live talk: from headphones it never reaches the microphone, so the user can
/// talk over it; from speakers it does, as loud as the user (2026-12-21: it cut its own reply off).
public enum AudioOutput {
    /// The default output keeps sound away from the microphone: wired headphones, or a Bluetooth or USB headset.
    /// (A Bluetooth or USB speaker would echo: live talk then still needs the user to beat the echo it measured.)
    public static func keepsVoiceFromMic() -> Bool { current().isHeadphones }

    /// The default output: its name, how it is attached, and whether it keeps the voice from the microphone.
    public struct Output: Equatable, Sendable {
        public var name: String
        public var transport: String
        public var isHeadphones: Bool
        public var description: String { "\(AudioDevices.plain(name)) (\(transport)): \(isHeadphones ? "headphones" : "speakers")" }
    }

    /// Names that are headphones whatever they are attached with: Apple Silicon Macs list the headphone jack as
    /// a built-in device of its own ("External Headphones") that has no data source to ask (2026-12-22: earphones
    /// were taken for speakers, so the user could not talk over the voice).
    static let headphoneWords = ["headphone", "earphone", "airpods", "earpods", "buds", "headset", "beats", "earbud"]

    /// The rule, apart from asking Core Audio: Bluetooth and USB outputs are headsets; a built-in output is
    /// headphones when it is the headphone jack or named so; anything else only when named so.
    static func isHeadphones(name: String, transport: UInt32, jack: Bool) -> Bool {
        let named = headphoneWords.contains { name.lowercased().contains($0) }
        switch transport {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE, kAudioDeviceTransportTypeUSB: return true
        case kAudioDeviceTransportTypeBuiltIn: return named || jack
        default: return named
        }
    }

    public static func current() -> Output {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != 0 else { return Output(name: "?", transport: "none", isHeadphones: false) }
        var cfName: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        address.mSelector = kAudioObjectPropertyName
        let name = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &cfName) == noErr
            ? (cfName?.takeRetainedValue() as String?) ?? "?" : "?"
        var transport = UInt32(0)
        size = UInt32(MemoryLayout<UInt32>.size)
        address.mSelector = kAudioDevicePropertyTransportType
        _ = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport)
        let named = headphoneWords.contains { name.lowercased().contains($0) }
        switch transport {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return Output(name: name, transport: "Bluetooth", isHeadphones: true)
        case kAudioDeviceTransportTypeUSB:
            return Output(name: name, transport: "USB", isHeadphones: true)
        case kAudioDeviceTransportTypeBuiltIn:
            // The headphone jack: its own device on Apple Silicon (by name), or a data source ('hdpn') of the
            // built-in output on older Macs.
            var source = UInt32(0)
            size = UInt32(MemoryLayout<UInt32>.size)
            var sourceAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDataSource,
                                                           mScope: kAudioDevicePropertyScopeOutput,
                                                           mElement: kAudioObjectPropertyElementMain)
            let jack = AudioObjectGetPropertyData(device, &sourceAddress, 0, nil, &size, &source) == noErr && source == 0x6864_706E
            return Output(name: name, transport: "built-in", isHeadphones: named || jack)
        default:
            // HDMI, DisplayPort, AirPlay, virtual devices: speakers, unless the name says headphones.
            return Output(name: name, transport: "other \(transport)", isHeadphones: named)
        }
    }

    /// keepsVoiceFromMic, asked at most once a second (live talk checks it for every microphone chunk).
    public final class Cached: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        private var checkedAt = -Double.infinity
        private let check: () -> Bool
        public init(check: @escaping () -> Bool = AudioOutput.keepsVoiceFromMic) { self.check = check }
        public func callAsFunction() -> Bool {
            let now = ProcessInfo.processInfo.systemUptime
            if let fresh = lock.withLock({ now - checkedAt < 1 ? value : nil }) { return fresh }
            let v = check()
            lock.withLock {
                value = v
                checkedAt = now
            }
            return v
        }
    }
}

/// The Mac's default devices, for the live talk log when echo cancelling will not start: which microphone and
/// output, at what rate (voice processing joins the two).
public enum AudioDevices {
    static func property<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                            scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ empty: T) -> T? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var value = empty
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    /// A device name without its owner's name ("Sam's AirPods Pro" → "AirPods Pro"): the log goes into reports.
    public static func plain(_ name: String) -> String {
        guard let m = name.firstMatch(of: #/^[^'’]{1,40}['’]s\s+(.+)$/#) else { return name }
        return String(m.1)
    }

    public static func defaultInput() -> UInt32? {
        property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, AudioDeviceID(0))
            .flatMap { $0 == 0 ? nil : $0 }
    }

    static func defaultOutput() -> UInt32? {
        property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, AudioDeviceID(0))
            .flatMap { $0 == 0 ? nil : $0 }
    }

    static func name(_ device: AudioDeviceID) -> String {
        var address = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var cfName: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &cfName) == noErr else { return "?" }
        return (cfName?.takeRetainedValue() as String?) ?? "?"
    }

    /// Channels the device has in `scope` (input or output).
    static func channels(_ device: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: scope,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func describe(_ device: AudioDeviceID?, input: Bool) -> String {
        guard let device else { return "none" }
        let rate = property(device, kAudioDevicePropertyNominalSampleRate, Float64(0)) ?? 0
        let n = channels(device, scope: input ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput)
        return "\(plain(name(device))) \(Int(rate)) Hz \(n) ch"
    }

    /// "mic <name> 48000 Hz 1 ch (chosen; Mac default: <name> …), output <name> 48000 Hz 2 ch".
    public static func summary(chosenInput: UInt32?) -> String {
        let def = defaultInput()
        let mic: String
        if let chosen = chosenInput, chosen != def {
            mic = "mic \(describe(chosen, input: true)) (chosen; Mac default: \(describe(def, input: true)))"
        } else {
            mic = "mic \(describe(def, input: true))" + (chosenInput == nil ? "" : " (chosen, the Mac default)")
        }
        return "\(mic), output \(describe(defaultOutput(), input: false))"
    }
}
