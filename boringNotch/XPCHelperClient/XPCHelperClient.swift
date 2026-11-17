import Foundation
import Cocoa
import AsyncXPCConnection

final class XPCHelperClient: NSObject {
    nonisolated static let shared = XPCHelperClient()
    
    private let serviceName = "theboringteam.boringnotch.BoringNotchXPCHelper"
    
    private var remoteService: RemoteXPCService<BoringNotchXPCHelperProtocol>?
    private var connection: NSXPCConnection?
    private var lastKnownAuthorization: Bool?
    private var monitoringTask: Task<Void, Never>?
    private var lunarListener: BoringNotchXPCHelperLunarListener?
    private var hasLunarListener: Bool = false

    // Dedicated connection for the system-notification stream, kept separate from
    // the Lunar/brightness connection so the two callback paths don't collide.
    private var notificationConnection: NSXPCConnection?
    private var notificationRemoteService: RemoteXPCService<BoringNotchXPCHelperProtocol>?
    private var notificationListener: BoringNotchXPCHelperNotificationListener?
    
    deinit {
        connection?.invalidate()
        stopMonitoringAccessibilityAuthorization()
    }
    
    // MARK: - Connection Management (Main Actor Isolated)
    
    @MainActor
    private func ensureRemoteService(needsListener: Bool = false) -> RemoteXPCService<BoringNotchXPCHelperProtocol> {
        if let existing = remoteService, (!needsListener || hasLunarListener) {
            return existing
        }

        if let connection {
            connection.invalidate()
            self.connection = nil
            self.remoteService = nil
        }
        
        let conn = NSXPCConnection(serviceName: serviceName)

        if needsListener, let lunarListener {
            let listenerInterface = makeLunarListenerInterface()
            conn.exportedInterface = listenerInterface
            conn.exportedObject = lunarListener
            hasLunarListener = true
        } else {
            hasLunarListener = false
        }
        
        conn.interruptionHandler = { [weak self] in
            Task { @MainActor in
                self?.connection = nil
                self?.remoteService = nil
                self?.hasLunarListener = false
            }
        }
        
        conn.invalidationHandler = { [weak self] in
            Task { @MainActor in
                self?.connection = nil
                self?.remoteService = nil
                self?.hasLunarListener = false
            }
        }
        
        conn.resume()
        
        let service = RemoteXPCService<BoringNotchXPCHelperProtocol>(
            connection: conn,
            remoteInterface: BoringNotchXPCHelperProtocol.self
        )
        
        connection = conn
        remoteService = service
        return service
    }
    
    @MainActor
    private func getRemoteService() -> RemoteXPCService<BoringNotchXPCHelperProtocol>? {
        remoteService
    }

    private func makeLunarListenerInterface() -> NSXPCInterface {
        let interface = NSXPCInterface(with: (any BoringNotchXPCHelperLunarListener).self)
        interface.setClasses(
            NSSet(array: [BNLunarBrightnessEvent.self]) as! Set<AnyHashable>,
            for: #selector(BoringNotchXPCHelperLunarListener.lunarEventDidUpdate(_:)),
            argumentIndex: 0,
            ofReply: false
        )
        return interface
    }
    
    @MainActor
    private func notifyAuthorizationChange(_ granted: Bool) {
        guard lastKnownAuthorization != granted else { return }
        lastKnownAuthorization = granted
        NotificationCenter.default.post(
            name: .accessibilityAuthorizationChanged,
            object: nil,
            userInfo: ["granted": granted]
        )
    }

    // MARK: - Monitoring
    nonisolated func startMonitoringAccessibilityAuthorization(every interval: TimeInterval = 3.0) {
        // Ensure only one monitor exists
        stopMonitoringAccessibilityAuthorization()
        monitoringTask = Task.detached { [weak self] in
            guard let self = self else { return }
            while !Task.isCancelled {
                // Call the helper method periodically which will notify on change
                _ = await self.isAccessibilityAuthorized()
                do {
                    try await Task.sleep(for: .seconds(interval))
                } catch { break }
            }
        }
    }

    nonisolated func stopMonitoringAccessibilityAuthorization() {
        monitoringTask?.cancel()
        monitoringTask = nil
    }

    // Expose whether the client is actively monitoring (useful for tests/debug)
    var isMonitoring: Bool {
        return monitoringTask != nil
    }
    
    // MARK: - Accessibility
    
    nonisolated func requestAccessibilityAuthorization() {
        Task {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            try? await service.withService { service in
                service.requestAccessibilityAuthorization()
            }
        }
    }
    
