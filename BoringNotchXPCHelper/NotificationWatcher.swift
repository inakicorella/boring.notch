//
//  NotificationWatcher.swift
//  BoringNotchXPCHelper
//
//  Watches macOS Notification Center banners via the Accessibility API and
//  reports each new notification. Runs inside the (non-sandboxed) helper, which
//  already owns the Accessibility permission.
//
//  The banner hierarchy on recent macOS is:
//    AXWindow "Notification Center"
//      └─ AXGroup, subrole AXNotificationCenterBanner
//           (AXDescription = "<App>, <title>, <subtitle>, <body>")
//           └─ AXStaticText ×n, AXIdentifier "title" / "subtitle" / "body"
//

import AppKit
import ApplicationServices

/// A single observed notification, before it crosses the XPC boundary.
struct ObservedNotification {
    let appName: String
    let title: String
    let subtitle: String
    let body: String
    let postedAt: Date

    /// The banner's own identifier (a fresh UUID per banner), "" when unavailable.
    var bannerID = ""

    /// Signature used to de-duplicate repeated reads of the same banner. It
    /// includes the banner's identity, so the same text arriving again is new.
    var signature: String { "\(bannerID)\u{1}\(appName)\u{1}\(title)\u{1}\(subtitle)\u{1}\(body)" }
}

private let kNotificationCenterBundleID = "com.apple.notificationcenterui"
private let kNotificationBannerSubrole = "AXNotificationCenterBanner"

final class NotificationWatcher {
    private var appElement: AXUIElement?
    private var ncPID: pid_t = 0

    /// Dedicated serial queue + dispatch timer. The helper is an XPC service with
    /// no running main run loop, so a RunLoop Timer / AXObserver source would never
    /// fire. A DispatchSourceTimer needs no run loop; AX attribute reads are safe
    /// to perform synchronously from any thread.
    private let queue = DispatchQueue(label: "BoringNotchXPCHelper.notificationWatcher")
    private var pollTimer: DispatchSourceTimer?
    // Fast enough to catch a banner while it is still sliding in, so hiding it isn't a visible flash.
    private let pollInterval: TimeInterval = 0.2

    /// When true, the window holding macOS banners is parked off-screen: the notch
    /// shows them instead, and they still land in Notification Center as usual.
    static var hideBanners: Bool {
        get { flagLock.withLock { hidden } }
        set { flagLock.withLock { hidden = newValue } }
    }
    private static let flagLock = NSLock()
    nonisolated(unsafe) private static var hidden = false
    /// Tells us the instant the banner window appears or is moved back, so it is
    /// parked before its banner has slid into view; the timer alone left a flash.
    private var observer: AXObserver?
    private static let parked = CGPoint(x: 30000, y: 30000)
    /// Where the banner window was before it was parked, to put it back.
    private var home = CGPoint.zero
    private var ticks = 0

    /// Signatures with the time last seen on screen. Refreshed every scan, so a
    /// banner that lingers (Alert style) is never re-emitted while it's visible.
    private var seen: [String: Date] = [:]
    private let dedupWindow: TimeInterval = 12
    private var isStarted = false

    /// Called for every newly observed notification (on the watcher's queue).
    var onNotification: ((ObservedNotification) -> Void)?

    /// Returns false if Accessibility isn't trusted or Notification Center isn't found.
    @discardableResult
    func start() -> Bool {
        var didStart = false
        queue.sync { didStart = self.startLocked() }
        return didStart
    }

    func stop() {
        queue.sync { self.stopLocked() }
    }

    // MARK: - Queue-isolated implementation

    private func startLocked() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        guard !isStarted else { return true }
        guard attachToNotificationCenter() else { return false }

