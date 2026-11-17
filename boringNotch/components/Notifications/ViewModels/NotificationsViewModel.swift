//
//  NotificationsViewModel.swift
//  boringNotch
//

import AppKit
import Combine
import Defaults
import Foundation
import SwiftUI

@MainActor
final class NotificationsViewModel: ObservableObject {
    static let shared = NotificationsViewModel()

    @Published private(set) var notifications: [NotchNotification] = []
    @Published private(set) var streamRunning = false
    /// Transiently true right after a notification arrives, to drive the closed-notch peek.
    @Published private(set) var showLiveActivity = false
    /// The notification currently being presented as an in-notch banner (nil = none).
    @Published private(set) var presentingBanner: NotchNotification? {
        didSet { if presentingBanner == nil { bannerGlow = nil } }
    }
    /// The presenting banner's app colour: the notch glows in it while the banner is up.
    @Published private(set) var bannerGlow: Color?

    private let maxNotifications = 40
    private let liveActivityDuration: TimeInterval = 5
    private var listener: NotificationEventListener?
    private var liveActivityTask: Task<Void, Never>?
    private var bannerTask: Task<Void, Never>?

    var latest: NotchNotification? { notifications.first }
    var hasNotifications: Bool { !notifications.isEmpty }

    private var hideBannersObserver: AnyCancellable?

    private init() {
        hideBannersObserver = Defaults.publisher(keys: .hideSystemNotificationBanners, .notificationBannerInNotch, options: [])
            .sink { [weak self] in self?.syncHiddenBanners() }
    }

    /// macOS banners are only hidden while the notch really presents them itself.
    private func syncHiddenBanners() {
        let hidden = Defaults[.hideSystemNotificationBanners] && Defaults[.notificationBannerInNotch]
        Task { await XPCHelperClient.shared.setNotificationBannersHidden(hidden) }
    }

    func startStreamIfNeeded() {
        guard Defaults[.enableNotificationsNotch] else {
            stopStream()
            return
        }
        guard listener == nil else { return }
        let listener = NotificationEventListener(viewModel: self)
        self.listener = listener
        Task {
            let started = await XPCHelperClient.shared.startNotificationStream(listener: listener)
            await MainActor.run {
                self.streamRunning = started
                if started { self.syncHiddenBanners() }
                if !started {
                    // Reset so a later retry can re-establish the stream.
                    self.listener = nil
                }
            }
        }
    }

    func stopStream() {
        guard listener != nil else {
            streamRunning = false
            return
        }
        listener = nil
        streamRunning = false
        Task {
            await XPCHelperClient.shared.stopNotificationStream()
        }
    }

    func clear() {
        notifications.removeAll()
    }

    func dismiss(_ id: UUID) {
        notifications.removeAll { $0.id == id }
    }

    /// Brings the notification's app forward. Best effort: matched by display name,
    /// so it does nothing for apps it can't find (e.g. iPhone-forwarded ones).
    func openSourceApp(of notification: NotchNotification) {
        let workspace = NSWorkspace.shared
        if let app = workspace.runningApplications.first(where: { $0.localizedName == notification.appName }) {
            app.activate()
        } else if !notification.appName.isEmpty, let path = workspace.fullPath(forApplication: notification.appName) {
            workspace.openApplication(at: URL(fileURLWithPath: path), configuration: .init())
        }
    }

    // MARK: - Ingestion (called from the XPC listener, hopped to main)

    fileprivate func ingest(_ event: BNNotificationEvent) {
        let notification = NotchNotification(
            appName: event.appName,
            title: event.title,
            subtitle: event.subtitle,
            body: event.body,
            postedAt: event.postedAt
        )
        notifications.insert(notification, at: 0)
        if notifications.count > maxNotifications {
            notifications = Array(notifications.prefix(maxNotifications))
        }

        ActivitySources.offerVerificationCode(from: notification)

        // Preferred presentation: briefly open the notch to show a banner.
        if Defaults[.notificationBannerInNotch] {
            presentBanner(notification)
        } else if Defaults[.notificationLiveActivity] {
            // Fallback: a compact peek on the closed notch.
            showLiveActivity = true
            liveActivityTask?.cancel()
            liveActivityTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(self?.liveActivityDuration ?? 5))
                guard !Task.isCancelled else { return }
                await MainActor.run { self?.showLiveActivity = false }
            }
        }
    }

    /// The notch's open/close animation runs ~0.4s; hold the banner past the close
    /// so the collapse shows the banner, not the underlying tab, then clear it.
    private let bannerCloseSettle: TimeInterval = 0.55

    private func presentBanner(_ notification: NotchNotification) {
        bannerGlow = nil // never inherit the previous banner's colour
        withAnimation(.smooth) { presentingBanner = notification }
        notification.appIcon?.averageColor { [weak self] color in
            Task { @MainActor in
                guard let self, self.presentingBanner?.id == notification.id, let color else { return }
                withAnimation(.smooth) { self.bannerGlow = Self.vivid(color) }
            }
        }
        NotificationCenter.default.post(name: .presentNotificationBanner, object: nil)
        bannerTask?.cancel()
        let duration = max(2.0, Defaults[.notificationBannerDuration]) + bannerCloseSettle
        bannerTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.presentingBanner = nil }
        }
    }

    /// An icon's average is muddy: keep its hue, push it bright. Grey icons glow white.
    private static func vivid(_ color: NSColor) -> Color {
        guard let rgb = color.usingColorSpace(.sRGB), rgb.saturationComponent > 0.12 else { return .white }
        return Color(hue: rgb.hueComponent, saturation: max(rgb.saturationComponent, 0.65), brightness: max(rgb.brightnessComponent, 0.9))
    }

    /// Dismiss the presenting banner immediately (e.g. user interaction).
    func dismissBanner() {
        bannerTask?.cancel()
        presentingBanner = nil
    }

    fileprivate func handleStreamStopped(_ reason: String?) {
        streamRunning = false
        listener = nil
        // shortcut: a helper that crashes on every start is retried every 2 s; add a backoff if that ever happens.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.startStreamIfNeeded()
        }
    }
}

/// Bridge object exported over XPC; forwards helper callbacks to the view model.
@objc final class NotificationEventListener: NSObject, BoringNotchXPCHelperNotificationListener {
    weak var viewModel: NotificationsViewModel?

    init(viewModel: NotificationsViewModel) {
        self.viewModel = viewModel
        super.init()
    }

    func notificationDidPost(_ event: BNNotificationEvent) {
        Task { @MainActor [weak self] in
            self?.viewModel?.ingest(event)
        }
    }

    func notificationStreamDidStop(_ reason: String?) {
        Task { @MainActor [weak self] in
            self?.viewModel?.handleStreamStopped(reason)
        }
    }
}