    nonisolated func isAccessibilityAuthorized() async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            let result: Bool = try await service.withContinuation { service, continuation in
                service.isAccessibilityAuthorized { authorized in
                    continuation.resume(returning: authorized)
                }
            }
            await MainActor.run {
                notifyAuthorizationChange(result)
            }
            return result
        } catch {
            return false
        }
    }
    
    nonisolated func ensureAccessibilityAuthorization(promptIfNeeded: Bool) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            let result: Bool = try await service.withContinuation { service, continuation in
                service.ensureAccessibilityAuthorization(promptIfNeeded) { authorized in
                    continuation.resume(returning: authorized)
                }
            }
            await MainActor.run {
                notifyAuthorizationChange(result)
            }
            return result
        } catch {
            return false
        }
    }
    
    // MARK: - Keyboard Brightness
    
    nonisolated func isKeyboardBrightnessAvailable() async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.isKeyboardBrightnessAvailable { available in
                    continuation.resume(returning: available)
                }
            }
        } catch {
            return false
        }
    }
    
    nonisolated func currentKeyboardBrightness() async -> Float? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            let result: NSNumber? = try await service.withContinuation { service, continuation in
                service.currentKeyboardBrightness { value in
                    continuation.resume(returning: value)
                }
            }
            return result?.floatValue
        } catch {
            return nil
        }
    }
    
    nonisolated func setKeyboardBrightness(_ value: Float) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.setKeyboardBrightness(value) { success in
                    continuation.resume(returning: success)
                }
            }
        } catch {
            return false
        }
    }
    
    // MARK: - Screen Brightness
    
    nonisolated func isScreenBrightnessAvailable() async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.isScreenBrightnessAvailable { available in
                    continuation.resume(returning: available)
                }
            }
        } catch {
            return false
        }
    }
    
    nonisolated func currentScreenBrightness() async -> Float? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            let result: NSNumber? = try await service.withContinuation { service, continuation in
                service.currentScreenBrightness { value in
                    continuation.resume(returning: value)
                }
            }
            return result?.floatValue
        } catch {
            return nil
        }
    }

    nonisolated func displayIDForBrightness() async -> CGDirectDisplayID? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            let result: NSNumber? = try await service.withContinuation { service, continuation in
                service.displayIDForBrightness(with: { value in
                    continuation.resume(returning: value)
                })
            }
            guard let num = result else { return nil }
            return CGDirectDisplayID(num.uint32Value)
        } catch {
            return nil
        }
    }
    
    nonisolated func setScreenBrightness(_ value: Float) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.setScreenBrightness(value) { success in
                    continuation.resume(returning: success)
                }
            }
        } catch {
            return false
        }
    }
    nonisolated func adjustScreenBrightness(by value: Float) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.adjustScreenBrightness(by: value) { success in
                    continuation.resume(returning: success)
                }
            }
        } catch {
            return false
        }
    }

    // MARK: - Lunar Events

    nonisolated func isLunarAvailable() async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.isLunarAvailable { available in
                    continuation.resume(returning: available)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func startLunarEventStream(listener: BoringNotchXPCHelperLunarListener) async -> Bool {
        await MainActor.run {
            lunarListener = listener
        }
        do {
            let service = await MainActor.run {
                ensureRemoteService(needsListener: true)
            }
            return try await service.withContinuation { service, continuation in
                service.startLunarEventStream { started in
                    continuation.resume(returning: started)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func stopLunarEventStream() async {
        do {
            let service = await MainActor.run {
                ensureRemoteService(needsListener: true)
            }
            try await service.withService { service in
                service.stopLunarEventStream()
            }
        } catch {
            return
        }
    }

    nonisolated func setLunarOSDHidden(_ hide: Bool) async -> Bool {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.setLunarOSDHidden(hide) { ok in
                    continuation.resume(returning: ok)
                }
            }
        } catch {
            return false
        }
    }

    /// nil on success, else a message to show the user.
    nonisolated func installAgentHooks(port: Int) async -> String? {
        do {
            let service = await MainActor.run {
                ensureRemoteService()
            }
            return try await service.withContinuation { service, continuation in
                service.installAgentHooks(port: port) { message in
                    continuation.resume(returning: message)
                }
            }
        } catch {
            return "Couldn't reach the Boring Notch helper: \(error.localizedDescription)"
        }
    }

    // MARK: - Notch activities

    nonisolated func bluetoothDevices() async -> Data? {
        let service = await MainActor.run { ensureRemoteService() }
        return try? await service.withContinuation { service, continuation in
            service.bluetoothDevices { continuation.resume(returning: $0) }
        }
    }

    nonisolated func setScreenshotThumbnailHidden(_ hidden: Bool) async {
        let service = await MainActor.run { ensureRemoteService() }
        let _: Void? = try? await service.withContinuation { service, continuation in
            service.setScreenshotThumbnailHidden(hidden) { continuation.resume() }
        }
    }

    /// At quit an async call never leaves: its main-actor hop waits behind the exit.
    /// So this blocks (at most a second) until the helper has put the thumbnail back.
    /// shortcut: a crash still leaves it off until the next launch hides it again anyway.
    @MainActor
    func restoreScreenshotThumbnailBeforeQuit() {
        _ = ensureRemoteService()
        guard let proxy = connection?.remoteObjectProxy as? BoringNotchXPCHelperProtocol else { return }
        let done = DispatchSemaphore(value: 0)
        proxy.setScreenshotThumbnailHidden(false) { done.signal() } // replies on the XPC queue, not main
        _ = done.wait(timeout: .now() + 1)
    }

    nonisolated func newScreenshots() async -> [String: Data] {
        let service = await MainActor.run { ensureRemoteService() }
        return (try? await service.withContinuation { service, continuation in
            service.newScreenshots { continuation.resume(returning: $0) }
        }) ?? [:]
    }

    /// (-1, -1) when unknown.
    nonisolated func menuBarOccupancy(frontPID: Int32, pids: [NSNumber]) async -> (left: Double, right: Double) {
        let service = await MainActor.run { ensureRemoteService() }
        return (try? await service.withContinuation { service, continuation in
            service.menuBarOccupancy(frontPID: frontPID, pids: pids) { continuation.resume(returning: (left: $0, right: $1)) }
        }) ?? (-1, -1)
    }

    // MARK: - System Notification Stream

    private func makeNotificationListenerInterface() -> NSXPCInterface {
        let interface = NSXPCInterface(with: (any BoringNotchXPCHelperNotificationListener).self)
        interface.setClasses(
            NSSet(array: [BNNotificationEvent.self]) as! Set<AnyHashable>,
            for: #selector(BoringNotchXPCHelperNotificationListener.notificationDidPost(_:)),
            argumentIndex: 0,
            ofReply: false
        )
        return interface
    }

    @MainActor
    private func ensureNotificationService() -> RemoteXPCService<BoringNotchXPCHelperProtocol>? {
        if let existing = notificationRemoteService { return existing }
        guard let notificationListener else { return nil }

        let conn = NSXPCConnection(serviceName: serviceName)
        let listenerInterface = makeNotificationListenerInterface()
        conn.exportedInterface = listenerInterface
        conn.exportedObject = notificationListener

        conn.interruptionHandler = { [weak self] in
            Task { @MainActor in
                // The helper died and took the stream with it: say so, so the stream restarts.
                self?.notificationListener?.notificationStreamDidStop("helper restarted")
                self?.notificationConnection = nil
                self?.notificationRemoteService = nil
            }
        }
        conn.invalidationHandler = { [weak self] in
            Task { @MainActor in
                self?.notificationConnection = nil
                self?.notificationRemoteService = nil
            }
        }

        conn.resume()

        let service = RemoteXPCService<BoringNotchXPCHelperProtocol>(
            connection: conn,
            remoteInterface: BoringNotchXPCHelperProtocol.self
        )
        notificationConnection = conn
        notificationRemoteService = service
        return service
    }

    nonisolated func startNotificationStream(listener: BoringNotchXPCHelperNotificationListener) async -> Bool {
        await MainActor.run {
            notificationListener = listener
        }
        do {
            guard let service = await MainActor.run(body: { ensureNotificationService() }) else {
                return false
            }
            return try await service.withContinuation { service, continuation in
                service.startNotificationStream { started in
                    continuation.resume(returning: started)
                }
            }
        } catch {
            return false
        }
    }

    nonisolated func setNotificationBannersHidden(_ hidden: Bool) async {
        guard let service = await MainActor.run(body: { notificationRemoteService }) else { return }
        try? await service.withService { $0.setNotificationBannersHidden(hidden) }
    }

    nonisolated func stopNotificationStream() async {
        do {
            guard let service = await MainActor.run(body: { notificationRemoteService }) else { return }
            try await service.withService { service in
                service.stopNotificationStream()
            }
        } catch {
            return
        }
        await MainActor.run {
            notificationConnection?.invalidate()
            notificationConnection = nil
            notificationRemoteService = nil
        }
    }

}

