//
//  EventTapManager.swift
//  VietFlowEventTap
//
//  Low-level macOS EventTap keyboard interceptor and injector.
//

import Cocoa
import Carbon
import ApplicationServices
import Combine
import VietFlowEngine
import VietFlowState

public enum EventLoopGuard {
    public static let magicMarker: Int64 = 0x564E4B59 // 'VNKY'
}

public enum ShortcutEventSource: String, Equatable, Sendable {
    case eventTap = "eventTap"
    case localMonitor = "localMonitor"
    case globalMonitor = "globalMonitor"
}

public struct InjectionPacingProfile: Equatable, Sendable {
    public let betweenBackspacesUs: UInt32
    public let afterBackspacesUs: UInt32
    public let betweenCharsUs: UInt32
    public let afterInsertUs: UInt32

    public static let none = InjectionPacingProfile(
        betweenBackspacesUs: 0,
        afterBackspacesUs: 0,
        betweenCharsUs: 0,
        afterInsertUs: 0
    )

    /// Electron / Chromium IDEs (Antigravity IDE, VS Code, Cursor, Windsurf) where xterm.js routes
    /// raw keyDown directly to PTY while synthetic Unicode events flush asynchronously via hidden <textarea>.
    public static let electronIDE = InjectionPacingProfile(
        betweenBackspacesUs: 500,
        afterBackspacesUs: 1_500,
        betweenCharsUs: 600,
        afterInsertUs: 2_000
    )

    /// Remote Desktop viewers (TeamViewer, AnyDesk, RDP, VNC, Parsec) where Backspace/ASCII keycodes
    /// and Unicode text travel on separate remote channels and need brief pacing to preserve order.
    public static let remoteDesktop = InjectionPacingProfile(
        betweenBackspacesUs: 1_500,
        afterBackspacesUs: 4_000,
        betweenCharsUs: 1_500,
        afterInsertUs: 5_000
    )

    public var isActive: Bool {
        betweenBackspacesUs > 0 || afterBackspacesUs > 0 || betweenCharsUs > 0 || afterInsertUs > 0
    }
}

/// Snapshot of the currently focused UI element queried via macOS Accessibility API
/// to accurately identify password fields (`AXSecureTextField`) and preserve protection
/// if the user clicks a "Show Password" eye toggle on the same input field.
public struct FocusedFieldSnapshot: @unchecked Sendable {
    public let isSecureTextField: Bool
    public let isTextField: Bool
    public let pid: pid_t
    public let elementIdentity: AnyObject?
    public let frame: CGRect?

    public init(
        isSecureTextField: Bool,
        isTextField: Bool = true,
        pid: pid_t = 0,
        elementIdentity: AnyObject? = nil,
        frame: CGRect? = nil
    ) {
        self.isSecureTextField = isSecureTextField
        self.isTextField = isTextField
        self.pid = pid
        self.elementIdentity = elementIdentity
        self.frame = frame
    }
}

public final class EventTapManager: @unchecked Sendable {
    public static let shared = EventTapManager(metricsTracker: .shared)
    
    private var machPort: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var watchdogTimer: DispatchSourceTimer?
    private let eventSource: CGEventSource
    
    private var localFlagsMonitor: Any?
    private var globalFlagsMonitor: Any?
    private var localKeyAndMouseMonitor: Any?
    private var globalKeyAndMouseMonitor: Any?
    
    /// Suppresses modifier chord toggling while user is actively recording a custom hotkey in Settings
    public var isRecordingCustomShortcut: Bool = false {
        didSet {
            if isRecordingCustomShortcut {
                stateMachine.reset()
            }
        }
    }
    
    /// Allows unit tests to deterministically simulate an active CGEventTap without TCC privileges
    public var simulateEventTapActiveForTesting: Bool = false

    /// Allows disabling micro-pacing sleeps in tests or diagnostics
    public var isAppAwarePacingEnabled: Bool = true

    /// Allows disabling Chromium/Spotlight AX autocomplete fix in tests or diagnostics
    public var isAutocompleteFixEnabled: Bool = true

    /// Queries the currently focused UI element's selected text length via macOS Accessibility API.
    /// Injectable for deterministic headless unit testing.
    public var focusedSelectionLengthProvider: () -> Int = {
        EventTapManager.queryFocusedSelectedTextLength()
    }

    /// Queries the currently focused UI element via macOS Accessibility API to detect password fields.
    /// Injectable for deterministic headless unit testing.
    public var focusedFieldSnapshotProvider: () -> FocusedFieldSnapshot? = {
        EventTapManager.queryFocusedFieldSnapshot()
    }

    /// True when the currently focused UI element is detected as a password field (including Show-Password latch).
    public private(set) var isFocusedSecureTextField: Bool = false

    private var needsSecureFieldRefresh: Bool = true
    private var latchedSecureElement: AnyObject? = nil
    private var latchedSecurePID: pid_t = 0
    private var latchedSecureFrame: CGRect? = nil
    private var manualAccessibilityEnabledPIDs: Set<pid_t> = []

