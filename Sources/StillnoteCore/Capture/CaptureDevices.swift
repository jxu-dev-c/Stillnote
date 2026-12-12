import AVFoundation
import AppKit
import CoreAudio
import CoreGraphics
import Foundation

/// Core Audio metadata for the active output device, used to detect headphone/headset routes.
public struct AudioOutputDeviceInfo: Equatable, Sendable {
    public let name: String
    public let transportType: UInt32
    public let dataSource: UInt32?
    public let terminalTypes: [UInt32]

    public init(
        name: String, transportType: UInt32, dataSource: UInt32? = nil, terminalTypes: [UInt32] = []
    ) {
        self.name = name
        self.transportType = transportType
        self.dataSource = dataSource
        self.terminalTypes = terminalTypes
    }

    /// Four-character Core Audio data source code for the built-in headphone jack (`'hdpn'`).
    public static let headphoneDataSourceCode: UInt32 = 0x6864706E
    /// Four-character Core Audio data source code for built-in internal speakers (`'ispk'`).
    public static let internalSpeakerDataSourceCode: UInt32 = 0x6973706B

    /// True when playback on this output will not be picked up acoustically by the microphone
    /// (wired 3.5 mm headphones, USB headsets/headphones, or Bluetooth headphones/AirPods).
    public var isHeadphones: Bool {
        if terminalTypes.contains(UInt32(kAudioStreamTerminalTypeHeadphones)) {
            return true
        }
        if dataSource == Self.headphoneDataSourceCode {
            return true
        }
        let lowered = name.lowercased()
        let nameLooksLikeHeadphones = Self.headphoneNameHints.contains { lowered.contains($0) }
        if nameLooksLikeHeadphones {
            return true
        }
        let explicitlySpeaker = dataSource == Self.internalSpeakerDataSourceCode
            || terminalTypes.contains(UInt32(kAudioStreamTerminalTypeSpeaker))
            || terminalTypes.contains(UInt32(kAudioStreamTerminalTypeLFESpeaker))
            || Self.speakerNameHints.contains { lowered.contains($0) }
        switch transportType {
        case UInt32(kAudioDeviceTransportTypeBluetooth),
             UInt32(kAudioDeviceTransportTypeBluetoothLE),
             UInt32(kAudioDeviceTransportTypeUSB):
            return !explicitlySpeaker
        default:
            return false
        }
    }

    private static let headphoneNameHints = [
        "headphone", "headset", "airpod", "earpod", "earphone", "earbud", "beats", "pods", "buds",
    ]
    private static let speakerNameHints = ["speaker", "homepod", "soundbar"]
}

public struct CaptureDevice: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public init(id: String, name: String) { self.id = id; self.name = name }
}

public struct CaptureDisplay: Identifiable, Hashable, Sendable {
    public let id: UInt32
    public let name: String
    public init(id: UInt32, name: String) { self.id = id; self.name = name }
}

public struct CapturePermissions: Sendable {
    public enum Microphone: String, Sendable { case authorized, denied, restricted, notDetermined, unknown }
    public let microphone: Microphone
    public let screenAndSystemAudio: Bool

    public init(microphone: Microphone, screenAndSystemAudio: Bool) {
        self.microphone = microphone
        self.screenAndSystemAudio = screenAndSystemAudio
    }

    public var granted: Bool { microphone == .authorized && screenAndSystemAudio }
}

public struct CaptureCapabilities: Sendable {
    public let available: Bool
    public let reason: String?
    public let microphones: [CaptureDevice]
    public let displays: [CaptureDisplay]
    public let defaultDisplayID: UInt32?

    public init(
        available: Bool, reason: String?, microphones: [CaptureDevice], displays: [CaptureDisplay],
        defaultDisplayID: UInt32?
    ) {
        self.available = available
        self.reason = reason
        self.microphones = microphones
        self.displays = displays
        self.defaultDisplayID = defaultDisplayID
    }
}

/// Device discovery and permission state. Enumeration never opens a capture stream,
/// so it cannot trigger a macOS permission prompt on its own.
public enum CaptureDeviceCatalog {
    public static func microphones() -> [CaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified
        ).devices.map { CaptureDevice(id: $0.uniqueID, name: $0.localizedName) }
    }

    public static func displays() -> [CaptureDisplay] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        CGGetActiveDisplayList(32, &ids, &count)
        let screens = NSScreen.screens
        let main = CGMainDisplayID()
        return ids.prefix(Int(count)).map { id in
            let screen = screens.first {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
            }
            let name = screen?.localizedName ?? "Display \(id)"
            return CaptureDisplay(id: id, name: name + (id == main ? " (main)" : ""))
        }
    }

    public static func permissions() -> CapturePermissions {
        let microphone: CapturePermissions.Microphone
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: microphone = .authorized
        case .denied: microphone = .denied
        case .restricted: microphone = .restricted
        case .notDetermined: microphone = .notDetermined
        @unknown default: microphone = .unknown
        }
        return CapturePermissions(
            microphone: microphone, screenAndSystemAudio: CGPreflightScreenCaptureAccess()
        )
    }

    /// Opens the macOS prompts without starting a recording.
    @discardableResult
    public static func requestPermissions() async -> CapturePermissions {
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        _ = CGRequestScreenCaptureAccess()
        return permissions()
    }

    public static func capabilities() -> CaptureCapabilities {
        guard ProcessInfo.processInfo.isOperatingSystemAtLeast(
            .init(majorVersion: 15, minorVersion: 0, patchVersion: 0)
        ) else {
            return CaptureCapabilities(
                available: false, reason: "Native capture requires macOS 15 or newer.",
                microphones: [], displays: [], defaultDisplayID: nil
            )
        }
        let displays = displays()
        return CaptureCapabilities(
            available: !displays.isEmpty,
            reason: displays.isEmpty ? "No display was found to attach the capture stream to." : nil,
            microphones: microphones(),
            displays: displays,
            defaultDisplayID: CGMainDisplayID()
        )
    }

    /// Reads Core Audio metadata for the current default system output device without opening
    /// any audio stream or triggering a permission prompt.
    public static func defaultOutputDevice() -> AudioOutputDeviceInfo? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device
        ) == noErr, device != kAudioObjectUnknown else {
            return nil
        }

        let name = stringProperty(device, selector: kAudioObjectPropertyName) ?? ""
        let transportType = uint32Property(
            device, selector: kAudioDevicePropertyTransportType, scope: kAudioObjectPropertyScopeGlobal
        ) ?? UInt32(kAudioDeviceTransportTypeUnknown)
        let dataSource = uint32Property(
            device, selector: kAudioDevicePropertyDataSource, scope: kAudioDevicePropertyScopeOutput
        )
        let terminalTypes = outputStreamIDs(for: device).compactMap { stream in
            uint32Property(
                stream, selector: kAudioStreamPropertyTerminalType, scope: kAudioObjectPropertyScopeGlobal
            )
        }
        return AudioOutputDeviceInfo(
            name: name, transportType: transportType, dataSource: dataSource, terminalTypes: terminalTypes
        )
    }

    private static func uint32Property(
        _ object: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope
    ) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(object, &address) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func stringProperty(_ object: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func outputStreamIDs(for device: AudioObjectID) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var streams = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.stride)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &streams) == noErr else { return [] }
        return Array(streams.prefix(Int(size) / MemoryLayout<AudioObjectID>.stride))
    }
}
