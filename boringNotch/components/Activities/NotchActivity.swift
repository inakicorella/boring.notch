//
//  NotchActivity.swift
//  boringNotch
//
//  One shared "live activity" slot on the closed notch. Every small feature
//  (meeting countdown, timers, device cards, rain, codes...) posts here instead
//  of growing its own branch in ContentView.
//

import Defaults
import SwiftUI

struct NotchActivity: Identifiable {
    /// One per source: posting the same id again replaces the previous one.
    let id: String
    var icon: String
    var tint: Color = .white
    /// Left of the notch, next to the icon.
    var text: String
    /// Right of the notch.
    var detail: String = ""
    /// Shown instead of `detail` when the menu bar is too crowded for the full card.
    var compactDetail: String? = nil
    /// 0...1, drawn as a ring next to `detail`.
    var progress: Double? = nil
    /// Higher wins the slot. 2 = brief announcements, 1 = ongoing (meeting, timer).
    var priority: Int = 2
    /// Short label for the open-notch button (e.g. "Join"); nil hides the button.
    var actionLabel: String? = nil
    var action: (() -> Void)? = nil
}

@MainActor
final class NotchActivityCenter: ObservableObject {
    static let shared = NotchActivityCenter()

    @Published private(set) var activities: [NotchActivity] = []
    private var expiry: [String: Task<Void, Never>] = [:]

    /// Highest priority; among equals, the most recently posted.
    var current: NotchActivity? {
        activities.enumerated().max { ($0.element.priority, $0.offset) < ($1.element.priority, $1.offset) }?.element
    }

    /// `seconds == nil` keeps the activity until `remove` (or a replacing post).
    func post(_ activity: NotchActivity, for seconds: TimeInterval? = nil) {
        expiry.removeValue(forKey: activity.id)?.cancel()
        withAnimation(.smooth) {
            // Keep the slot of an activity that only updates (a ticking countdown)
            // so two ongoing activities don't swap places every second.
            if let index = activities.firstIndex(where: { $0.id == activity.id }) {
                activities[index] = activity
            } else {
                activities.append(activity)
            }
        }
        guard let seconds else { return }
        expiry[activity.id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.remove(activity.id)
        }
    }

    func remove(_ id: String) {
        expiry.removeValue(forKey: id)?.cancel()
        guard activities.contains(where: { $0.id == id }) else { return }
        withAnimation(.smooth) { activities.removeAll { $0.id == id } }
    }
}

/// How much of the menu bar beside the notch is actually free, so an activity
/// never covers the app's menus or the status icons.
@MainActor
final class MenuBarSpace: ObservableObject {
    static let shared = MenuBarSpace()

    /// Points occupied from the left edge (menus) and the right edge (status
    /// items); -1 = unknown (the helper has no Accessibility access).
    @Published private(set) var left: Double = -1
    @Published private(set) var right: Double = -1
    private var refreshing = false

    private init() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in Task { @MainActor in self?.refresh() } }
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        refresh()
    }

    func refresh() {
        guard !refreshing, let front = NSWorkspace.shared.frontmostApplication else { return }
        refreshing = true
        let pids = NSWorkspace.shared.runningApplications.map { NSNumber(value: $0.processIdentifier) }
        Task {
            let result = await XPCHelperClient.shared.menuBarOccupancy(frontPID: front.processIdentifier, pids: pids)
            (left, right) = result
            refreshing = false
        }
    }

    /// Room for each wing on `screen`. Both wings get the smaller side, since
    /// they must stay symmetric around the notch.
    func freeWing(on screen: NSScreen?, notchWidth: CGFloat) -> CGFloat {
        guard let screen else { return .infinity }
        let side = (screen.frame.width - notchWidth) / 2 - 5 - 8 // 5 = black gap overhang, 8 = breathing room
        let leftFree = left < 0 ? CGFloat.infinity : side - left
        let rightFree = right < 0 ? CGFloat.infinity : side - right
        return min(leftFree, rightFree)
    }
}

/// Closed-notch presentation: icon + text on the left wing, detail on the right.
struct NotchActivityView: View {
    let activity: NotchActivity
    let notchWidth: CGFloat
    let height: CGFloat
    /// Free menu bar on each side of the notch (see `MenuBarSpace`).
    var available: CGFloat = .infinity

    private var wanted: CGFloat {
        let longest = max(activity.text.count + 3, activity.detail.count + (activity.progress == nil ? 0 : 3))
        return min(150, max(44, CGFloat(longest) * 6.5 + 12))
    }

    /// Too tight for text on the left: icon on one side, value on the other.
    private var compact: Bool { available < min(wanted, 70) }

    /// Both wings share one width: the content is centred on the screen, so
    /// unequal wings would slide the gap off the physical notch.
    private var wingWidth: CGFloat {
        compact ? max(height - 8, min(available, 52)) : min(wanted, available)
    }

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 5) {
                Image(systemName: activity.icon)
                    .foregroundStyle(activity.tint)
                if !compact {
                    Text(activity.text)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(width: wingWidth, alignment: compact ? .center : .leading)

            Rectangle()
                .fill(.black)
                .frame(width: notchWidth + 10)

            HStack(spacing: 5) {
                // Compact: the ring alone tells the story; without one, only a value
                // short enough to stay readable is worth showing.
                let detail = compact ? (activity.compactDetail ?? activity.detail) : activity.detail
                if !compact || (activity.progress == nil && detail.count <= 7) {
                    Text(detail)
                        .foregroundStyle(activity.tint)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .monospacedDigit()
                        .contentTransition(.numericText())
                }
                if let progress = activity.progress {
                    Circle()
                        .trim(from: 0, to: max(0.02, min(1, progress)))
                        .stroke(activity.tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .background(Circle().stroke(activity.tint.opacity(0.25), lineWidth: 2.5))
                        .rotationEffect(.degrees(-90))
                        .frame(width: 12, height: 12)
                }
            }
            .frame(width: wingWidth, alignment: compact ? .center : .trailing)
        }
        .font(.system(size: 12, weight: .semibold, design: .rounded))
        .frame(height: height, alignment: .center)
        .contentShape(Rectangle())
        .transition(.scale(scale: 0.85, anchor: .top).combined(with: .opacity))
        .conditionalModifier(activity.action != nil) { view in
            view.onTapGesture { activity.action?() }
        }
    }
}

/// Open-notch presentation: hovering opens the notch before a click can land on
/// the closed wings, so an activity's action also gets a button in the header.
struct NotchActivityActionButton: View {
    @ObservedObject private var center = NotchActivityCenter.shared

    /// The header's right side is narrow: while this button shows, the
    /// timer button steps aside (except for a timer's own Stop, so another can be added).
    static var isShowing: Bool {
        NotchActivityCenter.shared.current.map { $0.action != nil && $0.actionLabel != nil && $0.id != "timer" } ?? false
    }

    var body: some View {
        if let activity = center.current, let action = activity.action, let label = activity.actionLabel {
            Button(action: action) {
                HStack(spacing: 4) {
                    Image(systemName: activity.icon)
                    Text(label).lineLimit(1)
                }
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(activity.tint)
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(Capsule().fill(.black))
                .fixedSize()
            }
            .buttonStyle(PlainButtonStyle())
        }
    }
}
