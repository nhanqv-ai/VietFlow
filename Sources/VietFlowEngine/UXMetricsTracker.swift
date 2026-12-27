//
//  UXMetricsTracker.swift
//  VietFlowEngine
//
//  Lightweight, strictly privacy-preserving runtime UX metrics collector for objective
//  Before-vs-After evaluation across app cohorts and versions.
//  Records ONLY numeric counters and latency percentiles per (cohort, date, appBundleId)
//  into ~/Library/Logs/VietFlow/ux_metrics.json — NEVER logs typed characters or user text.
//

import Foundation
import os

public struct AppUXMetricsBucket: Codable, Equatable, Sendable {
    public var totalKeystrokes: Int
    public var transformedDeltas: Int
    public var backspaces: Int
    /// Number of transformed deltas immediately followed by Backspace within the correction window (1.2s).
    /// Each transformed delta increments this at most once (measures failed/jarring transforms directly).
    public var immediateBackspaceBurstsAfterDelta: Int
    public var pacingAppliedCount: Int
    public var autocompleteFixCount: Int
    public var eventTapTimeouts: Int
    public var latencySpikesOver10ms: Int
    public var injectionLatencyCount: Int
    public var injectionLatencyP50Ms: Double
    public var injectionLatencyP95Ms: Double
    public var injectionLatencyMaxMs: Double
    public var imeFrictionRecorded: Int
    public var personalTypoRecorded: Int
    public var adaptiveAppliedCount: Int
    public var adaptiveDemotedCount: Int

    public init(
        totalKeystrokes: Int = 0,
        transformedDeltas: Int = 0,
        backspaces: Int = 0,
        immediateBackspaceBurstsAfterDelta: Int = 0,
        pacingAppliedCount: Int = 0,
        autocompleteFixCount: Int = 0,
        eventTapTimeouts: Int = 0,
        latencySpikesOver10ms: Int = 0,
        injectionLatencyCount: Int = 0,
        injectionLatencyP50Ms: Double = 0,
        injectionLatencyP95Ms: Double = 0,
        injectionLatencyMaxMs: Double = 0,
        imeFrictionRecorded: Int = 0,
        personalTypoRecorded: Int = 0,
        adaptiveAppliedCount: Int = 0,
        adaptiveDemotedCount: Int = 0
    ) {
        self.totalKeystrokes = totalKeystrokes
        self.transformedDeltas = transformedDeltas
        self.backspaces = backspaces
        self.immediateBackspaceBurstsAfterDelta = immediateBackspaceBurstsAfterDelta
        self.pacingAppliedCount = pacingAppliedCount
        self.autocompleteFixCount = autocompleteFixCount
        self.eventTapTimeouts = eventTapTimeouts
        self.latencySpikesOver10ms = latencySpikesOver10ms
        self.injectionLatencyCount = injectionLatencyCount
        self.injectionLatencyP50Ms = injectionLatencyP50Ms
        self.injectionLatencyP95Ms = injectionLatencyP95Ms
        self.injectionLatencyMaxMs = injectionLatencyMaxMs
        self.imeFrictionRecorded = imeFrictionRecorded
        self.personalTypoRecorded = personalTypoRecorded
        self.adaptiveAppliedCount = adaptiveAppliedCount
        self.adaptiveDemotedCount = adaptiveDemotedCount
    }
}

public struct UXMetricsCohortData: Codable, Equatable, Sendable {
    public var cohort: String
    public var appVersion: String
    public var appBuild: String
    public var firstRecordedAt: String
    public var lastUpdatedAt: String
    /// Nested map: date ("YYYY-MM-DD") -> appBundleId -> metrics bucket
    public var dailyByApp: [String: [String: AppUXMetricsBucket]]

    public init(
        cohort: String,
        appVersion: String,
        appBuild: String,
        firstRecordedAt: String,
        lastUpdatedAt: String,
        dailyByApp: [String: [String: AppUXMetricsBucket]] = [:]
    ) {
        self.cohort = cohort
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.firstRecordedAt = firstRecordedAt
        self.lastUpdatedAt = lastUpdatedAt
        self.dailyByApp = dailyByApp
    }
}

public struct UXMetricsStoreFile: Codable, Equatable, Sendable {
    public var version: Int
    public var cohorts: [String: UXMetricsCohortData]

    public init(version: Int = 1, cohorts: [String: UXMetricsCohortData] = [:]) {
        self.version = version
        self.cohorts = cohorts
    }
}

public final class UXMetricsTracker: @unchecked Sendable {
    public static let shared = UXMetricsTracker()

    /// Cohort identifier separating Phase 1 baseline from subsequent UX improvement builds.
    public static let currentCohort = "candidate-v1.3.1-ux"

    /// Window (seconds) after a transformed delta during which a Backspace counts as an immediate correction burst.
    public static let immediateBackspaceWindowSeconds: TimeInterval = 1.2

