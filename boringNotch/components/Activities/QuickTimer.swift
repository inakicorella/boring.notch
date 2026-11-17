//
//  QuickTimer.swift
//  boringNotch
//
//  "10m pasta": a countdown ring on the closed notch with a chime at the end.
//

import AppKit
import SwiftUI

@MainActor
final class QuickTimers {
    static let shared = QuickTimers()

    private struct Running: Codable {
        let label: String
        let start: Date
        let end: Date
    }

    /// Saved so a timer survives the app restarting.
    private var running: [Running] = [] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(running), forKey: "quickTimersRunning") }
    }
    private var ticker: Timer?
    private let activityID = "timer"

    private init() {
        // A timer that ran out while the app was closed is dropped quietly, not chimed hours late.
        guard let data = UserDefaults.standard.data(forKey: "quickTimersRunning"),
              let saved = try? JSONDecoder().decode([Running].self, from: data).filter({ $0.end > Date().addingTimeInterval(-60) }),
              !saved.isEmpty else { return }
        running = saved
        startTicking()
        refresh()
    }

    private func startTicking() {
        guard ticker == nil else { return }
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    /// "10m pasta", "1h30m", "90s tea", "25" (bare number = minutes), "stop".
    /// Returns false when the text isn't a duration.
    @discardableResult
    func submit(_ input: String) -> Bool {
        let text = input.trimmingCharacters(in: .whitespaces)
        if ["stop", "cancel", "clear"].contains(text.lowercased()) {
            running.removeAll()
            refresh()
            return true
        }
        guard let parsed = Self.parse(text) else { return false }
        let now = Date()
        running.append(Running(label: parsed.label, start: now, end: now.addingTimeInterval(parsed.seconds)))
        startTicking()
        refresh()
        return true
    }

    private func refresh() {
        let now = Date()
        for done in running where done.end <= now {
            NSSound(named: "Glass")?.play()
            NotchActivityCenter.shared.post(
                NotchActivity(id: "timer-done", icon: "bell.fill", tint: .yellow, text: done.label, detail: "Done"),
                for: 12
            )
        }
        running.removeAll { $0.end <= now }

        // The one that ends soonest owns the notch.
        guard let next = running.min(by: { $0.end < $1.end }) else {
            ticker?.invalidate()
            ticker = nil
            NotchActivityCenter.shared.remove(activityID)
            return
        }
        let left = Int(ceil(next.end.timeIntervalSince(now)))
        let clock = left >= 3600
            ? String(format: "%d:%02d:%02d", left / 3600, left % 3600 / 60, left % 60)
            : String(format: "%d:%02d", left / 60, left % 60)
        NotchActivityCenter.shared.post(NotchActivity(
            id: activityID, icon: "timer", tint: .yellow, text: next.label, detail: clock,
            progress: next.end.timeIntervalSince(now) / next.end.timeIntervalSince(next.start), priority: 1,
            actionLabel: "Stop",
            action: { [weak self] in
                self?.running.removeAll { $0.end == next.end }
                self?.refresh()
            }
        ))
    }

    static func parse(_ text: String) -> (seconds: TimeInterval, label: String)? {
        let pattern = #"^(?:(\d+)\s*h(?:ours?|rs?)?)?\s*(?:(\d+)\s*m(?:in(?:utes?|s)?)?)?\s*(?:(\d+)\s*s(?:ec(?:onds?|s)?)?)?(?:\s+(.*))?$"#
        let bare = #"^(\d+)(?:\s+(.*))?$"#
        func groups(_ pattern: String) -> [String?]? {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
            return (1..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } }
        }
        var seconds = 0.0
        var label: String?
        // Units first: "5 min stretch" must not read as a bare "5" labelled "min stretch".
        if let g = groups(pattern), g[0] != nil || g[1] != nil || g[2] != nil {
            seconds = (Double(g[0] ?? "") ?? 0) * 3600 + (Double(g[1] ?? "") ?? 0) * 60 + (Double(g[2] ?? "") ?? 0)
            label = g[3]
        } else if let g = groups(bare) {
            seconds = (Double(g[0] ?? "") ?? 0) * 60
            label = g[1]
        }
        guard seconds > 0, seconds <= 24 * 3600 else { return nil }
        let trimmed = label?.trimmingCharacters(in: .whitespaces) ?? ""
        return (seconds, trimmed.isEmpty ? "Timer" : trimmed.prefix(1).uppercased() + trimmed.dropFirst())
    }

    #if DEBUG
    /// Runs once at launch in debug builds.
    static func selfCheck() {
        assert(parse("10m pasta")! == (600, "Pasta"))
        assert(parse("1h30m")! == (5400, "Timer"))
        assert(parse("90s tea")! == (90, "Tea"))
        assert(parse("25")! == (1500, "Timer"))
        assert(parse("5 min stretch")! == (300, "Stretch"))
        assert(parse("pasta") == nil && parse("") == nil && parse("0m") == nil)
    }
    #endif
}

// MARK: - Input

/// The notch window never becomes key (it must not steal focus), so typing a
/// timer happens in this small key-capable panel just under the notch.
final class TimerInputPanel: NSPanel, NSWindowDelegate {
    private static var current: TimerInputPanel?

    override var canBecomeKey: Bool { true }

    @MainActor
    static func show(on screen: NSScreen?) {
        current?.close()
        guard let screen = screen ?? NSScreen.main else { return }
        let size = NSSize(width: 280, height: 44)
        let panel = TimerInputPanel(
            contentRect: NSRect(x: screen.frame.midX - size.width / 2, y: screen.frame.maxY - 110, width: size.width, height: size.height),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.level = .mainMenu + 4
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.delegate = panel
        panel.contentView = NSHostingView(rootView: TimerInputView { [weak panel] in panel?.close() })
        current = panel
        panel.makeKeyAndOrderFront(nil)
    }

    func windowDidResignKey(_ notification: Notification) { close() }

    func windowWillClose(_ notification: Notification) {
        if Self.current === self { Self.current = nil }
    }

    override func cancelOperation(_ sender: Any?) { close() }
}

private struct TimerInputView: View {
    let dismiss: () -> Void
    @State private var text = ""
    @State private var invalid = false
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "timer").foregroundStyle(.yellow)
            TextField("10m pasta  ·  stop", text: $text)
                .textFieldStyle(.plain)
                .focused($focused)
                .onSubmit {
                    if QuickTimers.shared.submit(text) { dismiss() } else { invalid = true }
                }
        }
        .font(.system(size: 15, weight: .medium, design: .rounded))
        .foregroundStyle(invalid ? .red : .white)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 14).fill(.black))
        .onChange(of: text) { invalid = false }
        .onAppear { focused = true }
    }
}
