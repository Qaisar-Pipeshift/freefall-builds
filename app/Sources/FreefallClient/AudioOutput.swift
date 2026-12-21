import CoreAudio
import Foundation

/// Where Freefall's voice comes out, for live talk: from headphones it never reaches the microphone, so the user can
/// talk over it; from speakers it does, as loud as the user (2026-12-21: it cut its own reply off).
public enum AudioOutput {
    /// The default output keeps sound away from the microphone: wired headphones, or a Bluetooth or USB headset.
    /// (A Bluetooth or USB speaker would echo: live talk then still needs the user to beat the echo it measured.)
    public static func keepsVoiceFromMic() -> Bool {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != 0 else { return false }
        var transport = UInt32(0)
        size = UInt32(MemoryLayout<UInt32>.size)
        address.mSelector = kAudioDevicePropertyTransportType
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr else { return false }
        switch transport {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE, kAudioDeviceTransportTypeUSB:
            return true
        case kAudioDeviceTransportTypeBuiltIn:
            // The built-in output: the headphone jack ('hdpn'), not the speakers ('ispk').
            var source = UInt32(0)
            size = UInt32(MemoryLayout<UInt32>.size)
            var sourceAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDataSource,
                                                           mScope: kAudioDevicePropertyScopeOutput,
                                                           mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(device, &sourceAddress, 0, nil, &size, &source) == noErr else { return false }
            return source == 0x6864_706E  // 'hdpn'
        default:
            return false  // HDMI, DisplayPort, AirPlay, virtual devices: speakers, as far as anyone knows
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
