//
//  StateManager.swift
//  VietFlowState
//
//  Manages application settings, per-app input mode tracking,
//  blacklist atomic bypass, and keyboard shortcuts.
//

import Foundation
import Combine
import AppKit
import CoreGraphics
import ServiceManagement
import os
import VietFlowEngine

public enum InputMode: String, CaseIterable, Codable, Sendable {
    case vietnamese = "V"
    case english = "E"
    
    public var title: String {
        switch self {
        case .vietnamese: return "Tiếng Việt"
        case .english: return "English"
        }
    }
}

public enum ModifierChordShortcut: String, CaseIterable, Codable, Sendable {
    case controlShift = "controlShift"
    case commandShift = "commandShift"
    case optionShift = "optionShift"
    case option = "option"
    
    public var title: String {
        switch self {
        case .controlShift: return "Control + Shift"
        case .commandShift: return "Command + Shift"
        case .optionShift: return "Option + Shift"
        case .option: return "Option (Phím Alt)"
        }
    }
    
    public var displayTitle: String { title }
    
    public var targetMask: CGEventFlags {
        switch self {
        case .controlShift: return [.maskControl, .maskShift]
        case .commandShift: return [.maskCommand, .maskShift]
        case .optionShift: return [.maskAlternate, .maskShift]
        case .option: return [.maskAlternate]
        }
    }
    
    public init?(rawValue: String) {
        switch rawValue.lowercased().replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "+", with: "") {
        case "controlshift", "ctrlshift":
            self = .controlShift
        case "commandshift", "cmdshift":
            self = .commandShift
        case "optionshift", "altshift":
            self = .optionShift
        case "option", "alt", "option(phímalt)":
            self = .option
        default:
            return nil
        }
    }
}

public typealias ToggleShortcut = ModifierChordShortcut

public enum ShortcutType: String, CaseIterable, Codable, Sendable {
    case modifierChord = "modifierChord"
    case customKeyCombo = "customKeyCombo"
}

public struct CustomKeyCombo: Codable, Equatable, Sendable {
    public var keyCode: UInt32
    public var carbonModifiers: UInt32
    public var displayString: String
    
    public init(keyCode: UInt32 = 49, carbonModifiers: UInt32 = 4096, displayString: String = "⌃Space") {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
        self.displayString = displayString
    }
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var inputMode: InputMode
    public var inputMethod: InputMethod
    public var tonePlacement: TonePlacementStyle
    public var autoRestoreEnglish: Bool
    public var escapeByDoubleKey: Bool
    public var autoSwitchOnForeignInputSource: Bool
    public var shortcutType: ShortcutType
    public var modifierChord: ModifierChordShortcut
    public var customKeyCombo: CustomKeyCombo
    public var launchAtLogin: Bool
    public var perAppInputMode: Bool
    public var blacklistedBundleIdentifiers: [String]
    public var automaticallyCheckForUpdates: Bool
    public var lastUpdateCheckDate: Date?
    public var adaptiveLearningEnabled: Bool
    public var diagnosticDebugLoggingEnabled: Bool
    public var autoDisableInPasswordFields: Bool
    
    public static let `default` = AppSettings()
    
    public init(
        inputMode: InputMode = .vietnamese,
        inputMethod: InputMethod = .telex,
        tonePlacement: TonePlacementStyle = .modern,
        autoRestoreEnglish: Bool = true,
        escapeByDoubleKey: Bool = true,
        autoSwitchOnForeignInputSource: Bool = true,
        shortcutType: ShortcutType = .modifierChord,
        modifierChord: ModifierChordShortcut = .controlShift,
        customKeyCombo: CustomKeyCombo = CustomKeyCombo(),
        launchAtLogin: Bool = false,
        perAppInputMode: Bool = true,
        blacklistedBundleIdentifiers: [String] = [],
        automaticallyCheckForUpdates: Bool = true,
        lastUpdateCheckDate: Date? = nil,
        adaptiveLearningEnabled: Bool = true,
        diagnosticDebugLoggingEnabled: Bool = false,
        autoDisableInPasswordFields: Bool = true
    ) {
        self.inputMode = inputMode
        self.inputMethod = inputMethod
        self.tonePlacement = tonePlacement
        self.autoRestoreEnglish = autoRestoreEnglish
        self.escapeByDoubleKey = escapeByDoubleKey
        self.autoSwitchOnForeignInputSource = autoSwitchOnForeignInputSource
        self.shortcutType = shortcutType
        self.modifierChord = modifierChord
        self.customKeyCombo = customKeyCombo
        self.launchAtLogin = launchAtLogin
        self.perAppInputMode = perAppInputMode
        self.blacklistedBundleIdentifiers = blacklistedBundleIdentifiers
        self.automaticallyCheckForUpdates = automaticallyCheckForUpdates
        self.lastUpdateCheckDate = lastUpdateCheckDate
        self.adaptiveLearningEnabled = adaptiveLearningEnabled
        self.diagnosticDebugLoggingEnabled = diagnosticDebugLoggingEnabled
        self.autoDisableInPasswordFields = autoDisableInPasswordFields
    }
    
    public mutating func resetToDefaults() {
        self = AppSettings()
    }
    
