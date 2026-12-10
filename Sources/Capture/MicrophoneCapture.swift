import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation

struct AudioInputDevice: Identifiable, Equatable, Hashable, Sendable {
    var id: String { uid }
    let uid: String
    let name: String
    let deviceID: AudioDeviceID
}

enum AudioInputDeviceDiscovery {
    static func availableInputDevices() -> [AudioInputDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceIDs
        ) == noErr else {
            return []
        }

        var devices: [AudioInputDevice] = []
        for deviceID in deviceIDs {
            guard hasInputChannels(deviceID),
                  let uid = stringProperty(deviceID, selector: kAudioDevicePropertyDeviceUID),
                  let name = stringProperty(deviceID, selector: kAudioObjectPropertyName) else {
                continue
            }
            devices.append(AudioInputDevice(uid: uid, name: name, deviceID: deviceID))
        }
        return devices.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        guard !uid.isEmpty else { return nil }
        return availableInputDevices().first { $0.uid == uid }?.deviceID
    }

    private static func hasInputChannels(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return false
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        let bufferList = raw.assumingMemoryBound(to: AudioBufferList.self)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, bufferList) == noErr else {
            return false
        }
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        return buffers.contains { $0.mNumberChannels > 0 }
    }

    private static func stringProperty(
        _ deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector
    ) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr,
              let cfString = value?.takeRetainedValue() else {
            return nil
        }
        return cfString as String
    }
}

@MainActor
protocol MicrophoneCapturing: AnyObject {
    var onAudio: (@Sendable ([Float], Double) -> Void)? { get set }
    var onError: (@Sendable (Error) -> Void)? { get set }
    func start(deviceUID: String) async throws
    func stop()
    func switchDevice(uid: String) throws
}

/// Captures the user's own voice from either a user-selected input device UID or
/// macOS's default input device through `AVAudioEngine`, emitting mono samples
/// together with the format's sample rate.
@MainActor
final class MicrophoneCapture: MicrophoneCapturing {

    enum CaptureError: LocalizedError {
        case notAuthorized
        case engineStart(Error)

        var errorDescription: String? {
            switch self {
            case .notAuthorized:
                String(localized: "Allow SameWave in System Settings › Privacy & Security › Microphone")
            case .engineStart(let error):
                String(localized: "Could not start the microphone: \(error.localizedDescription)")
            }
        }
    }

    /// Mono Float samples and their device sample rate. Called on an audio thread.
    var onAudio: (@Sendable ([Float], Double) -> Void)?
    var onError: (@Sendable (Error) -> Void)?

    private let engine = AVAudioEngine()
    private var configObserver: NSObjectProtocol?
    private var running = false
    private var selectedDeviceUID: String = ""

    // MARK: - Lifecycle

    /// Ensure mic permission, bind optional input device UID, then install a tap and start.
    func start(deviceUID: String = "") async throws {
        let authorized = await Self.requestMicAccess()
        guard authorized else { throw CaptureError.notAuthorized }
        selectedDeviceUID = deviceUID
        try installTapAndStart()
        registerConfigChangeListener()
        running = true
    }

    /// Hot-switch to another microphone device while capture is active.
    func switchDevice(uid: String) throws {
        guard uid != selectedDeviceUID else { return }
        selectedDeviceUID = uid
        guard running else { return }
        engine.stop()
        engine.reset()
        try installTapAndStart()
    }

    private func applyPreferredDeviceIfNeeded() {
        guard !selectedDeviceUID.isEmpty,
              var deviceID = AudioInputDeviceDiscovery.deviceID(forUID: selectedDeviceUID),
              let audioUnit = engine.inputNode.audioUnit else {
            return
        }
        AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &deviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
    }

    private func installTapAndStart() throws {
        let input = engine.inputNode
        applyPreferredDeviceIfNeeded()

        let format = input.outputFormat(forBus: 0)   // device's native format

        // Remove any prior tap (rebuild path) before installing a fresh one.
        input.removeTap(onBus: 0)
        let audioSink = onAudio
        let sampleRate = format.sampleRate
        let tap: @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void = { buffer, _ in
            audioSink?(Self.monoSamples(from: buffer), sampleRate)
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: format, block: tap)

        engine.prepare()
        do {
            try engine.start()
        } catch {
            throw CaptureError.engineStart(error)
        }
    }

    // MARK: - Device change → rebuild (seamless)

    private func registerConfigChangeListener() {
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.rebuildForDeviceChange() }
        }
    }

    /// The input device changed (Bluetooth dropped, cable plugged in, …). The
    /// engine has already stopped internally; reset and re-install against the
    /// new device's format, keeping the same `onAudio` consumer.
    private func rebuildForDeviceChange() {
        guard running else { return }
        engine.stop()
        engine.reset()
        do {
            try installTapAndStart()
        } catch {
            running = false
            onError?(error)
        }
    }

    func stop() {
        running = false
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    // MARK: - Helpers

    /// Downmix an interleaved/planar buffer to a mono `[Float]`.
    nonisolated private static func monoSamples(from buffer: AVAudioPCMBuffer) -> [Float] {
        let frames = Int(buffer.frameLength)
        guard frames > 0, let channelData = buffer.floatChannelData else { return [] }
        let channels = Int(buffer.format.channelCount)
        if channels <= 1 {
            return Array(UnsafeBufferPointer(start: channelData[0], count: frames))
        }
        // Average across channels for a clean mono downmix.
        var out = [Float](repeating: 0, count: frames)
        for ch in 0..<channels {
            let p = channelData[ch]
            for i in 0..<frames { out[i] += p[i] }
        }
        let scale = 1.0 / Float(channels)
        for i in 0..<frames { out[i] *= scale }
        return out
    }

    nonisolated private static func requestMicAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }
}
