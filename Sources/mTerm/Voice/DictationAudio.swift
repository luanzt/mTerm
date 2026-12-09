import AudioToolbox
import AVFoundation
import CoreAudio

struct MicrophoneDevice: Identifiable, Equatable {
    let uid: String
    let name: String
    var id: String { uid }
}

/// Core Audio input devices, for the microphone picker and capture routing.
enum MicrophoneDevices {
    static func inputDevices() -> [MicrophoneDevice] {
        allDeviceIDs().compactMap { id in
            guard hasInput(id), let uid = stringProperty(id, kAudioDevicePropertyDeviceUID) else {
                return nil
            }
            return MicrophoneDevice(uid: uid, name: stringProperty(id, kAudioObjectPropertyName) ?? uid)
        }
    }

    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        allDeviceIDs().first { hasInput($0) && stringProperty($0, kAudioDevicePropertyDeviceUID) == uid }
    }

    private static func allDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func hasInput(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr && size > 0
    }

    private static func stringProperty(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr,
              let value else { return nil }
        return value.takeRetainedValue() as String
    }
}

protocol DictationAudioCapturing: AnyObject {
    /// Starts delivering microphone audio converted to `format`. Both callbacks
    /// run on the audio thread. Returns true when the preferred microphone was
    /// unavailable and the system default is used instead.
    func start(
        format: AVAudioFormat,
        microphoneUID: String?,
        onBuffer: @escaping (AVAudioPCMBuffer) -> Void,
        onLevel: @escaping (Float) -> Void
    ) throws -> Bool
    func stop()
}

final class DictationAudioCapture: DictationAudioCapturing {
    private var engine: AVAudioEngine?

    func start(
        format: AVAudioFormat,
        microphoneUID: String?,
        onBuffer: @escaping (AVAudioPCMBuffer) -> Void,
        onLevel: @escaping (Float) -> Void
    ) throws -> Bool {
        stop()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        var fellBack = false
        if let microphoneUID {
            if var device = MicrophoneDevices.deviceID(forUID: microphoneUID),
               let unit = input.audioUnit {
                fellBack = AudioUnitSetProperty(
                    unit,
                    kAudioOutputUnitProperty_CurrentDevice,
                    kAudioUnitScope_Global,
                    0,
                    &device,
                    UInt32(MemoryLayout<AudioDeviceID>.size)) != noErr
            } else {
                fellBack = true
            }
        }
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let converter = AVAudioConverter(from: inputFormat, to: format) else {
            throw DictationFailure.noMicrophone
        }
        let ratio = format.sampleRate / inputFormat.sampleRate
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { buffer, _ in
            onLevel(Self.level(of: buffer))
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
            guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
                return
            }
            var supplied = false
            var error: NSError?
            let status = converter.convert(to: converted, error: &error) { _, inputStatus in
                if supplied {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                supplied = true
                inputStatus.pointee = .haveData
                return buffer
            }
            if status != .error, converted.frameLength > 0 {
                onBuffer(converted)
            }
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw DictationFailure.noMicrophone
        }
        self.engine = engine
        return fellBack
    }

    func stop() {
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
    }

    /// RMS of the first channel mapped from −50…0 dBFS to 0…1.
    static func level(of buffer: AVAudioPCMBuffer) -> Float {
        let frames = Int(buffer.frameLength)
        guard frames > 0, let samples = buffer.floatChannelData?[0] else { return 0 }
        var sum: Float = 0
        for index in 0..<frames {
            sum += samples[index] * samples[index]
        }
        let rms = (sum / Float(frames)).squareRoot()
        guard rms > 0 else { return 0 }
        let decibels = 20 * log10(rms)
        return min(max((decibels + 50) / 50, 0), 1)
    }
}

/// Plays dictation-format audio back, for the Settings microphone test.
final class DictationAudioPlayer {
    private var engine: AVAudioEngine?

    func play(_ buffers: [AVAudioPCMBuffer], onFinish: @escaping () -> Void) {
        stop()
        guard let source = buffers.first?.format,
              let playback = AVAudioFormat(
                standardFormatWithSampleRate: source.sampleRate,
                channels: source.channelCount),
              let converter = AVAudioConverter(from: source, to: playback) else {
            onFinish()
            return
        }
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playback)
        let converted: [AVAudioPCMBuffer] = buffers.compactMap { buffer in
            guard let output = AVAudioPCMBuffer(pcmFormat: playback, frameCapacity: buffer.frameLength) else {
                return nil
            }
            do {
                try converter.convert(to: output, from: buffer)
            } catch {
                return nil
            }
            return output
        }
        guard !converted.isEmpty, (try? engine.start()) != nil else {
            onFinish()
            return
        }
        for (index, buffer) in converted.enumerated() {
            let isLast = index == converted.count - 1
            player.scheduleBuffer(
                buffer,
                completionCallbackType: .dataPlayedBack
            ) { _ in
                guard isLast else { return }
                DispatchQueue.main.async(execute: onFinish)
            }
        }
        player.play()
        self.engine = engine
    }

    func stop() {
        engine?.stop()
        engine = nil
    }
}
