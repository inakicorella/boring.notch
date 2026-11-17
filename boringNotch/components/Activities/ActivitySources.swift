//
//  ActivitySources.swift
//  boringNotch
//
//  The small producers that feed NotchActivityCenter: devices, verification
//  codes, screenshots, rain, on-air and the morning greeting.
//

import AppKit
import AVFoundation
import CoreAudio
import CoreLocation
import CoreMediaIO
import DiskArbitration
import Defaults
import SwiftUI

@MainActor
enum ActivitySources {
    private static var started = false
    private static var timers: [Timer] = []
    private static let rain = RainWatcher()

    static func start() {
        guard !started else { return }
        started = true
        #if DEBUG
        QuickTimers.selfCheck()
        LoudGate.selfCheck()
        NSImage.paletteSelfCheck()
        let notch = CGRect(x: 40, y: 40, width: 200, height: 32)
        assert(PointerDroop.droop(from: notch, towards: CGPoint(x: 140, y: 400)) == nil)   // too far: nothing
        assert(PointerDroop.droop(from: notch, towards: CGPoint(x: 140, y: 100), pull: 0) == nil)
        let near = PointerDroop.droop(from: notch, towards: CGPoint(x: 140, y: 100))!.boundingRect
        assert(near.maxY > 78 && near.maxY < 100)                                          // reaches down, never to the pointer
        assert(verificationCode(in: "Your code is 482913") == "482913")
        assert(verificationCode(in: "G-123 456 es tu código de verificación") == "123456")
        assert(verificationCode(in: "Lunch at 1230?") == nil)
        assert(verificationCode(in: "Verify your code before \(Calendar.current.component(.year, from: Date()))") == nil)
        assert(verificationCode(in: "Card ending 4417: your verification code is 839201") == "839201")
        assert(verificationCode(in: "Tarjeta terminada en 4417. Tu código es 839201") == "839201")
        assert(verificationCode(in: "Order 20481 shipped. Use code 551920 to track") == "551920")
        assert(verificationCode(in: "839201 is your Acme code. Card 4417") == "839201")
        assert(MeetingCountdown.joinURL(in: "Join: https://us02web.zoom.us/j/123?pwd=x.") != nil)
        assert(MeetingCountdown.joinURL(in: "https://example.com/agenda") == nil)
        #endif

        _ = QuickTimers.shared // picks up timers that were running before a restart
        MeetingCountdown.shared.start()
        OnAirMonitor.shared.start()
        observeDevices()

        DownloadActivity.shared.start()
        Task {
            // The mouse monitors only exist while the droop is switched on.
            for await enabled in Defaults.updates(.pointerDroop) {
                if enabled { PointerTracker.shared.start() } else { PointerTracker.shared.stop() }
            }
        }
        Task {
            // Ask for the forecast (and Location) as soon as the toggle goes on, not at the next tick.
            for await enabled in Defaults.updates(.rainAlerts, initial: false) where enabled { rain.check() }
        }
        Task {
            // The notch preview replaces the macOS floating thumbnail; give it back when turned off.
            var hidden = false
            for await enabled in Defaults.updates(.screenshotsToShelf) where enabled != hidden {
                hidden = enabled
                screenshotTimer?.invalidate()
                screenshotTimer = !enabled ? nil : Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
                    Task { @MainActor in await pollScreenshots() }
                }
                await XPCHelperClient.shared.setScreenshotThumbnailHidden(enabled)
            }
        }
        every(600) { await checkBluetooth() }
        every(900) { rain.check() }
        Task {
            await checkBluetooth()
            try? await Task.sleep(for: .seconds(5))
            rain.check()
            greetIfMorning()
        }
    }

    private static func every(_ seconds: TimeInterval, _ work: @escaping @MainActor () async -> Void) {
        timers.append(Timer.scheduledTimer(withTimeInterval: seconds, repeats: true) { _ in
            Task { @MainActor in await work() }
        })
    }

    private static func announce(_ id: String, icon: String, tint: Color = .white, _ text: String, _ detail: String = "", compact: String? = nil, for seconds: TimeInterval = 5) {
        NotchActivityCenter.shared.post(NotchActivity(id: id, icon: icon, tint: tint, text: text, detail: detail, compactDetail: compact), for: seconds)
    }

    // MARK: - Devices (drives, displays, Bluetooth batteries)

    private static var screenCount = NSScreen.screens.count
    private static var connectedBluetooth: Set<String>?
    private static var warnedLowBattery: Set<String> = []

    private static var quietVolumes: Set<String> = []

    private static func isDiskImage(_ url: URL?) -> Bool {
        guard let url else { return false }
        if (try? url.resourceValues(forKeys: [.volumeIsBrowsableKey]))?.volumeIsBrowsable == false { return true }
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL),
              let info = DADiskCopyDescription(disk) as? [String: Any] else { return false }
        return info[kDADiskDescriptionDeviceModelKey as String] as? String == "Disk Image"
    }

    private static func observeDevices() {
        _ = screenCount // take the baseline now, not inside the first change notification
        let workspace = NSWorkspace.shared.notificationCenter
        for (name, detail) in [(NSWorkspace.didMountNotification, "Connected"), (NSWorkspace.didUnmountNotification, "Ejected")] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { note in
                let volume = note.userInfo?[NSWorkspace.localizedVolumeNameUserInfoKey] as? String ?? "Drive"
                let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
                Task { @MainActor in
                    // Installer images and simulator runtimes are not drives being plugged in.
                    if name == NSWorkspace.didMountNotification, isDiskImage(url) { quietVolumes.insert(volume) }
                    if name == NSWorkspace.didUnmountNotification ? quietVolumes.remove(volume) != nil : quietVolumes.contains(volume) { return }
                    guard Defaults[.deviceActivities] else { return }
                    announce("drive", icon: "externaldrive.fill", volume, detail)
                }
            }
        }
        workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(5))
                greetIfMorning()
            }
        }
        // Waking to the lock screen: greet once you are actually in.
        DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { _ in
            Task { @MainActor in greetIfMorning() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                let count = NSScreen.screens.count
                defer { screenCount = count }
                guard count != screenCount, Defaults[.deviceActivities] else { return }
                announce("display", icon: "display", "Display", count > screenCount ? "Connected" : "Removed")
            }
        }
        // AirPods take over the audio output when they connect: that is the cue
        // to read their battery, without needing a Bluetooth permission.
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { _, _ in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(3)) // battery levels lag the connection
                await checkBluetooth()
            }
        }
    }

    private static func checkBluetooth() async {
        guard Defaults[.deviceActivities],
              let data = await XPCHelperClient.shared.bluetoothDevices(),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let controller = (root["SPBluetoothDataType"] as? [[String: Any]])?.first else { return }

        var connected: [String: [String: String]] = [:]
        for entry in controller["device_connected"] as? [[String: Any]] ?? [] {
            for (name, info) in entry { connected[name] = info as? [String: String] ?? [:] }
        }
        // Only devices whose battery could be read count as seen: one that connects
        // before its levels are ready still gets announced on the next check.
        defer {
            connectedBluetooth = Set(connected.filter { _, info in info.keys.contains { $0.hasPrefix("device_batteryLevel") } }.keys)
        }

        func level(_ info: [String: String], _ key: String) -> Int? {
            info["device_batteryLevel\(key)"].flatMap { Int($0.replacingOccurrences(of: "%", with: "")) }
        }
        for (name, info) in connected {
            let left = level(info, "Left"), right = level(info, "Right"), box = level(info, "Case"), main = level(info, "Main")
            let levels = [left, right, main].compactMap { $0 }
            let kind = info["device_minorType"] ?? ""
            let icon = name.contains("AirPods Pro") ? "airpodspro" : name.contains("AirPods Max") ? "airpodsmax"
                : name.contains("AirPods") ? "airpods" : kind == "Mouse" ? "computermouse.fill"
                : kind == "Keyboard" ? "keyboard.fill" : "headphones"

            // nil = first read after launch: take a baseline, don't announce.
            if let known = connectedBluetooth, !known.contains(name), !levels.isEmpty {
                if let left, let right {
                    announce("bluetooth", icon: icon, tint: .green, "L \(left)%  R \(right)%", box.map { "Case \($0)%" } ?? "", compact: "\(min(left, right))%", for: 6)
                } else {
                    announce("bluetooth", icon: icon, tint: .green, name, "\(levels[0])%", for: 6)
                }
            } else if let lowest = levels.min(), lowest <= 15 {
                if warnedLowBattery.insert(name).inserted {
                    announce("bluetooth-low", icon: icon, tint: .red, name, "\(lowest)%", for: 8)
                }
            } else {
                warnedLowBattery.remove(name)
            }
        }
    }

    // MARK: - Verification codes

    /// Called for every mirrored notification.
    static func offerVerificationCode(from notification: NotchNotification) {
        guard Defaults[.verificationCodePill],
              let code = verificationCode(in: [notification.title, notification.subtitle, notification.body].joined(separator: " ")) else { return }
        NotchActivityCenter.shared.post(NotchActivity(
            id: "code", icon: "key.fill", tint: .yellow, text: "Code", detail: code, actionLabel: "Copy \(code)",
            action: {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(code, forType: .string)
                announce("code", icon: "checkmark.circle.fill", tint: .green, "Copied", code, for: 2)
            }
        ), for: 30)
    }

    static func verificationCode(in text: String) -> String? {
        let keyword = #"code|c[oó]digo|clave|passcode|verif|\bOTP\b|\bPIN\b"#
        let digits = #"(?<![\d.,:/$€])(\d{3}[- ]\d{3}|\d{4,8})(?![.,:/-]?\d)"#
        func matches(_ pattern: String, _ options: NSRegularExpression.Options = []) -> [NSRange] {
            let regex = try! NSRegularExpression(pattern: pattern, options: options)
            return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map(\.range)
        }
        let keywords = matches(keyword, .caseInsensitive)
        let year = Calendar.current.component(.year, from: Date())
        // "Verify before 2026" is a year, not a code.
        let candidates = matches(digits).filter { range in
            let number = Int((text as NSString).substring(with: range).filter(\.isNumber)) ?? 0
            return !(range.length == 4 && abs(number - year) <= 1)
        }
        // "Card ending 4417: your code is 839201": most codes are six digits; among
        // equals, the code is the number nearest the word.
        func rank(_ range: NSRange) -> (Int, Int) {
            let digitCount = (text as NSString).substring(with: range).filter(\.isNumber).count
            let gap = keywords.map { max($0.location - NSMaxRange(range), range.location - NSMaxRange($0), 0) }.min() ?? .max
            return (digitCount == 6 ? 0 : 1, gap)
        }
        guard !keywords.isEmpty, let best = candidates.min(by: { rank($0) < rank($1) }) else { return nil }
        return (text as NSString).substring(with: best).filter(\.isNumber)
    }

    // MARK: - Screenshots → shelf

    private static var pollingScreenshots = false
    private static var screenshotTimer: Timer?

    private static func pollScreenshots() async {
        guard Defaults[.screenshotsToShelf], !pollingScreenshots else { return }
        pollingScreenshots = true
        defer { pollingScreenshots = false }
        for (name, data) in await XPCHelperClient.shared.newScreenshots() {
            guard let url = await TemporaryFileStorageService.shared.createTempFile(for: .data(data, suggestedName: name)) else { continue }
            if Defaults[.boringShelf], let bookmark = try? Bookmark(url: url) {
                ShelfStateViewModel.shared.add([ShelfItem(kind: .file(bookmark: bookmark.data), isTemporary: true)])
            }
            ScreenshotPeek.shared.show(url)
        }
    }

    // MARK: - Morning greeting

    private static func greetIfMorning() {
        let now = Date()
        // The day in local time, to match the local-hour check below.
        let today = now.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        let locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
        guard !locked, Defaults[.morningGreeting], (5..<12).contains(Calendar.current.component(.hour, from: now)),
              Defaults[.lastMorningGreeting] != today else { return }
        Defaults[.lastMorningGreeting] = today
        Task {
            await MeetingCountdown.shared.reload()
            let ahead = MeetingCountdown.shared.todaysEvents.filter { $0.start > now }
            let text = ahead.isEmpty ? "Good morning" : "Morning · \(ahead.count) event\(ahead.count == 1 ? "" : "s")"
            let first = ahead.first.map { "first \($0.start.formatted(date: .omitted, time: .shortened))" }
            announce(
                "morning", icon: rain.rainLaterToday ? "cloud.rain.fill" : "sun.max.fill", tint: rain.rainLaterToday ? .cyan : .yellow,
                text, [first, rain.rainLaterToday ? "rain later" : nil].compactMap { $0 }.joined(separator: " · "), for: 12
            )
        }
    }
}

