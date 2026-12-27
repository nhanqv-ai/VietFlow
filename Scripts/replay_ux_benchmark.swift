//
//  Scripts/replay_ux_benchmark.swift
//  Replays real-world Vietnamese + bilingual typing cases extracted from user logs
//  against BambooEngine and records/compares pass rate + engine latency.
//
//  Run via:
//    swift -sdk /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk \
//      -I .build -L .build -lVietFlowEngine -Xlinker -rpath -Xlinker .build \
//      Scripts/replay_ux_benchmark.swift [--save path.json] [--compare baseline.json]
//

import Foundation
import VietFlowEngine

struct ReplayCase {
    let category: String
    let input: String
    let expected: String
}

struct ReplayResultItem: Codable {
    let category: String
    let input: String
    let expected: String
    let actual: String
    let passed: Bool
}

struct ReplayReport: Codable {
    let cohort: String
    let timestamp: String
    let totalCases: Int
    let passedCases: Int
    let passRatePercent: Double
    let avgUsPerKey: Double
    let results: [ReplayResultItem]
}

func runEngine(input: String) -> (output: String, elapsedSec: Double) {
    let engine = BambooEngine(
        config: EngineConfig(
            inputMethod: .telex,
            tonePlacement: .modern,
            autoCorrectEnglish: true,
            escapeByDoubleKey: true
        )
    )
    var screen = ""
    let start = CFAbsoluteTimeGetCurrent()
    for ch in input {
        if let delta = engine.processKey(ch) {
            if delta.backspaces > 0 {
                screen = String(screen.dropLast(min(delta.backspaces, screen.count)))
            }
            screen.append(delta.insertText)
        } else {
            screen.append(ch)
        }
    }
    let elapsed = CFAbsoluteTimeGetCurrent() - start
    return (screen, elapsed)
}

let cases: [ReplayCase] = [
    // 1. Vietnamese collocations with "maxi" -> "mãi" (real friction from 2026-12-25 log)
    ReplayCase(category: "maxi_vn_collocation", input: "nhows maxi", expected: "nhớ mãi"),
    ReplayCase(category: "maxi_vn_collocation", input: "thuwowng maxi", expected: "thương mãi"),
    ReplayCase(category: "maxi_vn_collocation", input: "gox maxi", expected: "gõ mãi"),
    ReplayCase(category: "maxi_vn_collocation", input: "suwar maxi", expected: "sửa mãi"),
    ReplayCase(category: "maxi_vn_collocation", input: "timf maxi", expected: "tìm mãi"),
    ReplayCase(category: "maxi_vn_collocation", input: "lamf maxi", expected: "làm mãi"),
    ReplayCase(category: "maxi_vn_collocation", input: "chayj maxi", expected: "chạy mãi"),
    ReplayCase(category: "maxi_vn_collocation", input: "nghix maxi", expected: "nghĩ mãi"),
    ReplayCase(category: "maxi_vn_collocation", input: "sao maxi", expected: "sao mãi"),
    ReplayCase(category: "maxi_vn_collocation", input: "khoong maxi", expected: "không mãi"),
    // 2. English preservation for "maxi"
    ReplayCase(category: "maxi_en_preserve", input: "ajax maxi", expected: "ajax maxi"),
    ReplayCase(category: "maxi_en_preserve", input: "maxi dress", expected: "maxi dress"),
    // 3. Real-world user sentences from 2026-12-25 sessions
    ReplayCase(
        category: "real_sentence",
        input: "mowis chayj 2 vongf ddax duwngf rooif af? lieeuj cos nhanh quas khoong?",
        expected: "mới chạy 2 vòng đã dừng rồi à? liệu có nhanh quá không?"
    ),
    ReplayCase(
        category: "real_sentence",
        input: "kieemr tra laij xem sao tooi gox cws bij looxi vaayj",
        expected: "kiểm tra lại xem sao tôi gõ cứ bị lỗi vậy"
    ),
    ReplayCase(
        category: "real_sentence",
        input: "vuwaf tooi gox bij looxi ddaays",
        expected: "vừa tôi gõ bị lỗi đấy"
    ),
    ReplayCase(
        category: "real_sentence",
        input: "xuaast file json vaf commit code nhanh tren branch main",
        expected: "xuất file json và commit code nhanh tren branch main"
    ),
    ReplayCase(
        category: "real_sentence",
        input: "tooi gox ok rooif ddos, truwowcs tooi gox chuwx xoas thif nhayr thanhf xa",
        expected: "tôi gõ ok rồi đó, trước tôi gõ chữ xóa thì nhảy thành xa"
    ),
]

var items: [ReplayResultItem] = []
var totalChars = 0
var totalElapsed = 0.0
var passed = 0

for c in cases {
    let (actual, elapsed) = runEngine(input: c.input)
    let ok = (actual == c.expected)
    if ok { passed += 1 }
    totalChars += c.input.count
    totalElapsed += elapsed
    items.append(ReplayResultItem(category: c.category, input: c.input, expected: c.expected, actual: actual, passed: ok))
}

let passRate = (Double(passed) / Double(max(1, cases.count))) * 100.0
let avgUs = (totalElapsed / Double(max(1, totalChars))) * 1_000_000.0
let iso = ISO8601DateFormatter().string(from: Date())

let report = ReplayReport(
    cohort: UXMetricsTracker.currentCohort,
    timestamp: iso,
    totalCases: cases.count,
    passedCases: passed,
    passRatePercent: (passRate * 100.0).rounded() / 100.0,
    avgUsPerKey: (avgUs * 100.0).rounded() / 100.0,
    results: items
)

print("========================================================================")
print(" VietFlow Real-World UX Replay Benchmark (cohort: \(report.cohort))")
print("========================================================================")
print(String(format: "Pass Rate: %d / %d (%.1f%%) | Avg Latency: %.2f µs/key", report.passedCases, report.totalCases, report.passRatePercent, report.avgUsPerKey))
for item in items where !item.passed {
    print("  [MISS] [\(item.category)] input='\(item.input)' -> got='\(item.actual)' expected='\(item.expected)'")
}

let args = CommandLine.arguments
if let saveIdx = args.firstIndex(of: "--save"), saveIdx + 1 < args.count {
    let savePath = (args[saveIdx + 1] as NSString).expandingTildeInPath
    let url = URL(fileURLWithPath: savePath)
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? encoder.encode(report) {
        try? data.write(to: url, options: .atomic)
        print("Saved replay snapshot to: \(savePath)")
    }
}

if let cmpIdx = args.firstIndex(of: "--compare"), cmpIdx + 1 < args.count {
    let cmpPath = (args[cmpIdx + 1] as NSString).expandingTildeInPath
    if let data = try? Data(contentsOf: URL(fileURLWithPath: cmpPath)),
       let baseline = try? JSONDecoder().decode(ReplayReport.self, from: data) {
        let deltaPass = report.passedCases - baseline.passedCases
        let deltaPct = report.passRatePercent - baseline.passRatePercent
        print("\n--- Replay Comparison vs Baseline (\(baseline.cohort)) ---")
        print(String(format: "Passed: %d/%d (%.1f%%) -> %d/%d (%.1f%%) [delta: %+d cases / %+.1f%%]",
                     baseline.passedCases, baseline.totalCases, baseline.passRatePercent,
                     report.passedCases, report.totalCases, report.passRatePercent,
                     deltaPass, deltaPct))
    }
}