    private enum CodingKeys: String, CodingKey {
        case inputMode
        case inputMethod
        case tonePlacement
        case autoRestoreEnglish
        case escapeByDoubleKey
        case autoSwitchOnForeignInputSource
        case shortcutType
        case modifierChord
        case customKeyCombo
        case launchAtLogin
        case perAppInputMode
        case blacklistedBundleIdentifiers
        case automaticallyCheckForUpdates
        case lastUpdateCheckDate
        case adaptiveLearningEnabled
        case diagnosticDebugLoggingEnabled
        case autoDisableInPasswordFields
    }
    
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.inputMode = try container.decodeIfPresent(InputMode.self, forKey: .inputMode) ?? .vietnamese
        self.inputMethod = try container.decodeIfPresent(InputMethod.self, forKey: .inputMethod) ?? .telex
        self.tonePlacement = try container.decodeIfPresent(TonePlacementStyle.self, forKey: .tonePlacement) ?? .modern
        self.autoRestoreEnglish = try container.decodeIfPresent(Bool.self, forKey: .autoRestoreEnglish) ?? true
        self.escapeByDoubleKey = try container.decodeIfPresent(Bool.self, forKey: .escapeByDoubleKey) ?? true
        self.autoSwitchOnForeignInputSource = try container.decodeIfPresent(Bool.self, forKey: .autoSwitchOnForeignInputSource) ?? true
        self.shortcutType = try container.decodeIfPresent(ShortcutType.self, forKey: .shortcutType) ?? .modifierChord
        self.modifierChord = try container.decodeIfPresent(ModifierChordShortcut.self, forKey: .modifierChord) ?? .controlShift
        self.customKeyCombo = try container.decodeIfPresent(CustomKeyCombo.self, forKey: .customKeyCombo) ?? CustomKeyCombo()
        self.launchAtLogin = try container.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? false
        self.perAppInputMode = try container.decodeIfPresent(Bool.self, forKey: .perAppInputMode) ?? true
        self.blacklistedBundleIdentifiers = try container.decodeIfPresent([String].self, forKey: .blacklistedBundleIdentifiers) ?? []
        self.automaticallyCheckForUpdates = try container.decodeIfPresent(Bool.self, forKey: .automaticallyCheckForUpdates) ?? true
        self.lastUpdateCheckDate = try container.decodeIfPresent(Date.self, forKey: .lastUpdateCheckDate)
        self.adaptiveLearningEnabled = try container.decodeIfPresent(Bool.self, forKey: .adaptiveLearningEnabled) ?? true
        self.diagnosticDebugLoggingEnabled = try container.decodeIfPresent(Bool.self, forKey: .diagnosticDebugLoggingEnabled) ?? false
        self.autoDisableInPasswordFields = try container.decodeIfPresent(Bool.self, forKey: .autoDisableInPasswordFields) ?? true
    }
}

public final class AppStateManager: ObservableObject, @unchecked Sendable {
    public static let shared = AppStateManager()
    
    // MARK: - Published Properties
    @Published public var settings: AppSettings = AppSettings()
    
    @Published public var currentInputMode: InputMode = .vietnamese {
        didSet {
            if !isSuspendedByForeignIME {
                settings.inputMode = currentInputMode
                savedPreForeignMode = currentInputMode
                saveCurrentModeForActiveApp()
                saveSettings()
                if isVietFlowUIActive && !inputSourceManager.isCurrentSourceForeign {
                    perAppModes.removeAll()
                }
            }
            engine?.reset()
            NotificationCenter.default.post(name: .vietFlowInputModeChanged, object: currentInputMode)
        }
    }
    
    @Published public var autoSwitchOnForeignInputSource: Bool = true {
        didSet {
            guard oldValue != autoSwitchOnForeignInputSource else { return }
            settings.autoSwitchOnForeignInputSource = autoSwitchOnForeignInputSource
            saveSettings()
            if !autoSwitchOnForeignInputSource {
                rememberedForeignSourceID = nil
                programmaticTargetLatinSourceID = nil
                programmaticTargetForeignSourceID = nil
                isLatinSwitchPending = false
                isForeignSwitchPending = false
                isLateForeignNotificationGuarded = false
                if isSuspendedByForeignIME {
                    isSuspendedByForeignIME = false
                    currentInputMode = savedPreForeignMode
                }
            } else {
                checkInputSourceSynchronously()
            }
        }
    }
    
    @Published public var currentInputMethod: InputMethod = .telex {
        didSet {
            settings.inputMethod = currentInputMethod
            saveSettings()
            engineConfig.inputMethod = currentInputMethod
            syncEngineConfig()
        }
    }
    
    @Published public var currentTonePlacement: TonePlacementStyle = .modern {
        didSet {
            settings.tonePlacement = currentTonePlacement
            saveSettings()
            engineConfig.tonePlacement = currentTonePlacement
            syncEngineConfig()
        }
    }
    
    @Published public var autoRestoreEnglish: Bool = true {
        didSet {
            settings.autoRestoreEnglish = autoRestoreEnglish
            saveSettings()
            engineConfig.autoCorrectEnglish = autoRestoreEnglish
            syncEngineConfig()
        }
    }
    
    @Published public var escapeByDoubleKey: Bool = true {
        didSet {
            settings.escapeByDoubleKey = escapeByDoubleKey
            saveSettings()
            engineConfig.escapeByDoubleKey = escapeByDoubleKey
            syncEngineConfig()
        }
    }
    
    @Published public var shortcutType: ShortcutType = .modifierChord {
        didSet {
            settings.shortcutType = shortcutType
            saveSettings()
        }
    }
    
    @Published public var modifierChord: ModifierChordShortcut = .controlShift {
        didSet {
            settings.modifierChord = modifierChord
            if toggleShortcut != modifierChord {
                toggleShortcut = modifierChord
            }
            saveSettings()
        }
    }
    
    @Published public var customKeyCombo: CustomKeyCombo = CustomKeyCombo() {
        didSet {
            settings.customKeyCombo = customKeyCombo
            saveSettings()
        }
    }
    
    @Published public var toggleShortcut: ModifierChordShortcut = .controlShift {
        didSet {
            if modifierChord != toggleShortcut {
                modifierChord = toggleShortcut
            }
            saveSettings()
        }
    }
    
    @Published public var launchAtLogin: Bool = false {
        didSet {
            settings.launchAtLogin = launchAtLogin
            setLaunchAtLogin(launchAtLogin)
            saveSettings()
        }
    }
    
