//
//  AppDelegate.swift
//  VietFlowApp
//
//  Application delegate managing lifecycle and Accessibility authorization.
//

import AppKit
import ApplicationServices
import UserNotifications
import VietFlowEngine
import VietFlowEventTap
import VietFlowState

public final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private var statusBarController: StatusBarController?
    private var permissionTimer: Timer?
    private var eventTapRetryTimer: Timer?
    private var eventTapRetryCount: Int = 0
    private let maxEventTapRetries: Int = 15
    private var accessibilityObserver: NSObjectProtocol?
    
    public func applicationDidFinishLaunching(_ notification: Notification) {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        DiagnosticLogger.shared.info(.lifecycle, "VietFlow launched version=\(version) build=\(build)")

        // 1. Immediately initialize EventTapManager & shortcut monitors (Local + Global + Carbon)
        // so Ctrl+Shift and custom shortcuts work unconditionally from launch!
        _ = EventTapManager.shared
        EventTapManager.shared.startShortcutMonitors()
        EventTapManager.shared.updateShortcutConfiguration()
        
        // 2. Initialize Menu Bar item
        statusBarController = StatusBarController(stateManager: .shared)
        
        // 3. Observe Accessibility permission changes to start CGEventTap immediately when granted
        accessibilityObserver = NotificationCenter.default.addObserver(
            forName: .vietFlowAccessibilityStatusChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            if AccessibilityService.shared.isAccessibilityTrusted {
                self?.startEventTap()
            }
        }
        
        // 4. Check and request Accessibility permissions (auto-flushing stale ad-hoc TCC cache if needed)
        checkAccessibilityPermissions()
        
        // 5. Wire native macOS notifications (UNUserNotificationCenter)
        if Bundle.main.bundleIdentifier != nil {
            let center = UNUserNotificationCenter.current()
            center.delegate = self
        }
        
        // 6. Initialize auto-updater & background checks
        UpdateManager.shared.checkOnStartupIfNeeded(stateManager: .shared)
        UpdateManager.shared.startPeriodicCheck(stateManager: .shared)
    }
    
    public func applicationWillTerminate(_ notification: Notification) {
        DiagnosticLogger.shared.info(.lifecycle, "VietFlow terminating")
        UpdateManager.shared.stopPeriodicCheck()
        permissionTimer?.invalidate()
        permissionTimer = nil
        eventTapRetryTimer?.invalidate()
        eventTapRetryTimer = nil
        if let observer = accessibilityObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if Bundle.main.bundleIdentifier != nil {
            let center = UNUserNotificationCenter.current()
            center.removeAllPendingNotificationRequests()
            center.removeAllDeliveredNotifications()
        }
        AdaptiveLearningManager.shared.flushSync()
        UXMetricsTracker.shared.flushSync()
        DiagnosticLogger.shared.flushSync()
    }
    
    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false // Background agent remains running in Menu Bar
    }
    
    // MARK: - UNUserNotificationCenterDelegate
    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        if #available(macOS 11.0, *) {
            completionHandler([.banner, .sound])
        } else {
            completionHandler([.alert, .sound])
        }
    }
    
    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let identifier = response.notification.request.identifier
        if identifier.hasPrefix("com.nhanqv.vietflow.update") {
            SettingsWindowController.shared.showSettings(tab: .about)
        }
        completionHandler()
    }
    
    private func checkAccessibilityPermissions() {
        if AccessibilityService.shared.isAccessibilityTrusted {
            startEventTap()
        } else {
            DiagnosticLogger.shared.warning(.accessibility, "Accessibility permission not granted at launch")
            // Flush stale TCC entry off the main thread so startup UI/RunLoop is never blocked
            AccessibilityService.shared.handleStartupTCCResetIfNeededAsync { [weak self] _ in
                guard let self = self else { return }
                // Prompt user with native macOS Accessibility permission dialog
                _ = AccessibilityService.shared.requestAccessibilityPermission()
                
                // Poll every 1.0 second until user grants permission in System Settings
                self.permissionTimer?.invalidate()
                self.permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] timer in
                    AccessibilityService.shared.refresh()
                    if AccessibilityService.shared.isAccessibilityTrusted {
                        timer.invalidate()
                        self?.permissionTimer = nil
                        self?.startEventTap()
                    }
                }
            }
        }
    }
    
    private func startEventTap() {
        let started = EventTapManager.shared.start()
        if started {
            permissionTimer?.invalidate()
            permissionTimer = nil
            eventTapRetryTimer?.invalidate()
            eventTapRetryTimer = nil
            eventTapRetryCount = 0
            AccessibilityService.shared.refresh()
            NSLog("VietFlow: EventTap successfully started.")
            DiagnosticLogger.shared.info(.lifecycle, "EventTap started successfully")
        } else {
            NSLog("VietFlow: EventTap failed to start.")
            DiagnosticLogger.shared.error(.lifecycle, "EventTap failed to start (attempt \(eventTapRetryCount + 1)/\(maxEventTapRetries))")
            scheduleEventTapRetry()
        }
    }

    private func scheduleEventTapRetry() {
        guard eventTapRetryTimer == nil, eventTapRetryCount < maxEventTapRetries else { return }
        eventTapRetryTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] timer in
            guard let self = self else {
                timer.invalidate()
                return
            }
            self.eventTapRetryCount += 1
            if EventTapManager.shared.start() {
                timer.invalidate()
                self.eventTapRetryTimer = nil
                self.eventTapRetryCount = 0
                AccessibilityService.shared.refresh()
                DiagnosticLogger.shared.info(.lifecycle, "EventTap recovered on retry")
            } else if self.eventTapRetryCount >= self.maxEventTapRetries {
                timer.invalidate()
                self.eventTapRetryTimer = nil
                DiagnosticLogger.shared.error(.lifecycle, "EventTap failed to start after \(self.maxEventTapRetries) retries")
            }
        }
    }
}
