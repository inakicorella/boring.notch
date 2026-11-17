//
//  PointerDroop.swift
//  boringNotch
//
//  The closed notch reaching for the pointer like ferrofluid.
//

import AppKit
import Defaults
import SwiftUI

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
