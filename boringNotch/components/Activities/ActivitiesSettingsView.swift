//
//  ActivitiesSettingsView.swift
//  boringNotch
//

import Defaults
import SwiftUI

struct ActivitiesSettings: View {
    @Default(.meetingCountdown) private var meetingCountdown
    @Default(.musicAura) private var musicAura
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
                caption("Shows events from the 10 minutes before they start, with a Join button for Zoom, Meet, Teams, Webex and FaceTime links. The mirror peek needs the mirror enabled in Settings → Mirror.")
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
                Defaults.Toggle(key: .pointerDroop) { Text("Stretch the notch towards the pointer as it comes near") }
            } header: {
                Text("Pointer")
            }

            Section {
                Defaults.Toggle(key: .deviceActivities) { Text("AirPods, drives and displays") }
                Defaults.Toggle(key: .onAirIndicator) { Text("Glow while the camera or microphone is in use") }
                Defaults.Toggle(key: .voiceActivityGlow) { Text("Show who is talking: green for you, blue for the call") }
                Defaults.Toggle(key: .screenshotsToShelf) { Text("Preview new screenshots in the notch") }
                Defaults.Toggle(key: .downloadProgress) { Text("Show download progress") }
            } header: {
                Text("Devices")
            } footer: {
                caption("The talking glow measures the loudness of the microphone and of the call app, only while another app is already using the mic; nothing is recorded. Screenshot previews replace the macOS floating thumbnail and also land on the shelf; macOS will ask for access to your screenshot folder once.")
            }

            Section {
                Defaults.Toggle(key: .quickTimers) { Text("Timer button in the notch") }
                Defaults.Toggle(key: .verificationCodePill) { Text("Offer to copy sign-in codes from notifications") }
                Defaults.Toggle(key: .rainAlerts) { Text("Warn when rain is about to start") }
            } header: {
                Text("Tools")
            } footer: {
                caption("Sign-in codes need notification mirroring turned on. Rain warnings send your approximate location (to about 1 km) to open-meteo.com and nothing else.")
            }
        }
        .formStyle(.grouped)
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }
}