    /// Returns true for Chromium/Electron apps that require `AXManualAccessibility = true`
    /// once per PID to expose `<input type="password">` (`AXSecureTextField`) via Accessibility.
    public static func isManualAccessibilityApp(_ bundleId: String) -> Bool {
        guard !bundleId.isEmpty else { return false }
        let lower = bundleId.lowercased()
        return lower.hasPrefix("com.google.chrome")
            || lower.hasPrefix("com.brave.browser")
            || lower.hasPrefix("com.microsoft.edgemac")
            || lower == "company.thebrowser.browser"
            || lower.hasPrefix("org.chromium.chromium")
            || lower.hasPrefix("com.vivaldi.vivaldi")
            || lower.hasPrefix("com.operasoftware.opera")
            || lower.hasPrefix("com.google.antigravity")
            || lower.hasPrefix("com.microsoft.vscode")
            || lower == "com.todesktop.230313mzl4w4u92"
            || lower.contains(".cursor")
            || lower.hasPrefix("com.exafunction.windsurf")
            || lower.hasPrefix("com.vscodium")
            || lower == "com.tinyspeck.slackmacgap"
            || lower == "com.hnc.discord"
            || lower.hasPrefix("com.github.electron")
    }

    /// Injectable Accessibility attribute setter for Chromium/Electron tree activation (used by unit tests).
    public var accessibilityAttributeSetter: (_ pid: pid_t, _ attribute: String) -> AXError = { pid, attribute in
        let appElement = AXUIElementCreateApplication(pid)
        return AXUIElementSetAttributeValue(appElement, attribute as CFString, kCFBooleanTrue)
    }

    /// Injectable frontmost application provider for Chromium/Electron Accessibility activation (used by unit tests).
    public var frontmostAppProvider: () -> (bundleId: String, pid: pid_t)? = {
        guard let frontApp = NSWorkspace.shared.frontmostApplication,
              let bundleId = frontApp.bundleIdentifier else {
            return nil
        }
        return (bundleId, frontApp.processIdentifier)
    }

    @discardableResult
    public func enableManualAccessibilityIfNeeded(for bundleId: String) -> Bool {
        guard Self.isManualAccessibilityApp(bundleId),
              let front = frontmostAppProvider(),
              front.bundleId == bundleId else {
            return false
        }
        let pid = front.pid
        guard pid > 0, !manualAccessibilityEnabledPIDs.contains(pid) else { return false }

        // 1. Electron apps support AXManualAccessibility cleanly without VoiceOver side effects.
        let manualStatus = accessibilityAttributeSetter(pid, "AXManualAccessibility")
        if manualStatus == .success {
            recordManualAccessibilityEnabled(pid: pid)
            DiagnosticLogger.shared.info(.accessibility, "Enabled AXManualAccessibility pid=\(pid) app=\(bundleId)")
            return true
        }

        // 2. Vanilla Chromium browsers (Chrome, Brave, Edge, Arc, Vivaldi, Opera) return
        //    kAXErrorAttributeUnsupported (-25205) for AXManualAccessibility and require AXEnhancedUserInterface.
        let enhancedStatus = accessibilityAttributeSetter(pid, "AXEnhancedUserInterface")
        if enhancedStatus == .success {
            recordManualAccessibilityEnabled(pid: pid)
            DiagnosticLogger.shared.info(.accessibility, "Enabled AXEnhancedUserInterface fallback pid=\(pid) app=\(bundleId)")
            return true
        }

        return false
    }

    private func recordManualAccessibilityEnabled(pid: pid_t) {
        if manualAccessibilityEnabledPIDs.count > 64 {
            manualAccessibilityEnabledPIDs.removeAll(keepingCapacity: true)
        }
        manualAccessibilityEnabledPIDs.insert(pid)
    }

