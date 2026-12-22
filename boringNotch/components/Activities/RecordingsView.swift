//
//  RecordingsView.swift
//  boringNotch
//
//  The Recordings tab: start or stop a recording by hand, and every saved one, newest first.
//

import SwiftUI

struct RecordingsView: View {
    @ObservedObject private var recorder = MeetingRecorder.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Recordings", systemImage: "waveform")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                Spacer()
                if recorder.app != nil {
                    Text(recorder.startedAt, style: .timer)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.red)
                }
                recordButton
            }

            if recorder.recordings.isEmpty {
                NotchEmptyState(icon: "waveform", text: "No recordings yet")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(recorder.recordings) { RecordingRow(recording: $0) }
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task { await recorder.refreshRecordings() }
    }

    @ViewBuilder
    private var recordButton: some View {
        if #available(macOS 14.2, *) {
            let recording = recorder.app != nil
            Button {
                if recording { recorder.stopByHand() } else { recorder.recordByHand() }
            } label: {
                Label(recording ? "Stop" : "Record", systemImage: recording ? "stop.fill" : "record.circle")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(.red.opacity(recording ? 1 : 0.6)))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("Records your microphone and the call, or everything this Mac plays when no Zoom or Teams call is on")
        }
    }
}

private struct RecordingRow: View {
    let recording: MeetingRecorder.Recording

    private var detail: String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true // "Today at 10:32"
        let length = Duration.seconds(recording.seconds).formatted(.time(pattern: recording.seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
        return "\(formatter.string(from: recording.date)) · \(length)"
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: play) {
                HStack(spacing: 10) {
                    Image(systemName: "play.fill")
                        .foregroundStyle(.white)
                        .frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(recording.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(detail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Play \(recording.title), \(detail)")
            HoverButton(icon: "folder", iconColor: .secondary, scale: .medium) {
                NSWorkspace.shared.activateFileViewerSelecting([recording.url])
            }
            .accessibilityLabel("Show in Finder")
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.06)))
    }

    /// In QuickTime Player: the usual app for .m4a is Music, which would add the meeting to the library.
    private func play() {
        guard let player = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.QuickTimePlayerX") else {
            NSWorkspace.shared.open(recording.url)
            return
        }
        NSWorkspace.shared.open([recording.url], withApplicationAt: player, configuration: NSWorkspace.OpenConfiguration())
    }
}