    @Published public var perAppInputMode: Bool = true {
        didSet {
            settings.perAppInputMode = perAppInputMode
            if perAppInputMode && !activeAppBundleId.isEmpty {
                perAppModes[activeAppBundleId] = currentInputMode
            }
            saveSettings()
        }
    }
    
    @Published public var blacklistedBundleIdentifiers: [String] = [] {
        didSet {
            settings.blacklistedBundleIdentifiers = blacklistedBundleIdentifiers
            updateBlacklistCache()
            saveSettings()
        }
    }
    
    @Published public var automaticallyCheckForUpdates: Bool = true {
        didSet {
            settings.automaticallyCheckForUpdates = automaticallyCheckForUpdates
            saveSettings()
        }
    }
    
    @Published public var lastUpdateCheckDate: Date? = nil {
        didSet {
            settings.lastUpdateCheckDate = lastUpdateCheckDate
            saveSettings()
        }
    }

    @Published public var adaptiveLearningEnabled: Bool = true {
        didSet {
            settings.adaptiveLearningEnabled = adaptiveLearningEnabled
            saveSettings()
            AdaptiveLearningManager.shared.isEnabled = adaptiveLearningEnabled
        }
    }

    @Published public var autoDisableInPasswordFields: Bool = true {
        didSet {
            settings.autoDisableInPasswordFields = autoDisableInPasswordFields
            saveSettings()
        }
    }

    public static let defaultDiagnosticDebugAutoDisableSeconds: TimeInterval = 15 * 60
    public var diagnosticDebugAutoDisableSeconds: TimeInterval = AppStateManager.defaultDiagnosticDebugAutoDisableSeconds
    private var diagnosticDebugAutoDisableWorkItem: DispatchWorkItem? = nil

    @Published public var diagnosticDebugLoggingEnabled: Bool = false {
        didSet {
            settings.diagnosticDebugLoggingEnabled = diagnosticDebugLoggingEnabled
            DiagnosticLogger.shared.isDebugDiagnosticEnabled = diagnosticDebugLoggingEnabled
            saveSettings()
            if diagnosticDebugLoggingEnabled {
                scheduleDiagnosticDebugAutoDisable()
            } else {
                diagnosticDebugAutoDisableWorkItem?.cancel()
                diagnosticDebugAutoDisableWorkItem = nil
            }
            if oldValue != diagnosticDebugLoggingEnabled {
                DiagnosticLogger.shared.info(.lifecycle, "Debug diagnostic logging set enabled=\(diagnosticDebugLoggingEnabled)")
            }
        }
    }

    private func scheduleDiagnosticDebugAutoDisable() {
        diagnosticDebugAutoDisableWorkItem?.cancel()
        let delay = diagnosticDebugAutoDisableSeconds
        guard delay > 0 else { return }
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self, self.diagnosticDebugLoggingEnabled else { return }
            self.diagnosticDebugAutoDisableWorkItem = nil
            self.diagnosticDebugLoggingEnabled = false
            DiagnosticLogger.shared.info(.lifecycle, "Auto-disabled debug diagnostic logging after \(Int(delay))s timeout")
        }
        diagnosticDebugAutoDisableWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    @Published public var adaptiveLoggedPatternsCount: Int = 0
    @Published public var adaptiveActiveRulesCount: Int = 0
    @Published public var adaptivePendingRulesCount: Int = 0
    @Published public var adaptivePendingRules: [LearnedRule] = []
    @Published public var adaptiveActiveRules: [LearnedRule] = []

    public func refreshAdaptiveLearningCounts() {
        adaptiveLoggedPatternsCount = AdaptiveLearningManager.shared.loggedPatternsCount
        adaptiveActiveRulesCount = AdaptiveLearningManager.shared.activeRulesCount
        adaptivePendingRulesCount = AdaptiveLearningManager.shared.pendingRulesCount
        adaptivePendingRules = AdaptiveLearningManager.shared.pendingRules
        adaptiveActiveRules = AdaptiveLearningManager.shared.activeRules
    }

    public func approveAdaptiveRule(id: String) {
        AdaptiveLearningManager.shared.approveRule(id: id)
        refreshAdaptiveLearningCounts()
    }

    public func rejectAdaptiveRule(id: String) {
        AdaptiveLearningManager.shared.rejectRule(id: id)
        refreshAdaptiveLearningCounts()
    }

    public func setAdaptiveRuleEnabled(id: String, enabled: Bool) {
        AdaptiveLearningManager.shared.setRuleEnabled(id: id, enabled: enabled)
        refreshAdaptiveLearningCounts()
    }

    public func deleteAdaptiveRule(id: String) {
        AdaptiveLearningManager.shared.deleteRule(id: id)
        refreshAdaptiveLearningCounts()
    }

    public var diagnosticLogDirectoryOpener: ((URL) -> Void)? = nil

    public func openDiagnosticLogDirectory() {
        DiagnosticLogger.shared.ensureLogDirectoryExists()
        DiagnosticLogger.shared.flushSync()
        let dirURL = DiagnosticLogger.shared.logDirectoryURL
        if let customOpener = diagnosticLogDirectoryOpener {
            customOpener(dirURL)
            return
        }
        NSWorkspace.shared.open(dirURL)
    }

    private static let spellCheckCacheLock = OSAllocatedUnfairLock<[String: Bool]>(initialState: [:])

