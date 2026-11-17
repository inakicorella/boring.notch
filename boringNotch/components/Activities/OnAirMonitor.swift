//
//  OnAirMonitor.swift
//  boringNotch
//
//  The notch glows while another app has the camera or mic, and swells while people talk.
//

import AppKit
import AVFoundation
import CoreAudio
import CoreMediaIO
import Defaults
import SwiftUI

// MARK: - On air

/// Whether another app is using the camera or the microphone right now.
@MainActor
final class OnAirMonitor: ObservableObject {
    static let shared = OnAirMonitor()

    /// nil = off air; otherwise the glow colour (green = camera, orange = mic),
    /// matching the dots macOS itself uses.
    @Published private(set) var glow: Color?
    var isOnAir: Bool { glow != nil }
    enum Voice { case me, others, both }
    /// Who is talking on the call right now, if anyone.
    @Published private(set) var voice: Voice?
    /// Green while you talk (as call apps do), blue while the call's own sound is playing.
    var voiceGlow: Color? {
        switch voice {
        case .me, .both: .green
        case .others: Self.othersColor
        case nil: nil
        }
    }
    /// When you talk over the call, your green stays tight to the notch and the
    /// call's blue spreads out around it.
    var outerGlow: Color? { voice == .both ? Self.othersColor : nil }
    private static let othersColor = Color(red: 0.45, green: 0.55, blue: 1)

    private let engine = AVAudioEngine()
    private let incoming = IncomingAudioMeter()
    private var micLoud = false
    private var micStrong = false
    private var incomingLoud = false

    private var timer: Timer?

    private init() {}

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.check() }
        }
    }

    private func check() {
        guard Defaults[.onAirIndicator] else {
            glow = nil
            setListening(false)
            return
        }
        // Our own mirror is not "on air".
        let camera = !WebcamManager.shared.isSessionRunning && Self.cameraInUse()
        let mic = Self.appUsingMicrophone()
        let micApp = mic?.name
        let newGlow: Color? = camera ? .green : micApp != nil ? .orange : nil
        if newGlow != nil, glow == nil {
            NotchActivityCenter.shared.post(NotchActivity(
                id: "onair", icon: camera ? "video.fill" : "mic.fill", tint: newGlow!, text: "On air", detail: micApp ?? ""
            ), for: 4)
        }
        if newGlow != glow { withAnimation(.smooth) { glow = newGlow } }
        setListening(mic != nil && Defaults[.voiceActivityGlow], callProcesses: mic?.processes ?? [])
    }

    /// Meters the mic only while another app already has it open, so this never
    /// turns the microphone on by itself.
    private func setListening(_ on: Bool, callProcesses: [AudioObjectID] = []) {
        guard on != engine.isRunning else { return }
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        guard on else {
            engine.stop()
            incoming.stop()
            micLoud = false
            micStrong = false
            incomingLoud = false
            voice = nil
            return
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { _ in }
            }
            return
        }
        // The engine opens the default input. If the call uses another mic, opening
        // this one would switch on a second microphone (and drop AirPods to call quality).
        guard Self.defaultInputIsRunning() else { return }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { return }
        micLoud = false
        micStrong = false
        incomingLoud = false
        voice = nil
        var gate = LoudGate(ratio: 3, minimum: 0.004)
        // On speakers the mic also hears the call, more quietly than your own voice:
        // while the call is playing, only this higher bar counts as you.
        var strongGate = LoudGate(ratio: 9, minimum: 0.02)
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            guard let samples = buffer.floatChannelData?[0] else { return }
            let loud = gate.update(samples, count: Int(buffer.frameLength))
            let strong = strongGate.update(samples, count: Int(buffer.frameLength))
            guard loud != nil || strong != nil else { return }
            Task { @MainActor in self?.heard(mic: loud, micStrong: strong) }
        }
        do { try engine.start() } catch {
            input.removeTap(onBus: 0)
            return
        }
        incoming.start(processes: callProcesses) { [weak self] loud in
            Task { @MainActor in self?.heard(incoming: loud) }
        }
    }

    private static func defaultInputIsRunning() -> Bool {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr else { return false }
        var running: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        address.mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &running) == noErr && running != 0
    }

    private func heard(mic: Bool? = nil, micStrong strong: Bool? = nil, incoming: Bool? = nil) {
        guard engine.isRunning else { return }
        micLoud = mic ?? micLoud
        micStrong = strong ?? micStrong
        incomingLoud = incoming ?? incomingLoud
        // The mic also hears music from the speakers: while a song plays, only a
        // clearly louder sound counts as your voice.
        let mine = MusicManager.shared.isPlaying ? micStrong : micLoud
        let now: Voice? = incomingLoud ? (micStrong ? .both : .others) : mine ? .me : nil
        if now != voice { withAnimation(.easeOut(duration: 0.15)) { voice = now } }
    }

    private static func cameraInUse() -> Bool {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        let system = CMIOObjectID(kCMIOObjectSystemObject)
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(system, &address, 0, nil, &size) == 0, size > 0 else { return false }
        var devices = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(system, &address, 0, nil, size, &used, &devices) == 0 else { return false }

        address.mSelector = CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere)
        return devices.contains { device in
            var running: UInt32 = 0
            return CMIOObjectGetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &used, &running) == 0 && running != 0
        }
    }

    /// Name of a regular (Dock) app with a live microphone, if any. Daemons that
    /// keep the mic open (dictation, "Hey Siri") are not apps and don't count.
    private static func appUsingMicrophone() -> (name: String, processes: [AudioObjectID])? {
        // shortcut: the per-process audio API is macOS 14.2+; on 14.0/14.1 the
        // mic half is simply off. Fall back to the input device's
        // IsRunningSomewhere if those versions ever matter.
        guard #available(macOS 14.2, *) else { return nil }
        func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T) -> Bool {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var size = UInt32(MemoryLayout<T>.size)
            return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr
        }
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return nil }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &processes) == noErr else { return nil }

        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        for process in processes {
            var running: UInt32 = 0
            var pid: pid_t = 0
            guard read(process, kAudioProcessPropertyIsRunningInput, &running), running != 0,
                  read(process, kAudioProcessPropertyPID, &pid) else { continue }
            // Browsers capture from helper processes ("com.google.Chrome.helper"),
            // so match on the owning app's bundle id as a prefix.
            let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
            if let app = apps.first(where: { app in
                app.processIdentifier == pid || (app.bundleIdentifier.map { !bundleID.isEmpty && bundleID.hasPrefix($0) } ?? false)
            }), let appID = app.bundleIdentifier, appID != Bundle.main.bundleIdentifier {
                // Every audio process of that app (it plays the call from helpers too).
                let all = processes.filter { process in
                    var pid: pid_t = 0
                    guard read(process, kAudioProcessPropertyPID, &pid) else { return false }
                    return pid == app.processIdentifier
                        || (NSRunningApplication(processIdentifier: pid)?.bundleIdentifier?.hasPrefix(appID) ?? false)
                }
                return (app.localizedName ?? "", all)
            }
        }
        return nil
    }
}