// MARK: - Rain heads-up

/// Asks Open-Meteo (free, keyless) about the next hour at the Mac's rough location.
@MainActor
final class RainWatcher: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var lastAlert = Date.distantPast
    private(set) var rainLaterToday = false

    private struct Forecast: Decodable {
        struct Minutely: Decodable { let time: [Double]; let precipitation: [Double?] }
        struct Hourly: Decodable { let precipitation_probability: [Double?] }
        let minutely_15: Minutely
        let hourly: Hourly
    }

    func check() {
        guard Defaults[.rainAlerts] else { return }
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyKilometer
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        } else {
            manager.requestLocation()
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager.authorizationStatus == .authorizedAlways || manager.authorizationStatus == .authorized {
            manager.requestLocation()
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let coordinate = locations.last?.coordinate else { return }
        Task { @MainActor in await self.fetch(latitude: coordinate.latitude, longitude: coordinate.longitude) }
    }

    private func fetch(latitude: Double, longitude: Double) async {
        // Two decimals (~1 km) is all a rain forecast needs, and all we send.
        let query = String(format: "latitude=%.2f&longitude=%.2f", latitude, longitude)
        guard let url = URL(string: "https://api.open-meteo.com/v1/forecast?\(query)&minutely_15=precipitation&forecast_minutely_15=5&hourly=precipitation_probability&forecast_hours=12&timeformat=unixtime"),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let forecast = try? JSONDecoder().decode(Forecast.self, from: data) else { return }

        rainLaterToday = forecast.hourly.precipitation_probability.contains { ($0 ?? 0) >= 60 }

        let now = Date().timeIntervalSince1970
        let slots = zip(forecast.minutely_15.time, forecast.minutely_15.precipitation).map { ($0, $1 ?? 0) }
        let rainingNow = slots.first.map { $0.1 >= 0.1 } ?? false
        guard !rainingNow, Date().timeIntervalSince(lastAlert) > 2 * 3600,
              let wet = slots.first(where: { $0.0 > now && $0.0 - now <= 3600 && $0.1 >= 0.1 }) else { return }
        lastAlert = Date()
        let minutes = max(5, Int((wet.0 - now) / 300) * 5)
        NotchActivityCenter.shared.post(
            NotchActivity(id: "rain", icon: "cloud.rain.fill", tint: .cyan, text: "Rain", detail: "in \(minutes)m", compactDetail: "\(minutes)m"), for: 12
        )
    }
}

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

