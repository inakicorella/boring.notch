//
//  CallAudioRecorder.swift
//  boringNotch
//
//  Finds a running Zoom / Teams call and writes its two sides (your microphone
//  and what the call app plays) to one audio file.
//

import AudioToolbox
import AVFoundation
import CoreAudio

private func audioValue<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T) -> T? {
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) }
    return status == noErr ? value : nil
}

private func audioString(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    audioValue(object, selector, nil as Unmanaged<CFString>?)??.takeRetainedValue() as String?
}

private func audioObjects(
    _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
) -> [AudioObjectID] {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
    var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &objects) == noErr else { return [] }
    return Array(objects.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
}

/// What a call app is doing with audio at this moment.
@available(macOS 14.2, *)
struct CallAudio {
    /// Bundle id prefixes: both apps run calls from helper processes too.
    static let apps = [(name: "Zoom", prefix: "us.zoom."), (name: "Teams", prefix: "com.microsoft.teams2")]

    let app: String
    let processes: [AudioObjectID]
    let usesMic: Bool
    let playsSound: Bool
    /// The microphone the call uses, or the default one when it can't be told.
    let micUID: String?

    static func current() -> [CallAudio] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let all = audioObjects(system, kAudioHardwarePropertyProcessObjectList)
            .map { ($0, audioString($0, kAudioProcessPropertyBundleID) ?? "") }
        return apps.compactMap { app in
            let mine = all.filter { $0.1.hasPrefix(app.prefix) }.map(\.0)
            guard !mine.isEmpty else { return nil }
            let recording = mine.filter { (audioValue($0, kAudioProcessPropertyIsRunningInput, UInt32(0)) ?? 0) != 0 }
            // Call apps wrap the mic in a private aggregate for echo cancelling; that one can't be shared.
            let mic = recording
                .flatMap { audioObjects($0, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput) }
                .first { device in
                    audioValue(device, kAudioDevicePropertyTransportType, UInt32(0)) != kAudioDeviceTransportTypeAggregate
                        && !audioObjects(device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput).isEmpty
                } ?? audioValue(system, kAudioHardwarePropertyDefaultInputDevice, AudioDeviceID(0))
            return CallAudio(
                app: app.name,
                processes: mine.sorted(),
                usesMic: !recording.isEmpty,
                playsSound: mine.contains { (audioValue($0, kAudioProcessPropertyIsRunningOutput, UInt32(0)) ?? 0) != 0 },
                micUID: mic.flatMap { audioString($0, kAudioDevicePropertyDeviceUID) }
            )
        }
    }
}

@available(macOS 14.2, *)
extension CallAudio {
    /// No call app: the default microphone and everything the Mac plays (no processes = all of them).
    @MainActor static func everything() -> CallAudio {
        let mic = audioValue(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, AudioDeviceID(0))
        return CallAudio(
            app: MeetingRecorder.everythingName, processes: [], usesMic: true, playsSound: true,
            micUID: mic.flatMap { audioString($0, kAudioDevicePropertyDeviceUID) }
        )
    }
}

/// One recording. The mic and a tap on the call app sit in one aggregate device,
/// so both arrive in the same callback on the same clock and can't drift apart.
@available(macOS 14.2, *)
final class CallAudioRecorder {
    struct Failure: LocalizedError {
        let step: String
        let status: OSStatus
        var errorDescription: String? { "\(step) (\(status))" }
    }

    let url: URL
    let micUID: String
    private var tappedProcesses: [AudioObjectID]
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioDeviceID(0)
    private var proc: AudioDeviceIOProcID?
    private var file: ExtAudioFileRef?
    private var sampleRate: Double = 0
    private let queue = DispatchQueue(label: "boringNotch.callRecorder", qos: .userInitiated)

    // Only touched on `queue`.
    private var mix: [Float] = []
    private var frames: Int64 = 0
    private var heardCall = false
    private var writeError: OSStatus = noErr

