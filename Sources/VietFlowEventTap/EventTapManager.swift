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

public final class EventTapManager: @unchecked Sendable {
    public static let shared = EventTapManager()
    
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
    
    private var cancellables = Set<AnyCancellable>()
    
    public init(
        engine: BambooEngine = BambooEngine(adaptiveLearner: .shared),
        stateManager: AppStateManager = .shared,
        hotKeyManager: HotKeyManaging = CarbonHotKeyManager.shared
    ) {
        self.engine = engine
        self.stateManager = stateManager
        self.hotKeyManager = hotKeyManager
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
            return Unmanaged.passUnretained(event)
        }
        
        // Check for navigation / editing boundaries
        switch keyCode {
        case 36, 76: // Return, Enter
            engine.reset()
            return Unmanaged.passUnretained(event)
        case 48: // Tab
            engine.reset()
            return Unmanaged.passUnretained(event)
        case 53: // Escape
            engine.reset()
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
            if stateManager.currentInputMode == .vietnamese && !stateManager.isBlacklistActive {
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
        // 1. Post Virtual Backspaces
        for _ in 0..<delta.backspaces {
            postVirtualKey(keyCode: 51, unicodeChar: nil)
        }
        
        // 2. Post Precomposed Unicode Replacement Characters
        let precomposedText = delta.insertText.precomposedStringWithCanonicalMapping
        for char in precomposedText.utf16 {
            postVirtualKey(keyCode: 0, unicodeChar: char)
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - injectStart) * 1000.0
        if elapsedMs > 10.0 {
            DiagnosticLogger.shared.warning(
                .eventTap,
                String(format: "Injection latency spike dtMs=%.2f bs=%d insLen=%d app=%@", elapsedMs, delta.backspaces, precomposedText.count, stateManager.activeAppBundleId)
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