// MARK: - Screenshot preview

extension Notification.Name {
    static let presentScreenshotPeek = Notification.Name("com.boringNotch.presentScreenshotPeek")
}

/// A new screenshot drops out of the notch for a few seconds, ready to drag away.
@MainActor
final class ScreenshotPeek: ObservableObject {
    static let shared = ScreenshotPeek()
    static let duration: TimeInterval = 6

    struct Shot: Equatable {
        let url: URL
        let image: NSImage
    }

    @Published private(set) var current: Shot?
    private var task: Task<Void, Never>?

    private init() {}

    func show(_ url: URL) {
        guard let image = NSImage(contentsOf: url) else { return }
        withAnimation(.smooth) { current = Shot(url: url, image: image) }
        NotificationCenter.default.post(name: .presentScreenshotPeek, object: nil)
        task?.cancel()
        // Cleared just after the notch has closed, so the collapse shows the preview.
        task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.duration + 0.55))
            guard !Task.isCancelled else { return }
            self?.current = nil
        }
    }
}

struct ScreenshotPeekView: View {
    let shot: ScreenshotPeek.Shot

    var body: some View {
        HStack(spacing: 14) {
            Image(nsImage: shot.image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(.white.opacity(0.25), lineWidth: 1))
                .onDrag { NSItemProvider(contentsOf: shot.url) ?? NSItemProvider() }
            VStack(alignment: .leading, spacing: 2) {
                Text("Screenshot")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                Text(Defaults[.boringShelf] ? "Drag it out · also on the shelf" : "Drag it out")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

// MARK: - Download progress

/// Watches the Downloads folder for the partial files browsers write
/// (.crdownload, .download, .part) and shows the one in flight.
// shortcut: polled, and only Safari records the total size, so Chrome and Firefox
// show bytes instead of a percentage. Upgrade to the system's published progress
// (Progress.addSubscriber on this folder, real % for every browser) once it is
// confirmed to reach a sandboxed app that has been granted Downloads access.
@MainActor
final class DownloadActivity {
    static let shared = DownloadActivity()

    private var timer: Timer?
    private var tracking: String?
    private var trackingName = "Download"
    private static let partialExtensions: Set<String> = ["crdownload", "download", "part"]
    // The sandbox hands out a link inside the app's container that can't be listed; use the real folder.
    private static let folder = getpwuid(getuid()).flatMap { $0.pointee.pw_dir }
        .map { URL(fileURLWithPath: String(cString: $0)).appendingPathComponent("Downloads") }

    private init() {}

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
    }

    private struct Snapshot {
        var name: String?          // the download in flight, if any
        var path: String?
        var fraction: Double?
        var size = ""
        var newest: URL?           // most recently changed finished file
        var newestDate = Date.distantPast
    }

    private var polling = false
    private var ticks = 0

    private func poll() {
        guard Defaults[.downloadProgress] else {
            // Turned off mid-download: don't leave the card behind.
            if tracking != nil {
                tracking = nil
                NotchActivityCenter.shared.remove("download")
            }
            return
        }
        // Every 2s while a download is on show, every 6s to notice a new one.
        ticks += 1
        guard tracking != nil || ticks % 3 == 0, !polling, let folder = Self.folder else { return }
        polling = true
        Task {
            // Off the main thread: the first read waits on the macOS permission prompt.
            let snapshot = await Task.detached(priority: .utility) { Self.scan(folder) }.value
            polling = false
            if let snapshot { apply(snapshot) }
        }
    }

    private nonisolated static func scan(_ folder: URL) -> Snapshot? {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey], options: .skipsHiddenFiles
        ) else { return nil }
        var snapshot = Snapshot()
        for file in files {
            let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            guard partialExtensions.contains(file.pathExtension) else {
                if let date = values?.contentModificationDate, date > snapshot.newestDate {
                    snapshot.newest = file
                    snapshot.newestDate = date
                }
                continue
            }
            guard snapshot.name == nil else { continue }
            // An abandoned partial file is not a download in flight. Safari's is a
            // folder whose own date doesn't move, so look at what is inside it.
            let inner = (try? FileManager.default.contentsOfDirectory(at: file, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            let touched = ([file] + inner).compactMap { (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate }.max()
            guard let touched, Date().timeIntervalSince(touched) < 120 else { continue }
            let name = file.deletingPathExtension().lastPathComponent
            // Chrome downloads into "Unconfirmed 12345.crdownload" until it finishes.
            snapshot.name = name.hasPrefix("Unconfirmed") ? "Download" : name
            snapshot.path = file.path
            // Safari's .download is a folder with the totals in its Info.plist.
            if let info = NSDictionary(contentsOf: file.appendingPathComponent("Info.plist")) {
                let done = (info["DownloadEntryProgressBytesSoFar"] as? NSNumber)?.doubleValue ?? 0
                let total = (info["DownloadEntryProgressTotalToLoad"] as? NSNumber)?.doubleValue ?? 0
                if total > 0 { snapshot.fraction = min(1, done / total) }
            } else {
                snapshot.size = ByteCountFormatter.string(fromByteCount: Int64(values?.fileSize ?? 0), countStyle: .file)
            }
        }
        return snapshot
    }

    private func apply(_ snapshot: Snapshot) {
        guard let name = snapshot.name else {
            guard tracking != nil else { return }
            tracking = nil
            NotchActivityCenter.shared.remove("download")
            // The finished file is whatever just landed; nothing recent means it was cancelled.
            // Chrome hides the name until the end, so there the newest file has to do.
            if let finished = snapshot.newest, Date().timeIntervalSince(snapshot.newestDate) < 6,
               trackingName == "Download" || finished.lastPathComponent == trackingName {
                NotchActivityCenter.shared.post(NotchActivity(
                    id: "download-done", icon: "checkmark.circle.fill", tint: .green, text: finished.lastPathComponent, detail: "Done",
                    actionLabel: "Show", action: { NSWorkspace.shared.activateFileViewerSelecting([finished]) }
                ), for: 8)
            }
            return
        }
        tracking = snapshot.path
        trackingName = name
        NotchActivityCenter.shared.post(NotchActivity(
            id: "download", icon: "arrow.down.circle.fill", tint: .blue, text: name,
            detail: snapshot.fraction.map { "\(Int($0 * 100))%" } ?? snapshot.size, progress: snapshot.fraction, priority: 1
        ))
    }
}

// MARK: - Music aura

/// A glow behind the notch in the album cover's colours, moving like a solar
/// flare: tongues of light erupt from the bottom edge with the music, the bass
/// in the middle and the highs towards the corners.
struct MusicAura: View {
    let shape: NotchShape
    /// False where the notch itself is hidden (a fullscreen app, a zero-height notch).
    let visible: Bool
    /// The closed notch can droop towards the pointer; the glow follows it.
    var droops = false
    var screenUUID: String? = nil

    @ObservedObject private var music = MusicManager.shared
    @ObservedObject private var onAir = OnAirMonitor.shared
    @ObservedObject private var notifications = NotificationsViewModel.shared
    @ObservedObject private var capture = AudioCaptureManager.shared
    @ObservedObject private var pointer = PointerTracker.shared // redraws with the droop while the music is paused
    @Default(.musicAura) private var enabled
    @Default(.musicAuraStrength) private var strength

    private func levels(at time: Double) -> [Float] {
        guard music.isPlaying else { return [] }
        if capture.isCapturing, let live = AudioCaptureManager.shared.latestLevelsSnapshot(), !live.isEmpty { return live }
        // No beat to follow (no capture permission): a slow simmer instead.
        return Self.simmer(time, speed: 1.1, depth: 0.2, base: 0.3)
    }

    private static func simmer(_ time: Double, speed: Double, depth: Double, base: Double) -> [Float] {
        (0..<6).map { band -> Float in
            let phase: Double = time * speed * (1 - Double(band) * 0.1) + Double(band)
            return Float(base + depth * sin(phase))
        }
    }

    /// Soft plumes of light along the bottom edge, overlapping like plasma: each
    /// has its own rhythm, leans and wanders a little.
    private static func tongues(under rect: CGRect, levels: [Float], time: Double, scale: CGFloat) -> [Path] {
        let span = Double(rect.width) - 20
        let count = max(6, Int(span / 22))
        let bottom = Double(rect.maxY)
        return (0..<count).map { index in
            let seed = Double(index)
            let position = (seed + 0.5) / Double(count)
            // Bass in the middle, highs towards the corners.
            let spread = abs(position - 0.5) * 2 * Double(levels.count)
            let band = min(levels.count - 1, Int(spread))
            let flicker = 0.5 + 0.5 * sin(time * (1.3 + 0.37 * seed) + seed * 1.7)
            let energy = pow(Double(levels[band]), 1.5)
            let height = (8 + 38 * energy * flicker) * Double(scale)
            let width = 20 + 16 * pow(sin(seed * 3.3), 2)
            let x = Double(rect.minX) + 10 + span * position + 6 * sin(time * 0.4 + seed * 2.1)
            let lean = 0.35 * sin(time * 0.9 + seed)
            // An ellipse hanging from the edge, half of it hidden behind the notch.
            let plume = Path(ellipseIn: CGRect(x: -width / 2, y: -height / 2, width: width, height: height))
            return plume.applying(
                CGAffineTransform(translationX: x, y: bottom + height * 0.15).rotated(by: lean)
            )
        }
    }

    /// Room around the notch for the light to spill into.
    private static let margin: CGFloat = 34

    var body: some View {
        // A notification owns the glow while its banner is up.
        if enabled, visible, !music.isPlayerIdle, notifications.bannerGlow == nil {
            // 24 frames a second keeps the flares fluid without drawing at full rate.
            TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !music.isPlaying)) { timeline in
                let time = timeline.date.timeIntervalSinceReferenceDate
                let playing = music.isPlaying
                let levels: [Float] = levels(at: time)
                // A black-and-white cover has no colours to borrow: glow silver.
                let palette: [Color] = music.palette.isEmpty ? [.white, Color(white: 0.55), .white] : music.palette
                let colors: [Color] = palette.count == 1 ? palette + palette : palette
                let scale: CGFloat = [0.6, 1, 1.5][min(2, max(0, strength))]
                let loudness: CGFloat = levels.isEmpty ? 0 : CGFloat(levels.reduce(0, +) / Float(levels.count))
                let near: PointerDroop.Pointer? = droops ? PointerDroop.pointer(on: screenUUID) : nil

                Canvas { context, size in
                    let rect = CGRect(origin: .zero, size: size).insetBy(dx: Self.margin, dy: Self.margin)
                    // The colours slide slowly from side to side.
                    let drift: CGFloat = rect.width * 0.35 * CGFloat(sin(time * 0.3))
                    let shading = GraphicsContext.Shading.linearGradient(
                        Gradient(colors: colors),
                        startPoint: CGPoint(x: rect.minX + drift, y: rect.midY),
                        endPoint: CGPoint(x: rect.maxX + drift, y: rect.midY)
                    )
                    // Paused: a dim, still line until the player goes idle.
                    context.opacity = playing ? 0.5 + 0.5 * loudness : 0.3

                    // The steady corona hugging the notch.
                    context.drawLayer { layer in
                        layer.addFilter(.blur(radius: 5 * scale))
                        layer.fill(shape.path(in: rect.insetBy(dx: -1, dy: -1)), with: shading)
                        if let near, let droop = PointerDroop.droop(around: rect, shape: shape, pointer: near) {
                            layer.fill(droop, with: shading)
                        }
                    }
                    guard !levels.isEmpty else { return }

                    // The flares: each tongue has its own rhythm, leans and wanders a little.
                    context.drawLayer { layer in
                        layer.addFilter(.blur(radius: 5 * scale))
                        // Where plumes overlap they add up and burn brighter.
                        layer.blendMode = .plusLighter
                        layer.opacity = 0.75
                        for tongue in Self.tongues(under: rect, levels: levels, time: time, scale: scale) {
                            layer.fill(tongue, with: shading)
                        }
                    }
                }
                .padding(-Self.margin)
                .allowsHitTesting(false)
            }
            .transition(.opacity)
        }
    }
}

// MARK: - Pointer droop

/// Where the pointer is, but only while it is close to the top middle of a
/// screen: the rest of the time nothing is published and nothing redraws.
/// The published position trails the real one a little and the pull builds up
/// and lets go gradually, so the droop moves like a liquid, not a cursor.
@MainActor
final class PointerTracker: ObservableObject {
    static let shared = PointerTracker()
    /// How far from the notch the droop starts to wake.
    static let reach: CGFloat = 120

    /// Screen coordinates, nil when the pointer is nowhere near a notch.
    @Published private(set) var location: CGPoint?
    /// 0...1: eases in when the pointer arrives and out when it leaves.
    @Published private(set) var pull: CGFloat = 0

    private var target: CGPoint?
    private var monitors: [Any] = []
    private var ticker: Timer?

    private init() {}

    func start() {
        guard monitors.isEmpty else { return }
        // A hop instead of MainActor.assumeIsolated: its executor check crashed in the
        // Swift runtime from this handler (EXC_BAD_ACCESS, 16 Nov), and it runs on every move.
        let moved: (NSEvent) -> Void = { [weak self] _ in
            Task { @MainActor in self?.update() }
        }
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged], handler: moved) {
            monitors.append(monitor)
        }
        // Global monitors don't see moves over our own window.
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved], handler: { moved($0); return $0 }) {
            monitors.append(monitor)
        }
        update()
    }

    func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        ticker?.invalidate()
        ticker = nil
        (target, location, pull) = (nil, nil, 0)
    }

    private func update() {
        let point = NSEvent.mouseLocation
        let near = Defaults[.pointerDroop] && NSScreen.screens.contains { screen in
            screen.frame.contains(point) && screen.frame.maxY - point.y < Self.reach && abs(point.x - screen.frame.midX) < 130 + Self.reach
        }
        target = near ? point : nil
        if near, location == nil { location = point }
        guard ticker == nil, location != nil else { return }
        // Runs only while there is something to settle.
        ticker = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.settle() }
        }
    }

    private func settle() {
        guard let current = location else { return }
        if let target {
            location = CGPoint(x: current.x + (target.x - current.x) * 0.22, y: current.y + (target.y - current.y) * 0.22)
        }
        pull += ((target == nil ? 0 : 1) - pull) * 0.12
        let arrived = target.map { hypot($0.x - current.x, $0.y - current.y) < 0.3 } ?? true
        if target == nil, pull < 0.01 {
            location = nil
            pull = 0
        }
        if location == nil || (arrived && pull > 0.99) {
            ticker?.invalidate()
            ticker = nil
        }
    }
}

