//
//  DiagnosticLogger.swift
//  VietFlowEngine
//
//  Lightweight, privacy-preserving runtime diagnostic logger using macOS os.Logger
//  and asynchronous 2 x 1 MB rotating file storage at ~/Library/Logs/VietFlow/.
//  Strictly logs operational metadata/events only — NEVER logs typed characters or user text.
//

import Foundation
import os

public enum DiagnosticCategory: String, CaseIterable, Sendable {
    case eventTap = "eventTap"
    case accessibility = "accessibility"
    case engine = "engine"
    case adaptive = "adaptive"
    case lifecycle = "lifecycle"
    case inputSource = "inputSource"
}

public enum DiagnosticLevel: String, Sendable {
    case debug = "DEBUG"
    case info = "INFO"
    case warning = "WARN"
    case error = "ERROR"
}

public final class DiagnosticLogger: @unchecked Sendable {
    public static let shared = DiagnosticLogger()

    public static let subsystem = "com.nhanqv.VietFlow"
    public static let defaultMaxFileSizeBytes: UInt64 = 1_048_576 // 1 MB per file (2 files = 2 MB max)
    public static let primaryLogFileName = "vietflow.log"
    public static let rotatedLogFileName = "vietflow.log.1"

    public static var defaultLogDirectoryURL: URL {
        let homeLogs = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library", isDirectory: true)
        return homeLogs
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("VietFlow", isDirectory: true)
    }

    public let logDirectoryURL: URL
    public let primaryLogFileURL: URL
    public let rotatedLogFileURL: URL
    public let maxFileSizeBytes: UInt64
    public let enableFileLogging: Bool

    private let stateLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    private let ioQueue = DispatchQueue(label: "com.nhanqv.VietFlow.diagnosticLogger.io", qos: .utility)

    private let loggers: [DiagnosticCategory: Logger]
    private let isoFormatter: ISO8601DateFormatter

    /// Controls verbose debug diagnostic logging (off by default).
    public var isDebugDiagnosticEnabled: Bool {
        get { stateLock.withLock { $0 } }
        set { stateLock.withLock { $0 = newValue } }
    }

    public init(
        logDirectoryURL: URL? = nil,
        maxFileSizeBytes: UInt64 = DiagnosticLogger.defaultMaxFileSizeBytes,
        enableFileLogging: Bool = true
    ) {
        let dir = logDirectoryURL ?? Self.defaultLogDirectoryURL
        self.logDirectoryURL = dir
        self.primaryLogFileURL = dir.appendingPathComponent(Self.primaryLogFileName)
        self.rotatedLogFileURL = dir.appendingPathComponent(Self.rotatedLogFileName)
        self.maxFileSizeBytes = max(1024, maxFileSizeBytes)
        self.enableFileLogging = enableFileLogging

        var map: [DiagnosticCategory: Logger] = [:]
        for cat in DiagnosticCategory.allCases {
            map[cat] = Logger(subsystem: Self.subsystem, category: cat.rawValue)
        }
        self.loggers = map
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.isoFormatter = formatter
    }

    // MARK: - Logging API
    public func log(
        _ level: DiagnosticLevel,
        category: DiagnosticCategory,
        _ message: @autoclosure () -> String
    ) {
        if level == .debug && !isDebugDiagnosticEnabled {
            return
        }

        let resolvedMessage = message()
        let logger = loggers[category] ?? Logger(subsystem: Self.subsystem, category: category.rawValue)
        switch level {
        case .debug:
            logger.debug("\(resolvedMessage, privacy: .public)")
        case .info:
            logger.info("\(resolvedMessage, privacy: .public)")
        case .warning:
            logger.warning("\(resolvedMessage, privacy: .public)")
        case .error:
            logger.error("\(resolvedMessage, privacy: .public)")
        }

        guard enableFileLogging else { return }
        let now = Date()
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            let timestamp = self.isoFormatter.string(from: now)
            let line = "[\(timestamp)] [\(level.rawValue)] [\(category.rawValue)] \(resolvedMessage)\n"
            self.appendLineToFile(line)
        }
    }

    public func debug(_ category: DiagnosticCategory, _ message: @autoclosure () -> String) {
        log(.debug, category: category, message())
    }

    public func info(_ category: DiagnosticCategory, _ message: @autoclosure () -> String) {
        log(.info, category: category, message())
    }

    public func warning(_ category: DiagnosticCategory, _ message: @autoclosure () -> String) {
        log(.warning, category: category, message())
    }

    public func error(_ category: DiagnosticCategory, _ message: @autoclosure () -> String) {
        log(.error, category: category, message())
    }

    /// Privacy-safe anonymized engine trace (only emitted when Debug Diagnostic toggle is enabled).
    /// Records structural metadata only — never accepts or logs user characters/text.
    public func logEngineTrace(
        bundleId: String,
        bufferLength: Int,
        isBypassed: Bool,
        didUndoTone: Bool,
        didUndoDiacritic: Bool,
        deltaBackspaces: Int,
        deltaInsertLength: Int,
        elapsedMs: Double
    ) {
        guard isDebugDiagnosticEnabled else { return }
        let safeBundle = bundleId.isEmpty ? "unknown" : bundleId
        let formattedMs = String(format: "%.2f", elapsedMs)
        log(
            .debug,
            category: .engine,
            "trace app=\(safeBundle) bufLen=\(bufferLength) bypass=\(isBypassed ? 1 : 0) undoTone=\(didUndoTone ? 1 : 0) undoMark=\(didUndoDiacritic ? 1 : 0) bs=\(deltaBackspaces) insLen=\(deltaInsertLength) dtMs=\(formattedMs)"
        )
    }

    /// Ensures the log directory exists (useful before opening in Finder).
    public func ensureLogDirectoryExists() {
        ioQueue.sync {
            try? FileManager.default.createDirectory(at: logDirectoryURL, withIntermediateDirectories: true)
        }
    }

    /// Synchronously flushes all queued log writes to disk.
    public func flushSync() {
        ioQueue.sync {}
    }

    // MARK: - Rotating File Storage (2 x maxFileSizeBytes)
    private func appendLineToFile(_ line: String) {
        guard let data = line.data(using: .utf8) else { return }
        let fm = FileManager.default

        do {
            if !fm.fileExists(atPath: logDirectoryURL.path) {
                try fm.createDirectory(at: logDirectoryURL, withIntermediateDirectories: true)
            }

            if fm.fileExists(atPath: primaryLogFileURL.path) {
                let attrs = try fm.attributesOfItem(atPath: primaryLogFileURL.path)
                let currentSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                if currentSize + UInt64(data.count) > maxFileSizeBytes {
                    rotateLogsLocked(fileManager: fm)
                }
            }

            if !fm.fileExists(atPath: primaryLogFileURL.path) {
                fm.createFile(atPath: primaryLogFileURL.path, contents: data, attributes: nil)
            } else {
                let handle = try FileHandle(forWritingTo: primaryLogFileURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            }
        } catch {
            // Silently ignore disk write failures to avoid recursive logging loops
        }
    }

    private func rotateLogsLocked(fileManager fm: FileManager) {
        if fm.fileExists(atPath: rotatedLogFileURL.path) {
            try? fm.removeItem(at: rotatedLogFileURL)
        }
        if fm.fileExists(atPath: primaryLogFileURL.path) {
            try? fm.moveItem(at: primaryLogFileURL, to: rotatedLogFileURL)
        }
    }
}