    public static var defaultMetricsFileURL: URL {
        DiagnosticLogger.defaultLogDirectoryURL.appendingPathComponent("ux_metrics.json")
    }

    public let fileURL: URL
    public let cohort: String
    public let appVersion: String
    public let appBuild: String
    public var nowProvider: @Sendable () -> Date

    private let lock = OSAllocatedUnfairLock<Void>()
    private let ioQueue = DispatchQueue(label: "com.nhanqv.VietFlow.uxMetrics.io", qos: .utility)
    private var pendingFlushWorkItem: DispatchWorkItem? = nil

    private var store = UXMetricsStoreFile()
    private var latencySamplesByKey: [String: [Double]] = [:]
    private let maxSamplesPerBucket: Int = 512

    // Tracks most recent transformed delta to detect immediate post-transform Backspace bursts
    private var lastDeltaTime: TimeInterval = 0
    private var lastDeltaBundleId: String = ""
    private var lastDeltaAlreadyBackspaced: Bool = false

    private let flushDebounceSeconds: TimeInterval

    public init(
        fileURL: URL? = nil,
        cohort: String = UXMetricsTracker.currentCohort,
        appVersion: String? = nil,
        appBuild: String? = nil,
        flushDebounceSeconds: TimeInterval = 30.0,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fileURL = fileURL ?? Self.defaultMetricsFileURL
        self.cohort = cohort
        self.appVersion = appVersion ?? (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.3.1")
        self.appBuild = appBuild ?? (Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "159")
        self.flushDebounceSeconds = max(0.05, flushDebounceSeconds)
        self.nowProvider = nowProvider
        loadFromFile()
    }

    // MARK: - Hot-Path Recording API (O(1), Strictly Privacy-Safe)

    /// Records a Vietnamese-mode keystroke (non-backspace).
    public func recordVietnameseKeystroke(bundleId: String) {
        let now = nowProvider()
        lock.withLock {
            mutateBucketLocked(bundleId: bundleId, now: now) { bucket in
                bucket.totalKeystrokes += 1
            }
            scheduleFlushLocked()
        }
    }

    /// Records a transformed delta injected by EventTapManager.
    public func recordTransformedDelta(
        bundleId: String,
        injectionMs: Double,
        usedPacing: Bool,
        usedAutocompleteFix: Bool,
        wasLatencySpike: Bool
    ) {
        let now = nowProvider()
        let safeBundle = Self.normalizeBundleId(bundleId)
        lock.withLock {
            let dateKey = Self.dateString(from: now)
            let sampleKey = "\(dateKey)|\(safeBundle)"

            mutateBucketLocked(bundleId: safeBundle, now: now) { bucket in
                bucket.transformedDeltas += 1
                if usedPacing { bucket.pacingAppliedCount += 1 }
                if usedAutocompleteFix { bucket.autocompleteFixCount += 1 }
                if wasLatencySpike { bucket.latencySpikesOver10ms += 1 }

                bucket.injectionLatencyCount += 1
                if injectionMs > bucket.injectionLatencyMaxMs {
                    bucket.injectionLatencyMaxMs = Self.round2(injectionMs)
                }

                var samples = latencySamplesByKey[sampleKey] ?? []
                if samples.count >= maxSamplesPerBucket {
                    samples.removeFirst()
                }
                samples.append(injectionMs)
                latencySamplesByKey[sampleKey] = samples

                let sorted = samples.sorted()
                bucket.injectionLatencyP50Ms = Self.round2(Self.percentile(sorted, 0.50))
                bucket.injectionLatencyP95Ms = Self.round2(Self.percentile(sorted, 0.95))
            }

            lastDeltaTime = now.timeIntervalSince1970
            lastDeltaBundleId = safeBundle
            lastDeltaAlreadyBackspaced = false
            scheduleFlushLocked()
        }
    }

    /// Records a Backspace pressed in Vietnamese mode and checks whether it occurred
    /// immediately (within 1.2s) after a transformed delta in the same app.
    public func recordVietnameseBackspace(bundleId: String) {
        let now = nowProvider()
        let safeBundle = Self.normalizeBundleId(bundleId)
        let nowSec = now.timeIntervalSince1970
        lock.withLock {
            let isImmediateBurst = !lastDeltaAlreadyBackspaced
                && lastDeltaBundleId == safeBundle
                && lastDeltaTime > 0
                && (nowSec - lastDeltaTime) <= Self.immediateBackspaceWindowSeconds
                && (nowSec - lastDeltaTime) >= 0

            if isImmediateBurst {
                lastDeltaAlreadyBackspaced = true
            }

            mutateBucketLocked(bundleId: safeBundle, now: now) { bucket in
                bucket.backspaces += 1
                if isImmediateBurst {
                    bucket.immediateBackspaceBurstsAfterDelta += 1
                }
            }
            scheduleFlushLocked()
        }
    }

    public func recordEventTapTimeout(bundleId: String) {
        let now = nowProvider()
        lock.withLock {
            mutateBucketLocked(bundleId: bundleId, now: now) { bucket in
                bucket.eventTapTimeouts += 1
            }
            scheduleFlushLocked()
        }
    }

    public func recordAdaptiveCorrectionRecorded(category: CorrectionCategory, bundleId: String = "global") {
        let now = nowProvider()
        lock.withLock {
            mutateBucketLocked(bundleId: bundleId, now: now) { bucket in
                switch category {
                case .imeFriction:
                    bucket.imeFrictionRecorded += 1
                case .personalTypo:
                    bucket.personalTypoRecorded += 1
                }
            }
            scheduleFlushLocked()
        }
    }

    public func recordAdaptiveRuleApplied(bundleId: String = "global") {
        let now = nowProvider()
        lock.withLock {
            mutateBucketLocked(bundleId: bundleId, now: now) { bucket in
                bucket.adaptiveAppliedCount += 1
            }
            scheduleFlushLocked()
        }
    }

    public func recordAdaptiveRuleDemoted(bundleId: String = "global") {
        let now = nowProvider()
        lock.withLock {
            mutateBucketLocked(bundleId: bundleId, now: now) { bucket in
                bucket.adaptiveDemotedCount += 1
            }
            scheduleFlushLocked()
        }
    }

    // MARK: - Snapshot & Persistence

    public func currentSnapshot() -> UXMetricsStoreFile {
        lock.withLock { store }
    }

    public func flushSync() {
        let snapshot: UXMetricsStoreFile = lock.withLock {
            pendingFlushWorkItem?.cancel()
            pendingFlushWorkItem = nil
            return store
        }
        ioQueue.sync {
            Self.writeSnapshot(snapshot, to: fileURL)
        }
    }

    private func loadFromFile() {
        lock.withLock {
            guard FileManager.default.fileExists(atPath: fileURL.path),
                  let data = try? Data(contentsOf: fileURL) else {
                store = UXMetricsStoreFile()
                return
            }
            if let decoded = try? JSONDecoder().decode(UXMetricsStoreFile.self, from: data) {
                store = decoded
            } else {
                store = UXMetricsStoreFile()
            }
        }
    }

    private func scheduleFlushLocked() {
        guard pendingFlushWorkItem == nil else { return }
        var workItem: DispatchWorkItem!
        workItem = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            let snapshot: UXMetricsStoreFile = self.lock.withLock {
                self.pendingFlushWorkItem = nil
                return self.store
            }
            Self.writeSnapshot(snapshot, to: self.fileURL)
        }
        pendingFlushWorkItem = workItem
        ioQueue.asyncAfter(deadline: .now() + flushDebounceSeconds, execute: workItem)
    }