/// The closed notch notices the pointer like ferrofluid notices a magnet: the
/// edge nearest to it first swells into a broad, shallow mound, and as the
/// pointer comes closer a peak rises out of the mound towards it. Black, so it
/// reads as the notch itself reaching out.
struct PointerDroop: View {
    /// Closed, and on a display where the closed notch is showing.
    let visible: Bool
    let screenUUID: String?
    /// The notch as drawn: its side walls sit inside the frame by the top corner radius.
    let shape: NotchShape

    @ObservedObject private var pointer = PointerTracker.shared

    /// Room around the notch for the droop to reach into.
    private static let margin: CGFloat = 40

    var body: some View {
        if visible, let near = Self.pointer(on: screenUUID) {
            Canvas { context, size in
                let notch = CGRect(origin: .zero, size: size).insetBy(dx: Self.margin, dy: Self.margin)
                if let droop = Self.droop(around: notch, shape: shape, pointer: near) {
                    context.fill(droop, with: .color(.black))
                }
            }
            .padding(-Self.margin)
            .allowsHitTesting(false)
        }
    }

    struct Pointer { let location: CGPoint; let pull: CGFloat; let screen: CGRect }

    /// The eased pointer, while it is near the top of this notch's screen (the tracker
    /// only publishes one while the droop is switched on).
    @MainActor static func pointer(on screenUUID: String?) -> Pointer? {
        let tracker = PointerTracker.shared
        guard let location = tracker.location,
              let screen = screenUUID.flatMap({ NSScreen.screen(withUUID: $0) }) ?? NSScreen.main,
              screen.frame.contains(location) else { return nil }
        return Pointer(location: location, pull: tracker.pull, screen: screen.frame)
    }