/// Turns a stream of audio buffers into "loud / quiet" changes, holding through
/// the gaps between words. Lives on its audio thread.
struct LoudGate {
    /// Loud means this many times above the room's own noise (0 = just `minimum`).
    let ratio: Float
    let minimum: Float
    private var floor: Float = 0.01
    private var lastLoud = Date.distantPast
    private var state = false

    init(ratio: Float = 0, minimum: Float) {
        self.ratio = ratio
        self.minimum = minimum
    }

    /// The new state when it changed, else nil.
    mutating func update(_ samples: UnsafePointer<Float>, count: Int, now: Date = Date()) -> Bool? {
        guard count > 0 else { return nil }
        var sum: Float = 0
        for index in 0..<count { sum += samples[index] * samples[index] }
        let level = (sum / Float(count)).squareRoot()
        // The noise floor drops to any quieter moment at once and creeps back up
        // slowly, so a quiet mic and a noisy room each get their own bar.
        floor = max(0.0005, level < floor ? level : floor * 1.0005)
        if level > max(minimum, floor * ratio) { lastLoud = now }
        let loud = now.timeIntervalSince(lastLoud) < 0.4
        guard loud != state else { return nil }
        state = loud
        return loud
    }

    #if DEBUG
    static func selfCheck() {
        var gate = LoudGate(ratio: 3, minimum: 0.004)
        func feed(_ level: Float, at time: TimeInterval) -> Bool? {
            let buffer = [Float](repeating: level, count: 64)
            return gate.update(buffer, count: 64, now: Date(timeIntervalSince1970: time))
        }
        assert(feed(0.002, at: 0) == nil)       // room noise: quiet
        assert(feed(0.005, at: 0.1) == nil)     // a little louder, still under 3x the floor
        assert(feed(0.01, at: 0.2) == true)     // a soft voice on a quiet mic counts
        assert(feed(0.002, at: 0.3) == nil)     // held between words
        assert(feed(0.002, at: 1) == false)     // then released
    }
    #endif
}

/// Listens to what one app is playing (the other people on a call) through a
/// Core Audio process tap, the same mechanism as the music visualizer.
final class IncomingAudioMeter {
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioDeviceID(0)
    private var proc: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "boringNotch.incomingAudio")

    func start(processes: [AudioObjectID], onChange: @escaping (Bool) -> Void) {
        guard #available(macOS 14.2, *), proc == nil, !processes.isEmpty else { return }
        let description = CATapDescription(monoMixdownOfProcesses: processes)
        description.muteBehavior = .unmuted
        description.isPrivate = true
        guard AudioHardwareCreateProcessTap(description, &tap) == noErr else { return }
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "boringNotchCallTap",
            kAudioAggregateDeviceUIDKey: "com.boringnotch.calltap.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: "",
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceIsStackedKey: 0,
            kAudioAggregateDeviceTapAutoStartKey: 1,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: 0]]
        ]
        var gate = LoudGate(minimum: 0.004)
        guard AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device) == noErr,
              AudioDeviceCreateIOProcIDWithBlock(&proc, device, queue, { _, input, _, _, _ in
                  guard let first = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)).first,
                        let data = first.mData,
                        let loud = gate.update(data.assumingMemoryBound(to: Float.self), count: Int(first.mDataByteSize) / MemoryLayout<Float>.size) else { return }
                  onChange(loud)
              }) == noErr,
              let proc, AudioDeviceStart(device, proc) == noErr else {
            stop()
            return
        }
    }

    func stop() {
        if let proc {
            AudioDeviceStop(device, proc)
            AudioDeviceDestroyIOProcID(device, proc)
        }
        proc = nil
        if device != 0 { AudioHardwareDestroyAggregateDevice(device) }
        device = 0
        if #available(macOS 14.2, *), tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        tap = AudioObjectID(kAudioObjectUnknown)
    }
}
