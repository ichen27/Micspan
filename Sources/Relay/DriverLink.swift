import CoreAudio
import Foundation

enum VirtualInput {
    static var device: AudioDeviceID {
        var property = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var uid = "com.ichen27.MicRelay.input" as CFString
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: device))
        let result = withUnsafePointer(to: &uid) { ptr in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property,
                 UInt32(MemoryLayout<CFString>.size), ptr, &size, &device)
        }
        return result == noErr ? device : AudioDeviceID(kAudioObjectUnknown)
    }

    static func status() -> (installed: Bool, reading: Bool) {
        let input = device
        guard input != kAudioObjectUnknown else { return (false, false) }
        var property = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size: UInt32 = 4
        let result = AudioObjectGetPropertyData(input, &property, 0, nil, &size, &value)
        return (true, result == noErr && value != 0)
    }
}

final class DriverLink {
    private let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    private var endpoint = DatagramPort.address("127.0.0.1", port: 49386)
    deinit { if fd >= 0 { close(fd) } }

    func write(_ samples: [Float]) -> Bool {
        guard samples.count == 480, fd >= 0 else { return false }
        var data = Data("MRL1".utf8)
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        return withUnsafePointer(to: &endpoint) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { destination in
                data.withUnsafeBytes {
                    sendto(fd, $0.baseAddress, $0.count, MSG_DONTWAIT, destination, size) == $0.count
                }
            }
        }
    }
}
