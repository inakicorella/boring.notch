//
//  MeetingRecorder.swift
//  boringNotch
//
//  Records Zoom and Teams calls by itself, or anything by hand, with a red card and a
//  Stop button in the notch.
//

import AppKit
import AVFoundation
import Defaults
import SwiftUI

@MainActor
final class MeetingRecorder: ObservableObject {
    static let shared = MeetingRecorder()

    static let folder = URL(fileURLWithPath: getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory())
        .appendingPathComponent("Music/Meeting Recordings", isDirectory: true)

    /// `app` for a recording by hand with no call on.
    static let everythingName = "Recording"

    private var timer: Timer?
    /// `CallAudioRecorder`, which needs macOS 14.2.
    private var recorder: AnyObject?
    /// What is being recorded, nil when nothing is.
    @Published private(set) var app: String?
    private(set) var startedAt = Date()
    /// Started with the Record button: goes on even when automatic recording is off.
    private var byHand = false
    /// Finished recordings, newest first.
    @Published private(set) var recordings: [Recording] = []
    private var lastFrames: Int64 = 0
    private var stalls = 0
    private var quietChecks = 0
    private var heardCall = false
    /// Stopped by hand (or failed): leave this app's call alone until it ends.
    private var skipping: String?
    private let activityID = "recording"

    private init() {}