    private static func writeSnapshot(_ snapshot: UXMetricsStoreFile, to url: URL) {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(snapshot)
            let parentDir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            // Avoid recursive diagnostic logging loops on disk errors
        }
    }

    // MARK: - Helpers
    private func mutateBucketLocked(bundleId: String, now: Date, _ mutate: (inout AppUXMetricsBucket) -> Void) {
        let safeBundle = Self.normalizeBundleId(bundleId)
        let dateKey = Self.dateString(from: now)
        let isoNow = Self.isoTimestamp(from: now)

        var cohortData = store.cohorts[cohort] ?? UXMetricsCohortData(
            cohort: cohort,
            appVersion: appVersion,
            appBuild: appBuild,
            firstRecordedAt: isoNow,
            lastUpdatedAt: isoNow,
            dailyByApp: [:]
        )
        cohortData.lastUpdatedAt = isoNow

        var dayMap = cohortData.dailyByApp[dateKey] ?? [:]
        var bucket = dayMap[safeBundle] ?? AppUXMetricsBucket()
        mutate(&bucket)
        dayMap[safeBundle] = bucket
        cohortData.dailyByApp[dateKey] = dayMap
        store.cohorts[cohort] = cohortData
    }

    private static func normalizeBundleId(_ bundleId: String) -> String {
        let trimmed = bundleId.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "unknown" : trimmed
    }

    private static func dateString(from date: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone.current
        let comps = cal.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 2026, comps.month ?? 1, comps.day ?? 1)
    }

    private static func isoTimestamp(from date: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02dZ",
            c.year ?? 2026, c.month ?? 1, c.day ?? 1, c.hour ?? 0, c.minute ?? 0, c.second ?? 0
        )
    }

    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * p)))
        return sorted[idx]
    }

    private static func round2(_ value: Double) -> Double {
        (value * 100.0).rounded() / 100.0
    }
}