    /// Queries the focused UI element's role, subrole (`AXSecureTextField`), PID, and geometry.
    public static func queryFocusedFieldSnapshot() -> FocusedFieldSnapshot? {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedObj = focusedRef else {
            return nil
        }
        let axElement = focusedObj as! AXUIElement

        var pid: pid_t = 0
        AXUIElementGetPid(axElement, &pid)

        var subroleRef: CFTypeRef?
        let subrole: String
        if AXUIElementCopyAttributeValue(axElement, kAXSubroleAttribute as CFString, &subroleRef) == .success,
           let str = subroleRef as? String {
            subrole = str
        } else {
            subrole = ""
        }

        var roleRef: CFTypeRef?
        let role: String
        if AXUIElementCopyAttributeValue(axElement, kAXRoleAttribute as CFString, &roleRef) == .success,
           let str = roleRef as? String {
            role = str
        } else {
            role = ""
        }

        let isSecure = (subrole == (kAXSecureTextFieldSubrole as String))
        let isTextField = isSecure
            || role == (kAXTextFieldRole as String)
            || role == (kAXComboBoxRole as String)
            || role == (kAXTextAreaRole as String)

        var frame: CGRect? = nil
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axElement, kAXPositionAttribute as CFString, &posRef) == .success,
           AXUIElementCopyAttributeValue(axElement, kAXSizeAttribute as CFString, &sizeRef) == .success,
           let posVal = posRef, let sizeVal = sizeRef,
           CFGetTypeID(posVal) == AXValueGetTypeID(),
           CFGetTypeID(sizeVal) == AXValueGetTypeID() {
            var pt = CGPoint.zero
            var sz = CGSize.zero
            if AXValueGetValue(posVal as! AXValue, .cgPoint, &pt),
               AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz) {
                frame = CGRect(origin: pt, size: sz)
            }
        }

        return FocusedFieldSnapshot(
            isSecureTextField: isSecure,
            isTextField: isTextField,
            pid: pid,
            elementIdentity: focusedObj as AnyObject,
            frame: frame
        )
    }

    private static func framesMatchWithinTolerance(_ a: CGRect?, _ b: CGRect?, tolerance: CGFloat = 3.0) -> Bool {
        guard let a = a, let b = b, a.width > 0, a.height > 0 else { return false }
        return abs(a.origin.x - b.origin.x) <= tolerance
            && abs(a.origin.y - b.origin.y) <= tolerance
            && abs(a.size.width - b.size.width) <= tolerance
            && abs(a.size.height - b.size.height) <= tolerance
    }

    /// Evaluates whether the currently focused UI element is a password field,
    /// maintaining protection if the user clicks a "Show Password" eye icon on the same input.
    public func refreshFocusedSecureFieldState() {
        guard stateManager.autoDisableInPasswordFields else {
            clearSecureFieldLatch()
            return
        }

        _ = enableManualAccessibilityIfNeeded(for: stateManager.activeAppBundleId)

        let previous = isFocusedSecureTextField
        guard let snapshot = focusedFieldSnapshotProvider() else {
            clearSecureFieldLatch()
            if previous {
                DiagnosticLogger.shared.info(.eventTap, "Password field bypass state changed active=false app=\(stateManager.activeAppBundleId)")
            }
            return
        }

        if snapshot.isSecureTextField {
            isFocusedSecureTextField = true
            latchedSecureElement = snapshot.elementIdentity
            latchedSecurePID = snapshot.pid
            latchedSecureFrame = snapshot.frame
        } else if isFocusedSecureTextField {
            // Preserve protection if focus stayed on the exact same input field after toggling "Show Password"
            // (web forms switch <input type="password"> -> type="text" on the same element/frame).
            let sameElement: Bool
            if let currentEl = snapshot.elementIdentity, let latchedEl = latchedSecureElement {
                sameElement = CFEqual(currentEl, latchedEl)
            } else {
                sameElement = false
            }
            let sameFieldGeometry = snapshot.isTextField
                && snapshot.pid != 0
                && snapshot.pid == latchedSecurePID
                && Self.framesMatchWithinTolerance(snapshot.frame, latchedSecureFrame)

            if sameElement || sameFieldGeometry {
                isFocusedSecureTextField = true
                if snapshot.elementIdentity != nil {
                    latchedSecureElement = snapshot.elementIdentity
                }
                if snapshot.frame != nil {
                    latchedSecureFrame = snapshot.frame
                }
            } else {
                clearSecureFieldLatch()
            }
        } else {
            clearSecureFieldLatch()
        }

        if isFocusedSecureTextField != previous {
            DiagnosticLogger.shared.info(
                .eventTap,
                "Password field bypass state changed active=\(isFocusedSecureTextField) app=\(stateManager.activeAppBundleId)"
            )
        }
    }

    private func clearSecureFieldLatch() {
        isFocusedSecureTextField = false
        latchedSecureElement = nil
        latchedSecurePID = 0
        latchedSecureFrame = nil
    }

    /// Returns true for Chromium-based browsers and macOS Spotlight where inline autocomplete
    /// highlights a suggested suffix that would otherwise absorb the first synthetic Backspace.
    public static func isAutocompleteFixEligibleApp(_ bundleId: String) -> Bool {
        guard !bundleId.isEmpty else { return false }
        let lower = bundleId.lowercased()
        return lower == "com.apple.spotlight"
            || lower.hasPrefix("com.google.chrome")
            || lower.hasPrefix("com.brave.browser")
            || lower.hasPrefix("com.microsoft.edgemac")
            || lower == "company.thebrowser.browser"
            || lower.hasPrefix("org.chromium.chromium")
            || lower.hasPrefix("com.vivaldi.vivaldi")
            || lower.hasPrefix("com.operasoftware.opera")
    }

    /// Reads AXSelectedTextRange.length of the system-wide focused UI element (returns 0 on any failure).
    public static func queryFocusedSelectedTextLength() -> Int {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedElement = focusedRef else {
            return 0
        }
        var rangeRef: CFTypeRef?
        let axElement = focusedElement as! AXUIElement
        guard AXUIElementCopyAttributeValue(axElement, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let axValueRef = rangeRef,
              CFGetTypeID(axValueRef) == AXValueGetTypeID() else {
            return 0
        }
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(axValueRef as! AXValue, .cfRange, &range) else {
            return 0
        }
        return max(0, range.length)
    }

    /// Resolves the appropriate injection pacing profile for the active application's bundle identifier.
    public static func injectionPacingProfile(for bundleId: String) -> InjectionPacingProfile {
        guard !bundleId.isEmpty else { return .none }
        let lower = bundleId.lowercased()

        // Remote Desktop viewers (separate KeyCode vs Unicode network channels)
        if lower.hasPrefix("com.teamviewer.")
            || lower.contains("anydesk")
            || lower.hasPrefix("com.microsoft.rdc")
            || lower.hasPrefix("com.realvnc.")
            || lower == "com.apple.screensharing"
            || lower.hasPrefix("com.nomachine.")
            || lower.hasPrefix("tv.parsec.")
            || lower.hasPrefix("com.rustdesk.")
            || lower.hasPrefix("com.splashtop.") {
            return .remoteDesktop
        }

        // Electron / Chromium IDEs with xterm.js integrated terminals
        if lower.hasPrefix("com.google.antigravity")
            || lower.hasPrefix("com.microsoft.vscode")
            || lower == "com.todesktop.230313mzl4w4u92"
            || lower.contains(".cursor")
            || lower.hasPrefix("com.exafunction.windsurf")
            || lower.hasPrefix("com.vscodium")
            || lower.hasPrefix("com.github.electron") {
            return .electronIDE
        }

        return .none
    }
    
    /// True when the low-level CGEventTap mach port is created and enabled
    public var isEventTapActive: Bool {
        if simulateEventTapActiveForTesting {
            return true
        }
        guard let port = machPort else { return false }
        return CGEvent.tapIsEnabled(tap: port)
    }
    
    /// True when NSEvent local & global fallback shortcut monitors are installed
    public var areShortcutMonitorsInstalled: Bool {
        return localFlagsMonitor != nil && globalFlagsMonitor != nil
    }
    
    private var currentEventSource: ShortcutEventSource = .eventTap
    private var lastTriggerSource: ShortcutEventSource? = nil
    private var lastTriggerTimestamp: CFAbsoluteTime = 0
    private let crossSourceDeduplicationWindow: CFTimeInterval = 0.040
    private var lastSecureInputActive: Bool = false
    
    public let engine: BambooEngine
    public let stateManager: AppStateManager
    public let stateMachine: ModifierChordStateMachine
    public let hotKeyManager: HotKeyManaging
    public var metricsTracker: UXMetricsTracker?
    
    private var cancellables = Set<AnyCancellable>()
    
    public init(
        engine: BambooEngine = BambooEngine(adaptiveLearner: .shared),
        stateManager: AppStateManager = .shared,
        hotKeyManager: HotKeyManaging = CarbonHotKeyManager.shared,
        metricsTracker: UXMetricsTracker? = nil
    ) {
        self.engine = engine
        self.stateManager = stateManager
        self.hotKeyManager = hotKeyManager
        self.metricsTracker = metricsTracker
        self.stateMachine = ModifierChordStateMachine(shortcut: stateManager.modifierChord)
        
        guard let source = CGEventSource(stateID: .combinedSessionState) else {
            fatalError("VietFlow: Unable to initialize CGEventSource")
        }
        source.userData = EventLoopGuard.magicMarker
        self.eventSource = source
        
        // Link stateManager to engine for synchronous buffer flushes and config sync
        engine.config = stateManager.engineConfig
        stateManager.engine = engine
        
        // Configure shortcut triggers with cross-source deduplication
        stateMachine.onTrigger = { [weak self] in
            self?.handleStateMachineTriggered()
        }
        
        self.hotKeyManager.onTrigger = { [weak self] in
            self?.toggleModeSynchronously()
        }
        
        setupStateObservation()
        updateShortcutConfiguration()
        startShortcutMonitors()
    }
    
    deinit {
        stopShortcutMonitors()
    }
    
    private func handleStateMachineTriggered() {
        let now = CFAbsoluteTimeGetCurrent()
        if let lastSource = lastTriggerSource,
           lastSource != currentEventSource,
           (now - lastTriggerTimestamp) < crossSourceDeduplicationWindow {
            return
        }
        lastTriggerSource = currentEventSource
        lastTriggerTimestamp = now
        toggleModeSynchronously()
    }
    
    private func setupStateObservation() {
        stateManager.$modifierChord
            .sink { [weak self] chord in
                self?.stateMachine.shortcut = chord
            }
            .store(in: &cancellables)
            
        stateManager.$shortcutType
            .sink { [weak self] _ in
                self?.updateShortcutConfiguration()
            }
            .store(in: &cancellables)
            
        stateManager.$customKeyCombo
            .sink { [weak self] _ in
                self?.updateShortcutConfiguration()
            }
            .store(in: &cancellables)
            
        stateManager.$currentInputMethod
            .sink { [weak self] method in
                guard let self = self else { return }
                self.engine.config.inputMethod = method
                self.engine.reset()
            }
            .store(in: &cancellables)
            
        stateManager.$currentTonePlacement
            .sink { [weak self] tone in
                self?.engine.config.tonePlacement = tone
            }
            .store(in: &cancellables)
            
        stateManager.$autoRestoreEnglish
            .sink { [weak self] autoRestore in
                self?.engine.config.autoCorrectEnglish = autoRestore
            }
            .store(in: &cancellables)
            
        stateManager.$escapeByDoubleKey
            .sink { [weak self] escapeDouble in
                self?.engine.config.escapeByDoubleKey = escapeDouble
            }
            .store(in: &cancellables)

        stateManager.$activeAppBundleId
            .sink { [weak self] bundleId in
                guard let self = self else { return }
                self.clearSecureFieldLatch()
                self.needsSecureFieldRefresh = true
                self.enableManualAccessibilityIfNeeded(for: bundleId)
            }
            .store(in: &cancellables)

        stateManager.$autoDisableInPasswordFields
            .sink { [weak self] enabled in
                guard let self = self else { return }
                if !enabled {
                    self.clearSecureFieldLatch()
                } else {
                    self.needsSecureFieldRefresh = true
                }
            }
            .store(in: &cancellables)
    }
    
    public func updateShortcutConfiguration() {
        switch stateManager.shortcutType {
        case .modifierChord:
            hotKeyManager.unregister()
            stateMachine.shortcut = stateManager.modifierChord
            stateMachine.reset()
        case .customKeyCombo:
            stateMachine.reset()
            hotKeyManager.register(
                keyCode: stateManager.customKeyCombo.keyCode,
                modifiers: stateManager.customKeyCombo.carbonModifiers
            )
        }
    }
    
    public func toggleModeSynchronously() {
        let previous = stateManager.currentInputMode
        stateManager.toggleInputMode()
        engine.reset()
        DiagnosticLogger.shared.info(
            .eventTap,
            "Shortcut toggled input mode \(previous.rawValue)->\(stateManager.currentInputMode.rawValue) source=\(currentEventSource.rawValue) app=\(stateManager.activeAppBundleId)"
        )
    }
    
    // MARK: - Unconditional Local & Global NSEvent Monitors
    public func startShortcutMonitors() {
        if localFlagsMonitor == nil {
            localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                guard let self = self else { return event }
                _ = self.processFlagsChanged(
                    ModifierChordStateMachine.cgFlags(from: event.modifierFlags),
                    source: .localMonitor
                )
                return event
            }
        }
        
        if globalFlagsMonitor == nil {
            globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                guard let self = self else { return }
                _ = self.processFlagsChanged(
                    ModifierChordStateMachine.cgFlags(from: event.modifierFlags),
                    source: .globalMonitor
                )
            }
        }
        
        if localKeyAndMouseMonitor == nil {
            localKeyAndMouseMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] event in
                guard let self = self else { return event }
                if !self.isEventTapActive {
                    if event.type == .keyDown {
                        self.stateMachine.handleKeyDown()
                    } else {
                        self.stateMachine.handleMouseDown()
                    }
                }
                return event
            }
        }
        
        if globalKeyAndMouseMonitor == nil {
            globalKeyAndMouseMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] event in
                guard let self = self else { return }
                if !self.isEventTapActive {
                    if event.type == .keyDown {
                        self.stateMachine.handleKeyDown()
                    } else {
                        self.stateMachine.handleMouseDown()
                    }
                }
            }
        }
    }
    
    public func stopShortcutMonitors() {
        if let monitor = localFlagsMonitor {
            NSEvent.removeMonitor(monitor)
            localFlagsMonitor = nil
        }
        if let monitor = globalFlagsMonitor {
            NSEvent.removeMonitor(monitor)
            globalFlagsMonitor = nil
        }
        if let monitor = localKeyAndMouseMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyAndMouseMonitor = nil
        }
        if let monitor = globalKeyAndMouseMonitor {
            NSEvent.removeMonitor(monitor)
            globalKeyAndMouseMonitor = nil
        }
    }
    
    /// Unified, deduplicated entry point for modifier flagsChanged events from EventTap, local monitor, or global monitor.
    @discardableResult
    public func processFlagsChanged(_ flags: CGEventFlags, source: ShortcutEventSource) -> Bool {
        guard !isRecordingCustomShortcut else {
            stateMachine.reset()
            return false
        }
        guard stateManager.shortcutType == .modifierChord else {
            return false
        }
        // When CGEventTap is active, it intercepts all global and local events synchronously;
        // defer NSEvent monitors to prevent duplicate state machine transitions.
        if (source == .localMonitor || source == .globalMonitor) && isEventTapActive {
            return false
        }
        
        let previousSource = currentEventSource
        currentEventSource = source
        defer { currentEventSource = previousSource }
        
        return stateMachine.handleFlagsChanged(flags)
    }
    
    // MARK: - Lifecycle
    public func start() -> Bool {
        startShortcutMonitors()
        updateShortcutConfiguration()
        
        guard AXIsProcessTrusted() else {
            DiagnosticLogger.shared.warning(.eventTap, "EventTap start skipped: Accessibility not trusted")
            return false
        }
        
        if let existingPort = machPort {
            if CFMachPortIsValid(existingPort) {
                if !CGEvent.tapIsEnabled(tap: existingPort) {
                    CGEvent.tapEnable(tap: existingPort, enable: true)
                    engine.reset()
                    stateMachine.reset()
                    DiagnosticLogger.shared.info(.eventTap, "EventTap re-enabled on existing valid machPort")
                }
                return true
            } else {
                DiagnosticLogger.shared.warning(.eventTap, "Existing EventTap machPort invalidated — recreating tap")
                tearDownTapPort()
            }
        }
        
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.otherMouseDown.rawValue)
        
        let selfPointer = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        
        guard let port = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: eventTapCallbackBridge,
            userInfo: selfPointer
        ) else {
            DiagnosticLogger.shared.error(.eventTap, "CGEvent.tapCreate failed despite AXIsProcessTrusted == true")
            return false
        }
        
        self.machPort = port
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        self.runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        
        startWatchdog()
        DiagnosticLogger.shared.info(.eventTap, "EventTap created and enabled successfully")
        return true
    }

    private func tearDownTapPort() {
        if let port = machPort {
            CGEvent.tapEnable(tap: port, enable: false)
            if let source = runLoopSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            }
            CFMachPortInvalidate(port)
        }
        machPort = nil
        runLoopSource = nil
    }
    
    public func stop() {
        watchdogTimer?.cancel()
        watchdogTimer = nil
        
        stopShortcutMonitors()
        hotKeyManager.unregister()
        stateMachine.reset()
        engine.reset()
        
        tearDownTapPort()
        DiagnosticLogger.shared.info(.eventTap, "EventTap stopped")
    }
    
    private func startWatchdog() {
        watchdogTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            guard AXIsProcessTrusted() else { return }
            if let port = self.machPort {
                if !CFMachPortIsValid(port) {
                    DiagnosticLogger.shared.warning(.eventTap, "Watchdog detected invalidated machPort — recreating EventTap")
                    self.engine.reset()
                    self.stateMachine.reset()
                    self.tearDownTapPort()
                    _ = self.start()
                } else if !CGEvent.tapIsEnabled(tap: port) {
                    CGEvent.tapEnable(tap: port, enable: true)
                    self.engine.reset()
                    self.stateMachine.reset()
                    DiagnosticLogger.shared.warning(.eventTap, "Watchdog re-enabled disabled EventTap and reset engine buffer")
                }
            } else {
                DiagnosticLogger.shared.warning(.eventTap, "Watchdog detected nil machPort while trusted — restarting EventTap")
                _ = self.start()
            }
        }
        timer.resume()
        self.watchdogTimer = timer
    }
    
    // MARK: - Event Tap Callback
    public func handleEvent(proxy: CGEventTapProxy? = nil, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // 1. Reactive Timeout & Disablement Handling
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let reason = (type == .tapDisabledByTimeout) ? "timeout" : "userInput"
            metricsTracker?.recordEventTapTimeout(bundleId: stateManager.activeAppBundleId)
            engine.reset()
            stateMachine.reset()
            if let port = machPort {
                if CFMachPortIsValid(port) {
                    CGEvent.tapEnable(tap: port, enable: true)
                    DiagnosticLogger.shared.warning(.eventTap, "EventTap disabled reason=\(reason) — reset engine/stateMachine and re-enabled")
                } else {
                    DiagnosticLogger.shared.error(.eventTap, "EventTap disabled reason=\(reason) with invalid machPort — scheduling recreate")
                    DispatchQueue.main.async { [weak self] in
                        guard let self = self else { return }
                        self.tearDownTapPort()
                        _ = self.start()
                    }
                }
            } else {
                DiagnosticLogger.shared.warning(.eventTap, "EventTap disabled reason=\(reason) with nil machPort — reset engine/stateMachine")
            }
            return nil
        }
        
        // 2. Prevent Infinite Loop: Ignore our own synthetic events
        let userData = event.getIntegerValueField(.eventSourceUserData)
        if userData == EventLoopGuard.magicMarker {
            return Unmanaged.passUnretained(event)
        }
        
        // 3. Secure Input Bypass (Passwords, TouchID, Terminal sudo)
        let isSecureInput = IsSecureEventInputEnabled()
        if isSecureInput != lastSecureInputActive {
            lastSecureInputActive = isSecureInput
            DiagnosticLogger.shared.info(.eventTap, "SecureEventInput state changed active=\(isSecureInput) app=\(stateManager.activeAppBundleId)")
        }
        if isSecureInput {
            if type == .keyDown {
                stateManager.checkInputSourceForKeystroke()
            }
            stateMachine.reset()
            engine.reset()
            return Unmanaged.passUnretained(event)
        }
        
        // 4. Mouse click boundary: caret repositioned, reset buffer & cancel active chord
        if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown {
            stateMachine.handleMouseDown()
            engine.reset()
            needsSecureFieldRefresh = true
            return Unmanaged.passUnretained(event)
        }
        
        // 5. Modifier flags changed (Global V/E Toggle Shortcut Detection)
        if type == .flagsChanged {
            _ = processFlagsChanged(event.flags, source: .eventTap)
            return Unmanaged.passUnretained(event)
        }
        
        // 6. Key Up handling
        if type == .keyUp {
            return Unmanaged.passUnretained(event)
        }
        
        // 7. Key Down processing
        guard type == .keyDown else {
            return Unmanaged.passUnretained(event)
        }
        
        // Cancel any active modifier chord on intervening key down
        stateMachine.handleKeyDown()
        
        // Fast cached input source verification before key interception (avoids per-keystroke TIS syscall)
        stateManager.checkInputSourceForKeystroke()
        
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags
        
        // Check for command shortcuts (Cmd+C, Cmd+V, Cmd+A, etc.), Ctrl combinations, or Option combinations
        if flags.contains(.maskCommand) || flags.contains(.maskControl) || flags.contains(.maskAlternate) {
            engine.reset()
            needsSecureFieldRefresh = true
            return Unmanaged.passUnretained(event)
        }
        
        // Check for navigation / editing boundaries
        switch keyCode {
        case 36, 76: // Return, Enter
            engine.reset()
            needsSecureFieldRefresh = true
            return Unmanaged.passUnretained(event)
        case 48: // Tab
            engine.reset()
            needsSecureFieldRefresh = true
            return Unmanaged.passUnretained(event)
        case 53: // Escape
            engine.reset()
            needsSecureFieldRefresh = true
            return Unmanaged.passUnretained(event)
        case 117: // Forward Delete (Delete ⌦ / Fn + Backspace)
            engine.reset()
            return Unmanaged.passUnretained(event)
        case 123, 124, 125, 126: // Arrow keys
            engine.reset()
            return Unmanaged.passUnretained(event)
        case 115, 116, 119, 121: // Home, PageUp, End, PageDown
            engine.reset()
            return Unmanaged.passUnretained(event)
        case 51: // Backspace (Delete)
            if stateManager.autoDisableInPasswordFields {
                if needsSecureFieldRefresh {
                    refreshFocusedSecureFieldState()
                    needsSecureFieldRefresh = false
                }
                if isFocusedSecureTextField {
                    engine.reset()
                    return Unmanaged.passUnretained(event)
                }
            }
            if stateManager.currentInputMode == .vietnamese && !stateManager.isBlacklistActive {
                metricsTracker?.recordVietnameseBackspace(bundleId: stateManager.activeAppBundleId)
                if let revertDelta = engine.handleBackspaceWithRevertDelta() {
                    applyDelta(revertDelta)
                    return nil
                } else {
                    _ = engine.handleBackspace()
                }
            }
            return Unmanaged.passUnretained(event)
        default:
            break
        }
        
        // If mode is English or active app is blacklisted, pass key through immediately
        guard stateManager.currentInputMode == .vietnamese, !stateManager.isBlacklistActive else {
            return Unmanaged.passUnretained(event)
        }

        // Transparent Password Field Bypass (AXSecureTextField + Show-Password latch):
        // Refreshes lazily ONCE on the first keyDown after focus-boundary events (0 ms on subsequent keys).
        if stateManager.autoDisableInPasswordFields {
            if needsSecureFieldRefresh {
                refreshFocusedSecureFieldState()
                needsSecureFieldRefresh = false
            }
            if isFocusedSecureTextField {
                engine.reset()
                return Unmanaged.passUnretained(event)
            }
        }
        
        // Extract Unicode character from event
        var length = 0
        event.keyboardGetUnicodeString(maxStringLength: 0, actualStringLength: &length, unicodeString: nil)
        guard length > 0 else {
            return Unmanaged.passUnretained(event)
        }
        
        var buffer = [UniChar](repeating: 0, count: length)
        event.keyboardGetUnicodeString(maxStringLength: length, actualStringLength: &length, unicodeString: &buffer)
        let typedString = String(utf16CodeUnits: buffer, count: length)
        
        guard let typedChar = typedString.first, typedString.count == 1 else {
            engine.reset()
            return Unmanaged.passUnretained(event)
        }
        
        // Process through BambooEngine
        metricsTracker?.recordVietnameseKeystroke(bundleId: stateManager.activeAppBundleId)
        let shouldTrace = DiagnosticLogger.shared.isDebugDiagnosticEnabled
        let startTime = shouldTrace ? CFAbsoluteTimeGetCurrent() : 0
        if let delta = engine.processKey(typedChar) {
            if delta.backspaces == 0 && delta.insertText == String(typedChar) {
                if shouldTrace {
                    let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
                    let telemetry = engine.diagnosticTelemetry
                    DiagnosticLogger.shared.logEngineTrace(
                        bundleId: stateManager.activeAppBundleId,
                        bufferLength: telemetry.bufferLength,
                        isBypassed: telemetry.isBypassed,
                        didUndoTone: telemetry.didUndoTone,
                        didUndoDiacritic: telemetry.didUndoDiacritic,
                        deltaBackspaces: 0,
                        deltaInsertLength: 1,
                        elapsedMs: elapsedMs
                    )
                }
                return Unmanaged.passUnretained(event)
            }
            applyDelta(delta)
            if shouldTrace {
                let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
                let telemetry = engine.diagnosticTelemetry
                DiagnosticLogger.shared.logEngineTrace(
                    bundleId: stateManager.activeAppBundleId,
                    bufferLength: telemetry.bufferLength,
                    isBypassed: telemetry.isBypassed,
                    didUndoTone: telemetry.didUndoTone,
                    didUndoDiacritic: telemetry.didUndoDiacritic,
                    deltaBackspaces: delta.backspaces,
                    deltaInsertLength: delta.insertText.count,
                    elapsedMs: elapsedMs
                )
            }
            return nil // Swallow the triggering key!
        }
        
        // No transformation: let the original key down event pass through to client app
        return Unmanaged.passUnretained(event)
    }
    
    // MARK: - Key Injection
    private func applyDelta(_ delta: TextDelta) {
        let injectStart = CFAbsoluteTimeGetCurrent()
        let activeBundle = stateManager.activeAppBundleId
        let pacing: InjectionPacingProfile = isAppAwarePacingEnabled
            ? Self.injectionPacingProfile(for: activeBundle)
            : .none

        // 0. Chromium / Spotlight Inline Autocomplete Protection:
        // Only intervene when focused omnibox/search field has an active highlighted suggestion (selectedLength > 0),
        // clearing the highlighted suggestion via Forward Delete (keyCode 117) before Backspaces run.
        var usedAutocompleteFix = false
        if delta.backspaces > 0
            && isAutocompleteFixEnabled
            && Self.isAutocompleteFixEligibleApp(activeBundle)
            && focusedSelectionLengthProvider() > 0 {
            postVirtualKey(keyCode: 117, unicodeChar: nil)
            usedAutocompleteFix = true
            if pacing.betweenBackspacesUs > 0 {
                usleep(pacing.betweenBackspacesUs)
            }
        }

        // 1. Post Virtual Backspaces
        for i in 0..<delta.backspaces {
            postVirtualKey(keyCode: 51, unicodeChar: nil)
            if pacing.betweenBackspacesUs > 0 && i + 1 < delta.backspaces {
                usleep(pacing.betweenBackspacesUs)
            }
        }

        let precomposedText = delta.insertText.precomposedStringWithCanonicalMapping
        let utf16Chars = Array(precomposedText.utf16)

        if delta.backspaces > 0 && !utf16Chars.isEmpty && pacing.afterBackspacesUs > 0 {
            usleep(pacing.afterBackspacesUs)
        }
        
        // 2. Post Precomposed Unicode Replacement Characters
        for (idx, char) in utf16Chars.enumerated() {
            postVirtualKey(keyCode: 0, unicodeChar: char)
            if pacing.betweenCharsUs > 0 && idx + 1 < utf16Chars.count {
                usleep(pacing.betweenCharsUs)
            }
        }

        if !utf16Chars.isEmpty && pacing.afterInsertUs > 0 {
            usleep(pacing.afterInsertUs)
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - injectStart) * 1000.0
        let expectedPacingMs = Double(
            (delta.backspaces > 1 ? UInt32(delta.backspaces - 1) * pacing.betweenBackspacesUs : 0)
            + (delta.backspaces > 0 && !utf16Chars.isEmpty ? pacing.afterBackspacesUs : 0)
            + (utf16Chars.count > 1 ? UInt32(utf16Chars.count - 1) * pacing.betweenCharsUs : 0)
            + (!utf16Chars.isEmpty ? pacing.afterInsertUs : 0)
        ) / 1000.0
        let isSpike = elapsedMs > max(10.0, expectedPacingMs + 10.0)
        metricsTracker?.recordTransformedDelta(
            bundleId: activeBundle,
            injectionMs: elapsedMs,
            usedPacing: pacing.isActive,
            usedAutocompleteFix: usedAutocompleteFix,
            wasLatencySpike: isSpike
        )
        if isSpike {
            DiagnosticLogger.shared.warning(
                .eventTap,
                String(format: "Injection latency spike dtMs=%.2f bs=%d insLen=%d app=%@", elapsedMs, delta.backspaces, precomposedText.count, activeBundle)
            )
        }
    }
    
    private func postVirtualKey(keyCode: CGKeyCode, unicodeChar: UniChar?) {
        guard let down = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: false) else {
            DiagnosticLogger.shared.error(.eventTap, "CGEvent allocation failed during key injection keyCode=\(keyCode)")
            return
        }
        
        if var char = unicodeChar {
            down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &char)
            up.keyboardSetUnicodeString(stringLength: 1, unicodeString: &char)
        }
        
        down.setIntegerValueField(.eventSourceUserData, value: EventLoopGuard.magicMarker)
        up.setIntegerValueField(.eventSourceUserData, value: EventLoopGuard.magicMarker)
        
        down.flags = []
        up.flags = []
        
        // Post to .cghidEventTap so synthetic backspaces and Unicode keystrokes
        // are reliably delivered on macOS (tapPostEvent on .cghidEventTap drops injected events).
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}

// C-bridge function pointer
private func eventTapCallbackBridge(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let refcon = refcon else {
        return Unmanaged.passUnretained(event)
    }
    let manager = Unmanaged<EventTapManager>.fromOpaque(refcon).takeUnretainedValue()
    return manager.handleEvent(proxy: proxy, type: type, event: event)
}