    func start() {
        guard timer == nil, #available(macOS 14.2, *) else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.check() }
        }
    }

    @available(macOS 14.2, *)
    private func check() {
        guard Defaults[.recordMeetings] || (byHand && app != nil) else {
            finish()
            skipping = nil
            return
        }
        let calls = CallAudio.current()
        if app == Self.everythingName {
            keepRecording(.everything())
            return
        }
        if let app {
            let call = calls.first { $0.app == app }
            // Muting can release the mic, so a call is only over once its sound has stopped too.
            quietChecks = call.map { $0.usesMic || $0.playsSound } == true ? 0 : quietChecks + 1
            if quietChecks >= 2 { finish() } else if let call { keepRecording(call) }
            return
        }
        if let skipped = skipping, !calls.contains(where: { $0.app == skipped && ($0.usesMic || $0.playsSound) }) { skipping = nil }
        guard let call = calls.first(where: { $0.usesMic && $0.app != skipping }) else { return }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
            return
        default:
            fail(call.app, "Allow the microphone")
            return
        }
        begin(call, byHand: false)
    }

    /// The Record button: the Zoom or Teams call that is on (it ends with the call), or else
    /// the microphone and everything the Mac plays, until stopped.
    @available(macOS 14.2, *)
    func recordByHand() {
        Task {
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                fail(Self.everythingName, "Allow the microphone")
                return
            }
            guard app == nil else { return }
            skipping = nil
            begin(CallAudio.current().first { $0.usesMic } ?? .everything(), byHand: true)
        }
    }

    @available(macOS 14.2, *)
    func stopByHand() {
        // Don't let automatic recording pick the same call straight up again.
        skipping = app == Self.everythingName ? CallAudio.current().first { $0.usesMic }?.app : app
        finish()
    }

    @available(macOS 14.2, *)
    private func begin(_ call: CallAudio, byHand: Bool) {
        startedAt = Date()
        app = call.app
        self.byHand = byHand
        stalls = 0
        quietChecks = 0
        heardCall = false
        openFile(call)
        showCard()
    }

    @available(macOS 14.2, *)
    private func openFile(_ call: CallAudio) {
        do {
            guard let mic = call.micUID else { throw CallAudioRecorder.Failure(step: "no microphone", status: 0) }
            try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            let url = Self.folder.appendingPathComponent("\(call.app) \(Self.nameFormatter.string(from: Date())).aac")
            recorder = try CallAudioRecorder(url: url, micUID: mic, processes: call.processes)
            lastFrames = 0
        } catch {
            NSLog("MeetingRecorder: \(error.localizedDescription)")
            fail(call.app, "Can't record")
        }
    }

    @available(macOS 14.2, *)
    private func keepRecording(_ call: CallAudio) {
        guard let recorder = recorder as? CallAudioRecorder else { return }
        let progress = recorder.progress
        if progress.writeError != noErr {
            NSLog("MeetingRecorder: write failed (\(progress.writeError))")
            fail(call.app, "Can't save audio")
            return
        }
        let stalled = progress.frames == lastFrames
        stalls = stalled ? stalls + 1 : 0
        lastFrames = progress.frames
        if stalls >= 3 {
            fail(call.app, "Microphone stopped")
            return
        }
        // Another mic or rate (AirPods in or out) needs a new device, so the call continues in a second file.
        if stalled || !recorder.rateIsUnchanged || (call.usesMic && call.micUID != recorder.micUID) || !recorder.follow(call.processes) {
            closeFile()
            openFile(call)
        }
        if app != nil { showCard() }
    }

    private func showCard() {
        guard app != nil else { return }
        NotchActivityCenter.shared.post(NotchActivity(
            id: activityID, icon: "record.circle.fill", tint: .red, text: "Recording",
            detail: "\(Int(Date().timeIntervalSince(startedAt) / 60)) min", priority: 1,
            actionLabel: "Stop", action: { [weak self] in
                if #available(macOS 14.2, *) { self?.stopByHand() }
            }
        ))
    }

    private func fail(_ app: String, _ reason: String) {
        skipping = app
        finish()
        NotchActivityCenter.shared.post(NotchActivity(
            id: "recording-failed", icon: "exclamationmark.triangle.fill", tint: .orange, text: "Not recording", detail: reason
        ), for: 10)
    }

    /// Closes the current file and returns the work that turns it into an .m4a.
    @discardableResult
    private func closeFile() -> Task<URL, Never>? {
        guard #available(macOS 14.2, *), let recorder = recorder as? CallAudioRecorder else { return nil }
        self.recorder = nil
        let progress = recorder.progress
        heardCall = heardCall || progress.heardCall
        recorder.stop()
        guard progress.frames > 0 else { return nil }
        return Task {
            let url = await CallAudioRecorder.convertToM4A(recorder.url)
            await refreshRecordings()
            return url
        }
    }

    private func finish() {
        guard let finished = app else { return }
        app = nil
        let saved = closeFile()
        NotchActivityCenter.shared.remove(activityID)
        guard let saved else { return }
        // By hand it may be a talk in a room, where the Mac plays nothing.
        let onlyMic = !heardCall && finished != Self.everythingName
        Task {
            let url = await saved.value
            // A silent call side usually means macOS hasn't allowed System Audio Recording.
            NotchActivityCenter.shared.post(NotchActivity(
                id: "recording-saved", icon: onlyMic ? "exclamationmark.triangle.fill" : "waveform", tint: onlyMic ? .orange : .green,
                text: "Saved", detail: onlyMic ? "Only your mic" : "Recording",
                actionLabel: "Show", action: { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            ), for: 10)
        }
    }

    // MARK: Saved recordings

    struct Recording: Identifiable {
        let url: URL
        let title: String
        let date: Date
        var seconds: Double = 0
        var id: URL { url }

        /// The start is in the name ("Teams 2026-12-22 at 10.32.13"); a renamed file goes by its own date.
        @MainActor init(url: URL) {
            self.url = url
            let name = url.deletingPathExtension().lastPathComponent
            if let start = MeetingRecorder.nameFormatter.date(from: String(name.suffix(22))) {
                title = String(name.dropLast(23))
                date = start
            } else {
                title = name
                date = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            }
        }
    }

    static let nameFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return formatter
    }()

    func refreshRecordings() async {
        let files = (try? FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        var found: [Recording] = []
        for url in files where ["m4a", "aac"].contains(url.pathExtension) {
            // Not the one being written, nor an .m4a still being made from its .aac.
            if #available(macOS 14.2, *), url.lastPathComponent == (recorder as? CallAudioRecorder)?.url.lastPathComponent { continue }
            if url.pathExtension == "m4a", files.contains(url.deletingPathExtension().appendingPathExtension("aac")) { continue }
            var recording = Recording(url: url)
            if let known = recordings.first(where: { $0.url == url }) {
                recording.seconds = known.seconds
            } else if let length = try? await AVURLAsset(url: url).load(.duration), length.isNumeric {
                recording.seconds = length.seconds
            }
            found.append(recording)
        }
        recordings = found.sorted { $0.date > $1.date }
    }

    #if DEBUG
    static func selfCheck() {
        let named = Recording(url: folder.appendingPathComponent("Teams 2026-12-22 at 10.32.13.m4a"))
        assert(named.title == "Teams" && nameFormatter.string(from: named.date) == "2026-12-22 at 10.32.13")
        assert(Recording(url: folder.appendingPathComponent("Budget talk.m4a")).title == "Budget talk")
    }
    #endif

    /// Quitting mid-call: close the file now; it stays an .aac, which plays as it is.
    func stopBeforeQuit() {
        guard #available(macOS 14.2, *) else { return }
        (recorder as? CallAudioRecorder)?.stop()
        recorder = nil
        app = nil
    }
}
