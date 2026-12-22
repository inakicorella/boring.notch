//
//  ActivitiesSettingsView.swift
//  boringNotch
//

import Defaults
import SwiftUI

struct ActivitiesSettings: View {
    @Default(.meetingCountdown) private var meetingCountdown
    @Default(.musicAura) private var musicAura
    @Default(.onAirIndicator) private var onAirIndicator
    @Default(.musicAuraStrength) private var musicAuraStrength

    var body: some View {
        Form {
            Section {
                Defaults.Toggle(key: .meetingCountdown) { Text("Count down to the next meeting") }
                Defaults.Toggle(key: .meetingWebcamPeek) { Text("Peek the mirror a minute before") }
                    .disabled(!meetingCountdown)
                Defaults.Toggle(key: .morningGreeting) { Text("Morning summary on the first wake of the day") }
            } header: {
                Text("Calendar")
            } footer: {
                caption("Shows events from the 10 minutes before they start, with a Join button for Zoom, Meet, Teams, Webex and FaceTime links, then the time left while a meeting runs and how far it has run over. The mirror peek turns the camera on for a few seconds, only before events with guests or a call link, and needs the mirror enabled in Settings → Mirror.")
            }

            Section {
                Defaults.Toggle(key: .musicAura) { Text("Glow in the album's colours, moving with the music") }
                Picker("Strength", selection: $musicAuraStrength) {
                    Text("Subtle").tag(0)
                    Text("Normal").tag(1)
                    Text("Loud").tag(2)
                }
                .disabled(!musicAura)
            } header: {
                Text("Music aura")
            } footer: {
                caption("Listens to the music app's sound to follow the beat (the same audio capture permission as the live waveform). Without it the glow breathes slowly instead. On a call it replaces the plain on-air glow, and the talking colours still show over it.")
            }

            Section {
                Defaults.Toggle(key: .onAirIndicator) { Text("Glow while the camera or microphone is in use") }
                Defaults.Toggle(key: .voiceActivityGlow) { Text("Show who is talking: green for you, blue for the call") }
                    .disabled(!onAirIndicator)
            } header: {
                Text("Calls")
            } footer: {
                caption("The talking glow measures the loudness of the microphone and of the call app, only while another app is already using the mic; the glow itself records nothing.")
            }

            Section {
                Defaults.Toggle(key: .recordMeetings) { Text("Record Zoom and Teams calls automatically") }
                Defaults.Toggle(key: .enableRecordingsTab) { Text("Show the Recordings tab in the notch") }
                Button("Show recordings") {
                    try? FileManager.default.createDirectory(at: MeetingRecorder.folder, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(MeetingRecorder.folder)
                }
            } header: {
                Text("Meeting recorder")
            } footer: {
                caption("Starts and stops with the call and saves both sides to Music → Meeting Recordings on this Mac. The Record button in the tab records that call too, or, when none is on, your microphone and everything the Mac plays until you press Stop. Your microphone is recorded even while you are muted in the call. Nobody else is told, so ask for their consent first: many places require it.")
            }

            Section {
                Defaults.Toggle(key: .deviceActivities) { Text("AirPods, drives and displays") }
            } header: {
                Text("Devices")
            }

            Section {
                Defaults.Toggle(key: .quickTimers) { Text("Timer button in the notch") }
                Defaults.Toggle(key: .screenshotsToShelf) { Text("Preview new screenshots in the notch") }
                Defaults.Toggle(key: .downloadProgress) { Text("Show download progress") }
                Defaults.Toggle(key: .verificationCodePill) { Text("Offer to copy sign-in codes from notifications") }
                Defaults.Toggle(key: .rainAlerts) { Text("Warn when rain is about to start") }
            } header: {
                Text("Tools")
            } footer: {
                caption("Screenshot previews replace the macOS floating thumbnail and also land on the shelf; macOS will ask for access to your screenshot folder once, and to Downloads for the progress ring. Sign-in codes need notification mirroring turned on. Rain warnings send your approximate location (to about 1 km) to open-meteo.com and nothing else.")
            }
        }
        .formStyle(.grouped)
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }
}
