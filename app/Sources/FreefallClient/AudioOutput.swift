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
        public var description: String { "\(name) (\(transport)): \(isHeadphones ? "headphones" : "speakers")" }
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