    /// `url` must end in .aac: unlike .m4a, that stays playable if the app dies mid-call.
    init(url: URL, micUID: String, processes: [AudioObjectID]) throws {
        self.url = url
        self.micUID = micUID
        tappedProcesses = processes
        do { try start() } catch {
            tearDown()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private func start() throws {
        func check(_ step: String, _ status: OSStatus) throws {
            if status != noErr { throw Failure(step: step, status: status) }
        }
        let description = Self.tapDescription(tappedProcesses)
        try check("tap", AudioHardwareCreateProcessTap(description, &tap))
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "boringNotchCallRecorder",
            kAudioAggregateDeviceUIDKey: "com.boringnotch.callrecorder.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: micUID,
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceIsStackedKey: 0,
            kAudioAggregateDeviceTapAutoStartKey: 0,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: micUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: 1]]
        ]
        try check("device", AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device))
        sampleRate = audioValue(device, kAudioDevicePropertyNominalSampleRate, Float64(0)) ?? 0
        guard sampleRate > 0 else { throw Failure(step: "sample rate", status: kAudioHardwareUnspecifiedError) }

        var output = AudioStreamBasicDescription()
        output.mSampleRate = 48000
        output.mFormatID = kAudioFormatMPEG4AAC
        output.mChannelsPerFrame = 1
        try check("file", ExtAudioFileCreateWithURL(url as CFURL, kAudioFileAAC_ADTSType, &output, nil, AudioFileFlags.eraseFile.rawValue, &file))
        guard let file else { throw Failure(step: "file", status: kAudioHardwareUnspecifiedError) }
        var input = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagsNativeFloatPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0
        )
        try check("format", ExtAudioFileSetProperty(
            file, kExtAudioFileProperty_ClientDataFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &input
        ))

        try check("callback", AudioDeviceCreateIOProcIDWithBlock(&proc, device, queue) { [weak self] _, buffers, _, _, _ in
            self?.write(UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffers)))
        })
        try check("start", AudioDeviceStart(device, proc))
    }

    private func write(_ buffers: UnsafeMutableAudioBufferListPointer) {
        guard let file, let first = buffers.first(where: { $0.mNumberChannels > 0 && $0.mDataByteSize > 0 }) else { return }
        let count = Int(first.mDataByteSize) / MemoryLayout<Float>.size / Int(first.mNumberChannels)
        mix.removeAll(keepingCapacity: true)
        mix.append(contentsOf: repeatElement(0, count: count))
        // Sub-devices come first and the tap last.
        for (index, buffer) in buffers.enumerated() {
            guard let data = buffer.mData?.assumingMemoryBound(to: Float.self), buffer.mNumberChannels > 0 else { continue }
            let channels = Int(buffer.mNumberChannels)
            let available = min(count, Int(buffer.mDataByteSize) / MemoryLayout<Float>.size / channels)
            let isCall = index == buffers.count - 1 && buffers.count > 1
            for frame in 0..<available {
                var sum: Float = 0
                for channel in 0..<channels { sum += data[frame * channels + channel] }
                if isCall, sum != 0 { heardCall = true }
                mix[frame] += sum / Float(channels)
            }
        }
        for frame in 0..<count { mix[frame] = max(-1, min(1, mix[frame])) }
        let status = mix.withUnsafeMutableBytes { bytes in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress
            ))
            return ExtAudioFileWrite(file, UInt32(count), &list)
        }
        if status == noErr { frames += Int64(count) } else { writeError = status }
    }

    struct Progress {
        let frames: Int64
        let heardCall: Bool
        let writeError: OSStatus
    }

    var progress: Progress {
        queue.sync { Progress(frames: frames, heardCall: heardCall, writeError: writeError) }
    }

    /// False once the mic changed its rate under us (AirPods do), which would record at the wrong speed.
    var rateIsUnchanged: Bool { audioValue(device, kAudioDevicePropertyNominalSampleRate, Float64(0)) == sampleRate }

    /// Call apps start helper processes mid-call. A running tap can't be edited, so
    /// swap in a new one that covers them all; the file carries on. False if that failed.
    func follow(_ processes: [AudioObjectID]) -> Bool {
        guard processes != tappedProcesses else { return true }
        let description = Self.tapDescription(processes)
        var newTap = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateProcessTap(description, &newTap) == noErr else { return false }
        var address = AudioObjectPropertyAddress(mSelector: kAudioAggregateDevicePropertyTapList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var list = [description.uuid.uuidString] as CFArray
        let status = withUnsafePointer(to: &list) {
            AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<CFArray>.size), $0)
        }
        guard status == noErr else {
            AudioHardwareDestroyProcessTap(newTap)
            return false
        }
        AudioHardwareDestroyProcessTap(tap)
        tap = newTap
        tappedProcesses = processes
        return true
    }

    private static func tapDescription(_ processes: [AudioObjectID]) -> CATapDescription {
        let description = processes.isEmpty
            ? CATapDescription(monoGlobalTapButExcludeProcesses: []) : CATapDescription(monoMixdownOfProcesses: processes)
        description.muteBehavior = .unmuted
        description.isPrivate = true
        return description
    }

    /// Closes the file. Safe to call twice.
    func stop() {
        tearDown()
        if frames == 0 { try? FileManager.default.removeItem(at: url) }
    }

    private func tearDown() {
        if let proc {
            AudioDeviceStop(device, proc)
            AudioDeviceDestroyIOProcID(device, proc)
        }
        proc = nil
        queue.sync {
            if let file { ExtAudioFileDispose(file) }
            file = nil
        }
        if device != 0 { AudioHardwareDestroyAggregateDevice(device) }
        device = 0
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        tap = AudioObjectID(kAudioObjectUnknown)
    }

    /// Repackages a finished .aac as .m4a (no re-encoding). Keeps the .aac if that fails.
    static func convertToM4A(_ source: URL) async -> URL {
        let target = source.deletingPathExtension().appendingPathExtension("m4a")
        guard let export = AVAssetExportSession(asset: AVURLAsset(url: source), presetName: AVAssetExportPresetPassthrough) else { return source }
        export.outputURL = target
        export.outputFileType = .m4a
        await export.export()
        guard export.status == .completed else {
            try? FileManager.default.removeItem(at: target)
            return source
        }
        try? FileManager.default.removeItem(at: source)
        return target
    }
}