    /// The droop for a notch drawn at `notch` in a canvas. Also used by the music
    /// aura, so its light wraps the droop like it wraps the notch.
    static func droop(around notch: CGRect, shape: NotchShape, pointer: Pointer) -> Path? {
        // The notch sits centred at the top of its screen: map the pointer into the canvas.
        let target = CGPoint(x: notch.midX + pointer.location.x - pointer.screen.midX, y: notch.minY + pointer.screen.maxY - pointer.location.y)
        return droop(from: notch.insetBy(dx: shape.topCornerRadius, dy: 0), towards: target, pull: pointer.pull, cornerRadius: shape.bottomCornerRadius)
    }

    /// The notch with a drip pulled towards `target`: a tapered spike hanging from the bottom
    /// edge and leaning at the pointer, blended into the notch with a smooth fillet. Built
    /// from distance fields, so it keeps the same shape wherever it hangs.
    static func droop(from notch: CGRect, towards target: CGPoint, pull: CGFloat = 1, cornerRadius: CGFloat = 14) -> Path? {
        guard !notch.contains(target) else { return nil } // inside the notch there is nothing to reach for
        let radius = min(cornerRadius, notch.height / 2, notch.width / 2)
        // The notch carries on up off the top of the screen, so nothing rounds off up there.
        let inner = CGRect(x: notch.minX + radius, y: notch.maxY - 2000, width: max(0, notch.width - 2 * radius), height: 2000 - radius)
        func notchDistance(_ p: CGPoint) -> CGFloat {
            let qx = max(inner.minX - p.x, p.x - inner.maxX), qy = max(inner.minY - p.y, p.y - inner.maxY)
            return hypot(max(qx, 0), max(qy, 0)) + min(max(qx, qy), 0) - radius
        }

        // How far the pointer is from the notch's outline.
        let core = CGPoint(x: min(max(target.x, inner.minX), inner.maxX), y: min(max(target.y, inner.minY), inner.maxY))
        let gap = hypot(target.x - core.x, target.y - core.y)
        guard gap > radius else { return nil }
        let distance = gap - radius
        // It always hangs from the bottom edge, like fluid from a ceiling: the sides are too
        // short to root a drip on. It slides along the bottom under the pointer, and past
        // the ends it hangs from the corner and leans out, at most 35° from straight down.
        // Rooted a little in from the corners, so the drip never presses into a side wall.
        let inset = min(8, inner.width / 2)
        let base = CGPoint(x: min(max(target.x, inner.minX + inset), inner.maxX - inset), y: notch.maxY)
        let maxLean = CGFloat.pi * 35 / 180
        let lean = min(max(atan2(target.x - base.x, max(target.y - base.y, 0.001)), -maxLean), maxLean)
        let aim = CGPoint(x: sin(lean), y: cos(lean))

        let closeness = max(0, 1 - distance / PointerTracker.reach)
        let strength = closeness * closeness * pull
        // It never touches the pointer: at most 26pt, and never more than 70% of the way.
        let length = min(26 * strength, distance * 0.7)
        guard length > 0.3 else { return nil }

        // The spike: wide where it leaves the notch, a small round tip at the end.
        let tipRadius = 2.5 + 2 * strength, rootRadius: CGFloat = 8
        let root = CGPoint(x: base.x - aim.x * rootRadius, y: base.y - aim.y * rootRadius)
        // The tip ends exactly `length` out, even while the drip is smaller than its own tip.
        let reach = length - tipRadius
        let tip = CGPoint(x: base.x + aim.x * reach, y: base.y + aim.y * reach)
        func spikeDistance(_ p: CGPoint) -> CGFloat {
            let span = CGPoint(x: tip.x - root.x, y: tip.y - root.y)
            let squared = max(0.0001, span.x * span.x + span.y * span.y)
            let h = min(1, max(0, ((p.x - root.x) * span.x + (p.y - root.y) * span.y) / squared))
            return hypot(p.x - root.x - span.x * h, p.y - root.y - span.y * h) - (rootRadius + (tipRadius - rootRadius) * h)
        }
        // Far away the fillet is all there is (a broad, low swell); it widens as the spike grows,
        // and settles back into the notch over the last 14pt, so the pointer crossing the edge
        // finds nothing left to snap off.
        let blend = (4 + 30 * strength) * min(1, distance / 14)
        func inside(_ p: CGPoint) -> Bool {
            let a = notchDistance(p), b = spikeDistance(p)
            let k = blend
            let h = max(k - abs(a - b), 0) / k
            return min(a, b) - h * h * k / 4 <= 0
        }

        // Trace the outline by casting rays out from a point inside the notch behind the spike.
        let anchor = CGPoint(x: base.x - aim.x * 30, y: base.y - aim.y * 30)
        var path = Path()
        path.move(to: anchor)
        let rays = 120, spread = CGFloat.pi * 0.49
        for ray in 0...rays {
            let angle = (CGFloat(ray) / CGFloat(rays) * 2 - 1) * spread
            let direction = CGPoint(x: aim.x * cos(angle) - aim.y * sin(angle), y: aim.x * sin(angle) + aim.y * cos(angle))
            func at(_ t: CGFloat) -> CGPoint { CGPoint(x: anchor.x + direction.x * t, y: anchor.y + direction.y * t) }
            var low: CGFloat = 0, high: CGFloat = 0
            let step: CGFloat = 1.5, limit: CGFloat = 160
            while high < limit, inside(at(high + step)) { high += step }
            if high < limit {
                (low, high) = (high, high + step)
                for _ in 0..<8 {
                    let mid = (low + high) / 2
                    if inside(at(mid)) { low = mid } else { high = mid }
                }
            }
            path.addLine(to: at(low == 0 && high >= limit ? limit : low))
        }
        path.closeSubpath()
        return path
    }
}
