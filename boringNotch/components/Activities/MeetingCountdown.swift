//
//  MeetingCountdown.swift
//  boringNotch
//
//  "Standup · 8m" on the closed notch before an event, a Join button, a webcam
//  peek a minute before, and the time left while the meeting runs.
//

import AppKit
import Defaults
import EventKit
import SwiftUI

@MainActor
final class MeetingCountdown {
    static let shared = MeetingCountdown()

    private let service = CalendarService()
    private(set) var todaysEvents: [EventModel] = []
    private var timer: Timer?
    private var lastReload = Date.distantPast
    private var peeked: Set<String> = []
    private let activityID = "meeting"
    private let leadTime: TimeInterval = 10 * 60

    private init() {}

    func start() {
        guard timer == nil else { return }
        NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.lastReload = .distantPast }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        }
        Task { await tick() }
    }

    /// Timed events (not reminders, birthdays or declined ones) for the rest of today.
    func reload() async {
        lastReload = Date()
        if EKEventStore.authorizationStatus(for: .event) != .fullAccess {
            guard (try? await service.requestAccess(to: .event)) == true else { return }
        }
        let now = Date()
        // Only the calendars ticked in Settings → Calendar.
        var ids = await service.calendars().filter { !$0.isReminder }.map(\.id)
        if case .selected(let chosen) = Defaults[.calendarSelectionState] { ids = ids.filter(chosen.contains) }
        let dayStart = Calendar.current.startOfDay(for: now)
        todaysEvents = await service.events(from: dayStart, to: dayStart.addingTimeInterval(86_400), calendars: ids)
            .filter { $0.type.isEvent && !$0.isAllDay && $0.attendance != .declined }
            .sorted { $0.start < $1.start }
    }

    private func tick() async {
        guard Defaults[.meetingCountdown] else {
            NotchActivityCenter.shared.remove(activityID)
            return
        }
        if Date().timeIntervalSince(lastReload) > 300 { await reload() }

        let now = Date()
        let upcoming = todaysEvents.first { $0.start > now && $0.start.timeIntervalSince(now) <= leadTime }
        // Only real meetings get an "in progress" readout; a 3-hour "Focus"
        // block would otherwise squat on the notch all afternoon.
        let running = todaysEvents.last {
            $0.start <= now && $0.end > now && ($0.isMeeting || Self.joinURL(for: $0) != nil)
        }

        if let event = upcoming {
            let seconds = event.start.timeIntervalSince(now)
            let join = Self.joinURL(for: event)
            NotchActivityCenter.shared.post(NotchActivity(
                id: activityID,
                icon: join == nil ? "calendar" : "video.fill",
                tint: seconds <= 60 ? .orange : .blue,
                text: event.title,
                detail: "\(max(1, Int(ceil(seconds / 60))))m",
                progress: seconds / leadTime,
                priority: 1,
                actionLabel: join == nil ? "Open" : "Join",
                action: { NSWorkspace.shared.open(join ?? event.calendarAppURL() ?? URL(string: "ical://")!) }
            ))
            // Only before a call: the camera coming on ahead of a dentist appointment is just alarming.
            if seconds <= 60, Defaults[.meetingWebcamPeek], event.isMeeting || join != nil, peeked.insert(event.id).inserted {
                NotificationCenter.default.post(name: .peekWebcam, object: nil)
            }
        } else if let event = running {
            let left = event.end.timeIntervalSince(now)
            let next = todaysEvents.first { $0.start >= event.end && $0.start.timeIntervalSince(event.end) <= 15 * 60 }
            let join = Self.joinURL(for: event)
            NotchActivityCenter.shared.post(NotchActivity(
                id: activityID,
                icon: "video.fill",
                tint: left <= 5 * 60 ? .orange : .green,
                text: next.map { "Next: \($0.title)" } ?? event.title,
                detail: "\(Int(ceil(left / 60)))m left",
                progress: left / max(60, event.end.timeIntervalSince(event.start)),
                priority: 1,
                actionLabel: join == nil ? nil : "Join",
                action: join.map { url in { NSWorkspace.shared.open(url) } }
            ))
        } else if let over = todaysEvents.last(where: { $0.end <= now && now.timeIntervalSince($0.end) < 30 * 60 && $0.isMeeting }),
                  OnAirMonitor.shared.isOnAir {
            // The calendar says it ended, but the mic/camera is still live.
            NotchActivityCenter.shared.post(NotchActivity(
                id: activityID, icon: "video.fill", tint: .orange, text: over.title,
                detail: "+\(Int(now.timeIntervalSince(over.end) / 60))m over", priority: 1
            ))
        } else {
            NotchActivityCenter.shared.remove(activityID)
        }
    }

    /// First video-call link in the event's URL, location or notes.
    static func joinURL(for event: EventModel) -> URL? {
        joinURL(in: [event.url?.absoluteString, event.location, event.notes].compactMap { $0 }.joined(separator: " "))
    }

    static func joinURL(in text: String) -> URL? {
        let pattern = #"https?://[^\s<>"']*(zoom\.us/(j|my|w)/|meet\.google\.com/|teams\.microsoft\.com/l/meetup-join|teams\.live\.com/meet|webex\.com/|whereby\.com/|facetime\.apple\.com/join)[^\s<>"']*"#
        guard let range = text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else { return nil }
        return URL(string: text[range].trimmingCharacters(in: CharacterSet(charactersIn: ".,;)")))
    }
}

extension Notification.Name {
    static let peekWebcam = Notification.Name("com.boringNotch.peekWebcam")
}
