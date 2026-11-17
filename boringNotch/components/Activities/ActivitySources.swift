//
//  ActivitySources.swift
//  boringNotch
//
//  The small producers that feed NotchActivityCenter: devices, verification
//  codes, screenshots, rain, downloads and the morning greeting.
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
