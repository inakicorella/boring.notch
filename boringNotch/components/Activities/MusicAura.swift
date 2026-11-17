//
//  MusicAura.swift
//  boringNotch
//
//  An album-coloured light around the notch that flares with the music.
//

import AppKit
import Defaults
import SwiftUI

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