        isStarted = true

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + pollInterval, repeating: pollInterval)
        timer.setEventHandler { [weak self] in
            self?.tick()
        }
        timer.resume()
        pollTimer = timer
        return true
    }

    private func stopLocked() {
        // Bring back any banner that is parked right now.
        for window in bannerWindows() { park(window, hasBanners: false) }
        stopObserving()
        isStarted = false
        pollTimer?.cancel()
        pollTimer = nil
        appElement = nil
        seen.removeAll()
        ncPID = 0
    }

    private func tick() {
        // Re-attach if Notification Center restarted (pid changed).
        if !isNotificationCenterAlive() {
            appElement = nil
            _ = attachToNotificationCenter()
        }
        // The fast pace only matters for catching a banner to hide; mirroring alone reads every third tick.
        ticks += 1
        guard Self.hideBanners || ticks % 3 == 0 else { return }
        scanAndEmit()
    }

    private func isNotificationCenterAlive() -> Bool {
        guard ncPID != 0 else { return false }
        return NSRunningApplication(processIdentifier: ncPID) != nil
    }

    private func attachToNotificationCenter() -> Bool {
        guard let ncApp = NSRunningApplication
            .runningApplications(withBundleIdentifier: kNotificationCenterBundleID).first else {
            return false
        }
        let pid = ncApp.processIdentifier
        appElement = AXUIElementCreateApplication(pid)
        ncPID = pid
        observe(pid)
        return true
    }

    private func observe(_ pid: pid_t) {
        stopObserving()
        var created: AXObserver?
        let callback: AXObserverCallback = { _, _, _, context in
            guard let context else { return }
            let watcher = Unmanaged<NotificationWatcher>.fromOpaque(context).takeUnretainedValue()
            watcher.queue.async { if watcher.isStarted { watcher.scanAndEmit() } }
        }
        guard AXObserverCreate(pid, callback, &created) == .success, let created, let appElement else { return }
        for name in [kAXWindowCreatedNotification, kAXWindowMovedNotification] {
            AXObserverAddNotification(created, appElement, name as CFString, Unmanaged.passUnretained(self).toOpaque())
        }
        observer = created
        // The helper has no main run loop, so the observer gets a thread of its own.
        Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(created), .defaultMode)
            CFRunLoopRun() // returns once the source is invalidated
        }.start()
    }

    private func stopObserving() {
        if let observer { CFRunLoopSourceInvalidate(AXObserverGetRunLoopSource(observer)) }
        observer = nil
    }

    deinit { stopObserving() }

    /// Banners and Notification Center share one window (a system dialog); the
    /// other windows are desktop widgets and must never be touched.
    private func bannerWindows() -> [AXUIElement] {
        guard let appElement else { return [] }
        return (copyAttr(appElement, kAXWindowsAttribute) as? [AXUIElement] ?? []).filter { str($0, kAXSubroleAttribute) == "AXSystemDialog" }
    }

    // MARK: - Reading

    /// Walk all banner windows, extract notifications, emit unseen ones. Safe to
    /// call repeatedly (idempotent via de-dup).
    private func scanAndEmit() {
        pruneSeen()

        for window in bannerWindows() {
            // The same window is Notification Center itself when it is open: leave it
            // where it is, and don't mirror its list of old notifications as new ones.
            if isCenterOpen(window) {
                park(window, hasBanners: false)
                continue
            }
            let groups = notificationGroups(in: window)
            // Once its banner is gone the window stays away while hiding is on: bringing it
            // back would show the banner's slide-out, and macOS re-places it for the next one.
            if !groups.isEmpty || !Self.hideBanners { park(window, hasBanners: !groups.isEmpty) }
            for group in groups {
                guard let observed = parseGroup(group) else { continue }

                let isNew = seen[observed.signature] == nil
                seen[observed.signature] = Date()
                if isNew { onNotification?(observed) }
            }
        }
    }

    /// Moves the banner window off-screen (or back). macOS puts the window back in
    /// place each time it presents a new banner, which is what the observer catches.
    private func park(_ window: AXUIElement, hasBanners: Bool) {
        guard let value = copyAttr(window, kAXPositionAttribute) else { return }
        var position = CGPoint.zero
        AXValueGetValue(value as! AXValue, .cgPoint, &position)
        let isParked = position == Self.parked
        // Alerts carry buttons the notch can't offer, so they must stay reachable.
        let shouldPark = Self.hideBanners && hasBanners && !hasAlert(in: window)
        guard shouldPark != isParked else { return }
        if shouldPark { home = position }
        move(window, to: shouldPark ? Self.parked : home)
    }

    private func move(_ window: AXUIElement, to point: CGPoint) {
        var target = point
        if let axValue = AXValueCreate(.cgPoint, &target) {
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, axValue)
        }
    }

    /// Open, the window gains the list wrapper, the "Notification Center" heading and
    /// the Edit Widgets button; a window that only carries banners has none of them.
    private func isCenterOpen(_ element: AXUIElement, depth: Int = 0) -> Bool {
        if depth > 5 || str(element, kAXSubroleAttribute) == kNotificationBannerSubrole { return false }
        if str(element, kAXRoleAttribute) == "AXHeading" { return true }
        if let id = str(element, kAXIdentifierAttribute), id == "AXNotificationListItems" || id == "widget-editor-button" { return true }
        return (copyAttr(element, kAXChildrenAttribute) as? [AXUIElement] ?? []).contains { isCenterOpen($0, depth: depth + 1) }
    }

    private func hasAlert(in element: AXUIElement, depth: Int = 0) -> Bool {
        if depth > 12 { return false }
        if str(element, kAXSubroleAttribute) == "AXNotificationCenterAlert" { return true }
        return (copyAttr(element, kAXChildrenAttribute) as? [AXUIElement] ?? []).contains { hasAlert(in: $0, depth: depth + 1) }
    }

    /// Notification banners are AXGroups with subrole "AXNotificationCenterBanner".
    private func notificationGroups(in window: AXUIElement) -> [AXUIElement] {
        var groups: [AXUIElement] = []
        func walk(_ el: AXUIElement, depth: Int) {
            if depth > 12 { return }
            if str(el, kAXSubroleAttribute) == kNotificationBannerSubrole {
                groups.append(el)
                return // the banner is a leaf container; no need to descend further
            }
            if let children = copyAttr(el, kAXChildrenAttribute) as? [AXUIElement] {
                for c in children { walk(c, depth: depth + 1) }
            }
        }
        walk(window, depth: 0)
        return groups
    }

    private func parseGroup(_ group: AXUIElement) -> ObservedNotification? {
        // Static texts carry stable AXIdentifiers ("title"/"subtitle"/"body").
        var byID: [String: String] = [:]
        var ordered: [String] = []
        func walk(_ el: AXUIElement, _ depth: Int) {
            if depth > 8 { return }
            if str(el, kAXRoleAttribute) == (kAXStaticTextRole as String) {
                let value = str(el, kAXValueAttribute) ?? str(el, kAXTitleAttribute) ?? ""
                if !value.isEmpty {
                    ordered.append(value)
                    let id = str(el, kAXIdentifierAttribute) ?? ""
                    if !id.isEmpty, byID[id] == nil { byID[id] = value }
                }
            }
            if let children = copyAttr(el, kAXChildrenAttribute) as? [AXUIElement] {
                for c in children { walk(c, depth + 1) }
            }
        }
        walk(group, 0)

        let title = byID["title"] ?? ordered.first ?? ""
        let subtitle = byID["subtitle"] ?? ""
        let body = byID["body"] ?? (ordered.count > 1 ? Array(ordered.dropFirst()).joined(separator: "\n") : "")
        guard !title.isEmpty || !body.isEmpty else { return nil }

        // The group's description is "<App>, <title>, <subtitle>, <body>".
        let appName = extractAppName(desc: str(group, kAXDescriptionAttribute) ?? "", title: title)

        return ObservedNotification(
            appName: appName,
            title: title,
            subtitle: subtitle,
            body: body,
            postedAt: Date(),
            bannerID: str(group, kAXIdentifierAttribute) ?? ""
        )
    }

    private func extractAppName(desc: String, title: String) -> String {
        let raw = desc.trimmingCharacters(in: .whitespaces)
        guard !raw.isEmpty else { return "" }
        // Cut everything from ", <title>" onward, leaving the leading app name.
        if !title.isEmpty, let r = raw.range(of: ", \(title)") {
            return String(raw[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
        }
        // Fallback: first comma-separated component.
        if let comma = raw.range(of: ", ") {
            return String(raw[..<comma.lowerBound]).trimmingCharacters(in: .whitespaces)
        }
        return raw
    }

    private func pruneSeen() {
        let cutoff = Date().addingTimeInterval(-dedupWindow)
        seen = seen.filter { $0.value > cutoff }
    }

    // MARK: - AX helpers

    private func copyAttr(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success ? v : nil
    }

    private func str(_ el: AXUIElement, _ attr: String) -> String? {
        copyAttr(el, attr) as? String
    }
}
