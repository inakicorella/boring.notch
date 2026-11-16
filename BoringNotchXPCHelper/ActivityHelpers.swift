//
//  ActivityHelpers.swift
//  BoringNotchXPCHelper
//
//  Things the sandboxed app can't do itself: run system_profiler and read the
//  screenshot folder.
//

import ApplicationServices
import Foundation

enum ActivityHelpers {
    static func bluetoothDevices() -> Data? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        process.arguments = ["SPBluetoothDataType", "-json"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data : nil
    }

    private static let lock = NSLock()
    private static var seenScreenshots: Set<String>?

    // shortcut: polled by the app every few seconds instead of streamed;
    // upgrade to a DispatchSource + listener callback if the lag ever matters.
    static func newScreenshots() -> [String: Data] {
        lock.lock()
        defer { lock.unlock() }

        let custom = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location")
        let folder = custom.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
        let names = Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])

        guard let seen = seenScreenshots else {
            seenScreenshots = names
            return [:]
        }
        seenScreenshots = names

        var result: [String: Data] = [:]
        // Screen recordings carry the same tag: only still images are previews.
        let images: Set<String> = ["png", "jpg", "jpeg", "heic", "tiff", "gif", "bmp"]
        for name in names.subtracting(seen) where !name.hasPrefix(".") && images.contains((name as NSString).pathExtension.lowercased()) {
            let url = folder.appendingPathComponent(name)
            // macOS tags its own captures; this skips every other new file.
            guard getxattr(url.path, "com.apple.metadata:kMDItemIsScreenCapture", nil, 0, 0, 0) >= 0,
                  let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size < 40_000_000,
                  let data = try? Data(contentsOf: url) else { continue }
            result[name] = data
        }
        return result
    }

    // MARK: - Menu bar occupancy

    /// Frames (global, top-left origin) of the children of an app's menu bar
    /// (`AXMenuBar`) or of its status items (`AXExtrasMenuBar`).
    private static func itemFrames(pid: pid_t, bar: String) -> [CGRect] {
        let app = AXUIElementCreateApplication(pid)
        // An unresponsive app must not stall the whole sweep.
        AXUIElementSetMessagingTimeout(app, 0.15)
        var barValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, bar as CFString, &barValue) == .success, let barValue,
              CFGetTypeID(barValue) == AXUIElementGetTypeID() else { return [] }
        var children: CFTypeRef?
        guard AXUIElementCopyAttributeValue(barValue as! AXUIElement, kAXChildrenAttribute as CFString, &children) == .success,
              let items = children as? [AXUIElement] else { return [] }
        return items.compactMap { item in
            var position: CFTypeRef?, size: CFTypeRef?
            guard AXUIElementCopyAttributeValue(item, kAXPositionAttribute as CFString, &position) == .success,
                  AXUIElementCopyAttributeValue(item, kAXSizeAttribute as CFString, &size) == .success,
                  let position, let size else { return nil }
            var origin = CGPoint.zero, extent = CGSize.zero
            AXValueGetValue(position as! AXValue, .cgPoint, &origin)
            AXValueGetValue(size as! AXValue, .cgSize, &extent)
            return CGRect(origin: origin, size: extent)
        }
    }

    static func menuBarOccupancy(frontPID: pid_t, pids: [pid_t]) -> (left: Double, right: Double) {
        guard AXIsProcessTrusted() else { return (-1, -1) }
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 8)
        CGGetActiveDisplayList(8, &ids, &count)
        let displays = ids.prefix(Int(count)).map { CGDisplayBounds($0) }

        // Accessibility reports the bar of whichever display owns it right now;
        // distances from that display's edges hold for every display.
        func inMenuBar(_ frame: CGRect) -> CGRect? {
            displays.first { $0.contains(CGPoint(x: frame.midX, y: frame.midY)) && frame.minY - $0.minY < 40 && frame.width > 0 }
        }
        var left = 0.0, right = 0.0
        for frame in itemFrames(pid: frontPID, bar: kAXMenuBarAttribute as String) {
            if let display = inMenuBar(frame) { left = max(left, frame.maxX - display.minX) }
        }
        for pid in pids {
            for frame in itemFrames(pid: pid, bar: "AXExtrasMenuBar") {
                if let display = inMenuBar(frame) { right = max(right, display.maxX - frame.minX) }
            }
        }
        return (left, right)
    }
}