    /// Installs macOS NSSpellChecker English dictionary validation into AdaptiveLearningManager
    /// so valid English words (e.g. "all", "cash", "plan") are never recorded as personal typos.
    public static func installSystemEnglishDictionaryValidator() {
        AdaptiveLearningManager.systemEnglishWordValidator = { word in
            let lower = word.lowercased()
            if let cached = spellCheckCacheLock.withLock({ $0[lower] }) {
                return cached
            }
            guard Thread.isMainThread else {
                return false
            }
            let range = NSSpellChecker.shared.checkSpelling(
                of: lower,
                startingAt: 0,
                language: "en",
                wrap: false,
                inSpellDocumentWithTag: 0,
                wordCount: nil
            )
            let isValid = (range.location == NSNotFound)
            spellCheckCacheLock.withLock { cache in
                if cache.count > 4096 {
                    cache.removeAll(keepingCapacity: true)
                }
                cache[lower] = isValid
            }
            return isValid
        }
    }

    public static let textEditBundleIdentifier = "com.apple.TextEdit"
    public static var textEditApplicationURL: URL {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: textEditBundleIdentifier)
            ?? URL(fileURLWithPath: "/System/Applications/TextEdit.app")
    }

    public var logFileOpener: ((URL, URL) -> Void)? = nil

    public func openTypingErrorLog() {
        let fileURL = AdaptiveLearningManager.shared.fileURL
        AdaptiveLearningManager.shared.flushSync()
        let textEditURL = Self.textEditApplicationURL

        if let customOpener = logFileOpener {
            customOpener(fileURL, textEditURL)
            return
        }

        if FileManager.default.fileExists(atPath: textEditURL.path) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.open([fileURL], withApplicationAt: textEditURL, configuration: config) { _, error in
                if error != nil {
                    DispatchQueue.main.async {
                        if !NSWorkspace.shared.open(fileURL) {
                            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                        }
                    }
                }
            }
        } else if !NSWorkspace.shared.open(fileURL) {
            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
        }
    }

    public func clearAdaptiveLearningData() {
        AdaptiveLearningManager.shared.clearData()
        refreshAdaptiveLearningCounts()
    }
    
    @Published public var activeAppBundleId: String = ""
    @Published public var activeAppName: String = ""
    
    // MARK: - Engine Linkage
    public weak var engine: BambooEngine? {
        didSet {
            syncEngineConfig()
            if engine?.adaptiveLearner == nil {
                engine?.adaptiveLearner = .shared
            }
        }
    }
    public var onToggleInputMode: (() -> Void)?
    
    // MARK: - High-Performance In-Memory Caches for EventTap
    public private(set) var isBlacklistActive: Bool = false
    public var engineConfig: EngineConfig = EngineConfig() {
        didSet {
            engine?.config = engineConfig
        }
    }
    
    // MARK: - Input Source Tracking
    public var inputSourceManager: InputSourceManaging {
        didSet {
            setupInputSourceObservation()
            checkInitialInputSource()
        }
    }
    @Published public private(set) var isSuspendedByForeignIME: Bool = false
    public private(set) var savedPreForeignMode: InputMode = .vietnamese
    public private(set) var rememberedForeignSourceID: String? = nil
    public private(set) var lastHandledInputSourceID: String = ""
    private var programmaticTargetLatinSourceID: String? = nil
    private var programmaticTargetForeignSourceID: String? = nil
    private var isLatinSwitchPending: Bool = false
    private var isForeignSwitchPending: Bool = false
    public private(set) var isLateForeignNotificationGuarded: Bool = false
    private var isProgrammaticSwitch: Bool = false
    
    public func dismissLateForeignGuard() {
        isLateForeignNotificationGuarded = false
    }
    
    private let userDefaults = UserDefaults.standard
    private var perAppModes: [String: InputMode] = [:]
    private var isVietFlowUIActive: Bool = false
    private var workspaceObserver: NSObjectProtocol?
    
    public init(inputSourceManager: InputSourceManaging = SystemInputSourceManager.shared) {
        Self.installSystemEnglishDictionaryValidator()
        self.inputSourceManager = inputSourceManager
        loadSettings()
        setupInputSourceObservation()
        setupWorkspaceObserver()
        updateBlacklistCache()
        checkInitialApp()
        checkInitialInputSource()
    }
    
    deinit {
        if let observer = workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }
    
    // MARK: - Input Source Observation & Auto-Suspend
    private func setupInputSourceObservation() {
        inputSourceManager.onInputSourceChanged = { [weak self] newSourceID, isForeign in
            self?.handleInputSourceChanged(newSourceID: newSourceID, isForeign: isForeign)
        }
    }
    
    private func checkInitialInputSource() {
        let (sourceID, isForeign) = inputSourceManager.refreshCurrentInputSource()
        lastHandledInputSourceID = sourceID
        handleInputSourceChanged(newSourceID: sourceID, isForeign: isForeign)
    }
    
    /// Fast hot-path input source check for EventTap keyDown: uses cached input source
    /// to avoid per-keystroke Carbon TIS syscalls while staying responsive to notifications and polls.
    public func checkInputSourceForKeystroke() {
        guard autoSwitchOnForeignInputSource else { return }
        let current = inputSourceManager.refreshCurrentInputSourceIfNeeded()
        applyPolledInputSource(current)
    }

    public func checkInputSourceSynchronously() {
        guard autoSwitchOnForeignInputSource else { return }
        let current = inputSourceManager.refreshCurrentInputSource()
        applyPolledInputSource(current)
    }

    private func applyPolledInputSource(_ current: (sourceID: String, isForeign: Bool)) {
        guard !current.sourceID.isEmpty else { return }
        
        // If we are waiting for a programmatic Latin switch, ignore stale foreign source
        if isLatinSwitchPending && current.isForeign {
            return
        }
        // If we are waiting for a programmatic Foreign switch, ignore stale Latin source
        if isForeignSwitchPending && !current.isForeign {
            return
        }
        
        if !isLatinSwitchPending {
            isLateForeignNotificationGuarded = false
        }
        
        guard current.sourceID != lastHandledInputSourceID else { return }
        handleInputSourceChanged(newSourceID: current.sourceID, isForeign: current.isForeign)
    }
    
    public func handleInputSourceChanged(newSourceID: String, isForeign: Bool) {
        guard autoSwitchOnForeignInputSource else { return }
        
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.handleInputSourceChanged(newSourceID: newSourceID, isForeign: isForeign)
            }
            return
        }
        
        guard !newSourceID.isEmpty else { return }
        
        if isForeign {
            // If in Vietnamese mode with a remembered foreign source, ignore a stale/late
            // notification for that remembered foreign source immediately following programmatic toggle.
            if currentInputMode == .vietnamese, let remembered = rememberedForeignSourceID, newSourceID == remembered {
                if isLatinSwitchPending || isLateForeignNotificationGuarded {
                    isLateForeignNotificationGuarded = false
                    return
                }
            }
            
            // Foreign source confirmed, clear foreign pending and late guard flags
            isForeignSwitchPending = false
            isLateForeignNotificationGuarded = false
            programmaticTargetForeignSourceID = nil
            
            // If user manually switched to different foreign layout outside toggle, clear remembered foreign
            if !isProgrammaticSwitch {
                if let remembered = rememberedForeignSourceID, newSourceID != remembered {
                    rememberedForeignSourceID = nil
                    programmaticTargetLatinSourceID = nil
                }
                isLatinSwitchPending = false
            }
            
            lastHandledInputSourceID = newSourceID
            
            // Auto-Suspend on Foreign IME (ABC -> Japanese)
            if !isSuspendedByForeignIME {
                savedPreForeignMode = perAppInputMode ? (perAppModes[activeAppBundleId] ?? currentInputMode) : currentInputMode
                isSuspendedByForeignIME = true
            }
            engine?.reset()
            if currentInputMode != .english {
                currentInputMode = .english
            }
        } else {
            // Auto-Restore on Returning to Latin Layout (Japanese -> ABC)
            
            // If waiting for programmatic Foreign switch (toggle OFF to Japanese), ignore delayed Latin notifications
            if isForeignSwitchPending {
                return
            }
            
            let isTargetArrivingDuringPendingSwitch = isLatinSwitchPending
            isLatinSwitchPending = false
            if isTargetArrivingDuringPendingSwitch {
                programmaticTargetLatinSourceID = newSourceID
            }
            
            let isSameLayout = (newSourceID == lastHandledInputSourceID)
            let isProgrammaticTarget = (programmaticTargetLatinSourceID != nil && newSourceID == programmaticTargetLatinSourceID)
            let isManualDifferentLatin = !isProgrammaticSwitch && !isSuspendedByForeignIME && !isSameLayout && !isProgrammaticTarget
            
            if isManualDifferentLatin {
                rememberedForeignSourceID = nil
                programmaticTargetLatinSourceID = nil
            }
            
            lastHandledInputSourceID = newSourceID
            
            if isSuspendedByForeignIME {
                isSuspendedByForeignIME = false
                if !isProgrammaticTarget {
                    rememberedForeignSourceID = nil
                    programmaticTargetLatinSourceID = nil
                }
                engine?.reset()
                let targetMode = perAppInputMode ? (perAppModes[activeAppBundleId] ?? savedPreForeignMode) : savedPreForeignMode
                if currentInputMode != targetMode {
                    currentInputMode = targetMode
                }
            }
        }
    }
    
    // MARK: - Engine Config Synchronization
    public func syncEngineConfig() {
        let updated = EngineConfig(
            inputMethod: currentInputMethod,
            tonePlacement: currentTonePlacement,
            autoCorrectEnglish: autoRestoreEnglish,
            escapeByDoubleKey: escapeByDoubleKey
        )
        engineConfig = updated
        engine?.config = updated
        engine?.reset()
    }
    
    // MARK: - Toggle Input Mode
    public func toggleInputMode() {
        if autoSwitchOnForeignInputSource {
            _ = inputSourceManager.refreshCurrentInputSource()
        }
        if autoSwitchOnForeignInputSource && inputSourceManager.isCurrentSourceForeign {
            // R3 Extension: Remember active foreign IME ID and switch to Vietnamese
            let activeID = inputSourceManager.currentInputSourceID
            rememberedForeignSourceID = !activeID.isEmpty ? activeID : "com.apple.inputmethod.Kotoeri.Japanese"
            programmaticTargetForeignSourceID = nil
            isForeignSwitchPending = false
            isLatinSwitchPending = true
            isLateForeignNotificationGuarded = true
            
            let expectedLatinID = "com.apple.keylayout.ABC"
            programmaticTargetLatinSourceID = expectedLatinID
            lastHandledInputSourceID = expectedLatinID
            
            isProgrammaticSwitch = true
            isSuspendedByForeignIME = false
            savedPreForeignMode = .vietnamese
            currentInputMode = .vietnamese
            saveCurrentModeForActiveApp()
            saveSettings()
            engine?.reset()
            
            let selected = inputSourceManager.selectLatinInputSource()
            isProgrammaticSwitch = false
            
            if !selected {
                rememberedForeignSourceID = nil
                programmaticTargetLatinSourceID = nil
                isLatinSwitchPending = false
                isLateForeignNotificationGuarded = false
                isSuspendedByForeignIME = true
                currentInputMode = .english
                saveCurrentModeForActiveApp()
                saveSettings()
                return
            }
            
            let actualLatinID = inputSourceManager.currentInputSourceID
            let finalLatinID: String
            if !actualLatinID.isEmpty && !InputSourceClassifier.isForeignInputSource(sourceID: actualLatinID, sourceType: inputSourceManager.currentInputSourceType) {
                finalLatinID = actualLatinID
                programmaticTargetLatinSourceID = finalLatinID
                lastHandledInputSourceID = finalLatinID
            }
            
            onToggleInputMode?()
            return
        }
        
        // R3 Extension: Restore remembered foreign IME when toggling OFF Vietnamese
        if autoSwitchOnForeignInputSource && currentInputMode == .vietnamese,
           let foreignID = rememberedForeignSourceID, !foreignID.isEmpty {
            let targetForeign = foreignID
            rememberedForeignSourceID = nil
            programmaticTargetLatinSourceID = nil
            programmaticTargetForeignSourceID = targetForeign
            lastHandledInputSourceID = targetForeign
            isLatinSwitchPending = false
            isForeignSwitchPending = true
            isLateForeignNotificationGuarded = false
            isProgrammaticSwitch = true
            let success = inputSourceManager.selectInputSource(byID: targetForeign)
            isProgrammaticSwitch = false
            
            if success {
                isSuspendedByForeignIME = true
                savedPreForeignMode = .vietnamese
                currentInputMode = .english
                saveCurrentModeForActiveApp()
                engine?.reset()
                onToggleInputMode?()
                return
            } else {
                isForeignSwitchPending = false
                programmaticTargetForeignSourceID = nil
                lastHandledInputSourceID = inputSourceManager.currentInputSourceID
                currentInputMode = .english
                engine?.reset()
                onToggleInputMode?()
                return
            }
        }
        
        let newMode: InputMode = (currentInputMode == .vietnamese) ? .english : .vietnamese
        currentInputMode = newMode
        engine?.reset()
        onToggleInputMode?()
    }
    
    // MARK: - Blacklist Fast Path
    public func isApplicationBlacklisted(bundleId: String) -> Bool {
        return blacklistedBundleIdentifiers.contains(bundleId)
    }
    
    public func addBlacklistApp(bundleId: String) {
        if !blacklistedBundleIdentifiers.contains(bundleId) {
            blacklistedBundleIdentifiers.append(bundleId)
        }
    }
    
    public func removeBlacklistApp(bundleId: String) {
        blacklistedBundleIdentifiers.removeAll { $0 == bundleId }
    }
    
    private func updateBlacklistCache() {
        isBlacklistActive = isApplicationBlacklisted(bundleId: activeAppBundleId)
    }
    
    // MARK: - Workspace Tracking
    private func setupWorkspaceObserver() {
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self = self,
                  let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let bundleId = app.bundleIdentifier else { return }
            
            self.handleActiveAppChanged(bundleId: bundleId, appName: app.localizedName ?? bundleId)
        }
    }
    
    private func checkInitialApp() {
        if let frontApp = NSWorkspace.shared.frontmostApplication,
           let bundleId = frontApp.bundleIdentifier {
            handleActiveAppChanged(bundleId: bundleId, appName: frontApp.localizedName ?? bundleId)
        }
    }
    
    public func handleActiveAppChanged(bundleId: String, appName: String = "") {
        // Ignore VietFlow's own bundle ID so opening VietFlow Settings or clicking the Menu Bar
        // never overwrites the user's active target app or causes mode reversion upon closing Settings.
        if bundleId == "com.nhanqv.VietFlow" || bundleId == Bundle.main.bundleIdentifier {
            isVietFlowUIActive = true
            return
        }
        
        isVietFlowUIActive = false
        self.activeAppBundleId = bundleId
        self.activeAppName = appName.isEmpty ? bundleId : appName
        self.isBlacklistActive = isApplicationBlacklisted(bundleId: bundleId)
        self.checkInputSourceSynchronously()
        self.engine?.reset()
        
        let isStaleForeignDuringVietnamese = (isLatinSwitchPending || isLateForeignNotificationGuarded) && (currentInputMode == .vietnamese && rememberedForeignSourceID != nil && inputSourceManager.currentInputSourceID == rememberedForeignSourceID)
        let isForeignEffective = isForeignSwitchPending || (inputSourceManager.isCurrentSourceForeign && !isStaleForeignDuringVietnamese && !isLatinSwitchPending)
        
        if autoSwitchOnForeignInputSource && isForeignEffective {
            // System is currently using a foreign IME (e.g. Japanese)
            isSuspendedByForeignIME = true
            if perAppInputMode {
                if let savedMode = perAppModes[bundleId] {
                    savedPreForeignMode = savedMode
                } else {
                    perAppModes[bundleId] = savedPreForeignMode
                }
            }
            if currentInputMode != .english {
                currentInputMode = .english
            }
        } else {
            // System is in a Latin layout (e.g. ABC)
            isSuspendedByForeignIME = false
            if perAppInputMode {
                if let savedMode = perAppModes[bundleId] {
                    if self.currentInputMode != savedMode {
                        self.currentInputMode = savedMode
                        DiagnosticLogger.shared.info(.lifecycle, "Per-app mode restored app=\(bundleId) mode=\(savedMode.rawValue)")
                    }
                    savedPreForeignMode = savedMode
                } else {
                    perAppModes[bundleId] = self.currentInputMode
                    savedPreForeignMode = self.currentInputMode
                }
            } else {
                if currentInputMode != savedPreForeignMode {
                    currentInputMode = savedPreForeignMode
                }
            }
        }
    }
    
    private func saveCurrentModeForActiveApp() {
        guard perAppInputMode, !activeAppBundleId.isEmpty, !isSuspendedByForeignIME else { return }
        perAppModes[activeAppBundleId] = currentInputMode
    }
    
    // MARK: - Launch At Login
    private func setLaunchAtLogin(_ enable: Bool) {
        if #available(macOS 13.0, *) {
            do {
                if enable {
                    if SMAppService.mainApp.status != .enabled {
                        try SMAppService.mainApp.register()
                    }
                } else {
                    if SMAppService.mainApp.status == .enabled {
                        try SMAppService.mainApp.unregister()
                    }
                }
            } catch {
                NSLog("VietFlow: Failed to configure launch at login: \(error.localizedDescription)")
                DiagnosticLogger.shared.error(.lifecycle, "Failed to configure launch at login: \(error.localizedDescription)")
            }
        }
    }
    
    // MARK: - Persistence
    public func saveSettings() {
        userDefaults.set(currentInputMode.rawValue, forKey: "currentInputMode")
        userDefaults.set(currentInputMethod.rawValue, forKey: "currentInputMethod")
        userDefaults.set(currentTonePlacement.rawValue, forKey: "currentTonePlacement")
        userDefaults.set(autoRestoreEnglish, forKey: "autoRestoreEnglish")
        userDefaults.set(escapeByDoubleKey, forKey: "escapeByDoubleKey")
        userDefaults.set(autoSwitchOnForeignInputSource, forKey: "autoSwitchOnForeignInputSource")
        userDefaults.set(shortcutType.rawValue, forKey: "shortcutType")
        userDefaults.set(modifierChord.rawValue, forKey: "modifierChord")
        userDefaults.set(toggleShortcut.rawValue, forKey: "toggleShortcut")
        userDefaults.set(perAppInputMode, forKey: "perAppInputMode")
        userDefaults.set(blacklistedBundleIdentifiers, forKey: "blacklistedBundleIdentifiers")
        userDefaults.set(automaticallyCheckForUpdates, forKey: "automaticallyCheckForUpdates")
        userDefaults.set(lastUpdateCheckDate, forKey: "lastUpdateCheckDate")
        userDefaults.set(adaptiveLearningEnabled, forKey: "adaptiveLearningEnabled")
        userDefaults.set(diagnosticDebugLoggingEnabled, forKey: "diagnosticDebugLoggingEnabled")
        userDefaults.set(autoDisableInPasswordFields, forKey: "autoDisableInPasswordFields")
        
        userDefaults.set(customKeyCombo.keyCode, forKey: "customKeyComboKeyCode")
        userDefaults.set(customKeyCombo.carbonModifiers, forKey: "customKeyComboModifiers")
        userDefaults.set(customKeyCombo.displayString, forKey: "customKeyComboDisplay")
        
        if let encoded = try? JSONEncoder().encode(settings) {
            userDefaults.set(encoded, forKey: "appSettingsData")
        }
    }
    
    public func loadSettings() {
        if let data = userDefaults.data(forKey: "appSettingsData"),
           let loaded = try? JSONDecoder().decode(AppSettings.self, from: data) {
            self.settings = loaded
            self.currentInputMode = loaded.inputMode
            self.currentInputMethod = loaded.inputMethod
            self.currentTonePlacement = loaded.tonePlacement
            self.autoRestoreEnglish = loaded.autoRestoreEnglish
            self.escapeByDoubleKey = loaded.escapeByDoubleKey
            self.autoSwitchOnForeignInputSource = loaded.autoSwitchOnForeignInputSource
            self.shortcutType = loaded.shortcutType
            self.modifierChord = loaded.modifierChord
            self.customKeyCombo = loaded.customKeyCombo
            self.toggleShortcut = loaded.modifierChord
            self.launchAtLogin = loaded.launchAtLogin
            self.perAppInputMode = loaded.perAppInputMode
            self.blacklistedBundleIdentifiers = loaded.blacklistedBundleIdentifiers
            self.automaticallyCheckForUpdates = loaded.automaticallyCheckForUpdates
            self.lastUpdateCheckDate = loaded.lastUpdateCheckDate
            self.adaptiveLearningEnabled = loaded.adaptiveLearningEnabled
            self.diagnosticDebugLoggingEnabled = loaded.diagnosticDebugLoggingEnabled
            self.autoDisableInPasswordFields = loaded.autoDisableInPasswordFields
            AdaptiveLearningManager.shared.isEnabled = loaded.adaptiveLearningEnabled
            DiagnosticLogger.shared.isDebugDiagnosticEnabled = loaded.diagnosticDebugLoggingEnabled
            refreshAdaptiveLearningCounts()
        } else {
            if let modeStr = userDefaults.string(forKey: "currentInputMode"),
               let mode = InputMode(rawValue: modeStr) {
                currentInputMode = mode
            }
            if let methodStr = userDefaults.string(forKey: "currentInputMethod"),
               let method = InputMethod(rawValue: methodStr) {
                currentInputMethod = method
            }
            if let toneStr = userDefaults.string(forKey: "currentTonePlacement"),
               let tone = TonePlacementStyle(rawValue: toneStr) {
                currentTonePlacement = tone
            }
            if userDefaults.object(forKey: "autoRestoreEnglish") != nil {
                autoRestoreEnglish = userDefaults.bool(forKey: "autoRestoreEnglish")
            }
            if userDefaults.object(forKey: "escapeByDoubleKey") != nil {
                escapeByDoubleKey = userDefaults.bool(forKey: "escapeByDoubleKey")
            }
            if userDefaults.object(forKey: "autoSwitchOnForeignInputSource") != nil {
                autoSwitchOnForeignInputSource = userDefaults.bool(forKey: "autoSwitchOnForeignInputSource")
            }
            if let sTypeStr = userDefaults.string(forKey: "shortcutType"),
               let sType = ShortcutType(rawValue: sTypeStr) {
                shortcutType = sType
            }
            if let chordStr = userDefaults.string(forKey: "modifierChord") ?? userDefaults.string(forKey: "toggleShortcut"),
               let chord = ModifierChordShortcut(rawValue: chordStr) {
                modifierChord = chord
                toggleShortcut = chord
            }
            if userDefaults.object(forKey: "customKeyComboKeyCode") != nil {
                let code = UInt32(userDefaults.integer(forKey: "customKeyComboKeyCode"))
                let mods = UInt32(userDefaults.integer(forKey: "customKeyComboModifiers"))
                let disp = userDefaults.string(forKey: "customKeyComboDisplay") ?? "⌃Space"
                customKeyCombo = CustomKeyCombo(keyCode: code, carbonModifiers: mods, displayString: disp)
            }
            if userDefaults.object(forKey: "perAppInputMode") != nil {
                perAppInputMode = userDefaults.bool(forKey: "perAppInputMode")
            }
            if let blacklist = userDefaults.stringArray(forKey: "blacklistedBundleIdentifiers") {
                blacklistedBundleIdentifiers = blacklist
            }
            if userDefaults.object(forKey: "automaticallyCheckForUpdates") != nil {
                automaticallyCheckForUpdates = userDefaults.bool(forKey: "automaticallyCheckForUpdates")
            } else {
                automaticallyCheckForUpdates = true
            }
            if let checkDate = userDefaults.object(forKey: "lastUpdateCheckDate") as? Date {
                lastUpdateCheckDate = checkDate
            }
            if userDefaults.object(forKey: "adaptiveLearningEnabled") != nil {
                adaptiveLearningEnabled = userDefaults.bool(forKey: "adaptiveLearningEnabled")
            } else {
                adaptiveLearningEnabled = true
            }
            if userDefaults.object(forKey: "diagnosticDebugLoggingEnabled") != nil {
                diagnosticDebugLoggingEnabled = userDefaults.bool(forKey: "diagnosticDebugLoggingEnabled")
            } else {
                diagnosticDebugLoggingEnabled = false
            }
            if userDefaults.object(forKey: "autoDisableInPasswordFields") != nil {
                autoDisableInPasswordFields = userDefaults.bool(forKey: "autoDisableInPasswordFields")
            } else {
                autoDisableInPasswordFields = true
            }
            AdaptiveLearningManager.shared.isEnabled = adaptiveLearningEnabled
            DiagnosticLogger.shared.isDebugDiagnosticEnabled = diagnosticDebugLoggingEnabled
            refreshAdaptiveLearningCounts()
            
            settings = AppSettings(
                inputMode: currentInputMode,
                inputMethod: currentInputMethod,
                tonePlacement: currentTonePlacement,
                autoRestoreEnglish: autoRestoreEnglish,
                escapeByDoubleKey: escapeByDoubleKey,
                autoSwitchOnForeignInputSource: autoSwitchOnForeignInputSource,
                shortcutType: shortcutType,
                modifierChord: modifierChord,
                customKeyCombo: customKeyCombo,
                launchAtLogin: launchAtLogin,
                perAppInputMode: perAppInputMode,
                blacklistedBundleIdentifiers: blacklistedBundleIdentifiers,
                automaticallyCheckForUpdates: automaticallyCheckForUpdates,
                lastUpdateCheckDate: lastUpdateCheckDate,
                adaptiveLearningEnabled: adaptiveLearningEnabled,
                diagnosticDebugLoggingEnabled: diagnosticDebugLoggingEnabled,
                autoDisableInPasswordFields: autoDisableInPasswordFields
            )
        }
        
        if !userDefaults.bool(forKey: "didMigrateEmptyDefaultBlacklistV1260") {
            userDefaults.set(true, forKey: "didMigrateEmptyDefaultBlacklistV1260")
            if blacklistedBundleIdentifiers == ["com.valvesoftware.steam", "com.riotgames.leagueoflegends"] {
                blacklistedBundleIdentifiers = []
                settings.blacklistedBundleIdentifiers = []
                saveSettings()
            }
        }
        
        if #available(macOS 13.0, *) {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        }
        
        syncEngineConfig()
    }
    
    public func resetToDefaults() {
        perAppModes.removeAll()
        isVietFlowUIActive = false
        settings.resetToDefaults()
        rememberedForeignSourceID = nil
        programmaticTargetLatinSourceID = nil
        programmaticTargetForeignSourceID = nil
        isLatinSwitchPending = false
        isForeignSwitchPending = false
        isLateForeignNotificationGuarded = false
        lastHandledInputSourceID = ""
        isProgrammaticSwitch = false
        isSuspendedByForeignIME = false
        currentInputMode = settings.inputMode
        savedPreForeignMode = settings.inputMode
        autoSwitchOnForeignInputSource = settings.autoSwitchOnForeignInputSource
        currentInputMethod = settings.inputMethod
        currentTonePlacement = settings.tonePlacement
        autoRestoreEnglish = settings.autoRestoreEnglish
        escapeByDoubleKey = settings.escapeByDoubleKey
        shortcutType = settings.shortcutType
        modifierChord = settings.modifierChord
        customKeyCombo = settings.customKeyCombo
        toggleShortcut = settings.modifierChord
        launchAtLogin = settings.launchAtLogin
        perAppInputMode = settings.perAppInputMode
        blacklistedBundleIdentifiers = settings.blacklistedBundleIdentifiers
        automaticallyCheckForUpdates = settings.automaticallyCheckForUpdates
        lastUpdateCheckDate = settings.lastUpdateCheckDate
        adaptiveLearningEnabled = settings.adaptiveLearningEnabled
        diagnosticDebugLoggingEnabled = settings.diagnosticDebugLoggingEnabled
        autoDisableInPasswordFields = settings.autoDisableInPasswordFields
        AdaptiveLearningManager.shared.isEnabled = settings.adaptiveLearningEnabled
        DiagnosticLogger.shared.isDebugDiagnosticEnabled = settings.diagnosticDebugLoggingEnabled
        refreshAdaptiveLearningCounts()
        syncEngineConfig()
        saveSettings()
        checkInitialInputSource()
    }
}

public extension Notification.Name {
    static let vietFlowInputModeChanged = Notification.Name("vietFlowInputModeChanged")
}
