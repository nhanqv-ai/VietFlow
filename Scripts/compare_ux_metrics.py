#!/usr/bin/env python3
"""
Scripts/compare_ux_metrics.py
Summarizes and compares VietFlow Runtime UX Metrics (Before vs. After)
from ~/Library/Logs/VietFlow/ux_metrics.json.
"""

import argparse
import json
import os
import sys
from collections import defaultdict


DEFAULT_METRICS_PATH = os.path.expanduser("~/Library/Logs/VietFlow/ux_metrics.json")

NUMERIC_SUM_FIELDS = [
    "totalKeystrokes",
    "transformedDeltas",
    "backspaces",
    "immediateBackspaceBurstsAfterDelta",
    "pacingAppliedCount",
    "autocompleteFixCount",
    "eventTapTimeouts",
    "latencySpikesOver10ms",
    "injectionLatencyCount",
    "imeFrictionRecorded",
    "personalTypoRecorded",
    "adaptiveAppliedCount",
    "adaptiveDemotedCount",
]


def aggregate_cohort(cohort_data):
    """Aggregates dailyByApp buckets across all dates for a cohort."""
    by_app = defaultdict(lambda: {f: 0 for f in NUMERIC_SUM_FIELDS} | {"p95_weighted": 0.0, "p95_weight": 0, "max_ms": 0.0})
    overall = {f: 0 for f in NUMERIC_SUM_FIELDS} | {"p95_weighted": 0.0, "p95_weight": 0, "max_ms": 0.0}

    days = sorted(cohort_data.get("dailyByApp", {}).keys())
    for day in days:
        for app_id, bucket in cohort_data["dailyByApp"][day].items():
            for target in (by_app[app_id], overall):
                for f in NUMERIC_SUM_FIELDS:
                    target[f] += int(bucket.get(f, 0))
                cnt = int(bucket.get("injectionLatencyCount", 0))
                p95 = float(bucket.get("injectionLatencyP95Ms", 0.0))
                mx = float(bucket.get("injectionLatencyMaxMs", 0.0))
                if cnt > 0:
                    target["p95_weighted"] += p95 * cnt
                    target["p95_weight"] += cnt
                if mx > target["max_ms"]:
                    target["max_ms"] = mx

    return days, by_app, overall


def derived(m):
    keys = m["totalKeystrokes"]
    deltas = m["transformedDeltas"]
    bs = m["backspaces"]
    imm = m["immediateBackspaceBurstsAfterDelta"]
    p95 = (m["p95_weighted"] / m["p95_weight"]) if m["p95_weight"] > 0 else 0.0
    imm_per_1k = (imm * 1000.0 / deltas) if deltas > 0 else 0.0
    bs_per_1k = (bs * 1000.0 / keys) if keys > 0 else 0.0
    return {
        "keys": keys,
        "deltas": deltas,
        "bs_per_1k": bs_per_1k,
        "imm_bursts": imm,
        "imm_per_1k": imm_per_1k,
        "p95_ms": p95,
        "max_ms": m["max_ms"],
        "spikes": m["latencySpikesOver10ms"],
        "timeouts": m["eventTapTimeouts"],
        "pacing": m["pacingAppliedCount"],
        "ac_fix": m["autocompleteFixCount"],
        "ime_friction": m["imeFrictionRecorded"],
        "adaptive_applied": m["adaptiveAppliedCount"],
        "adaptive_demoted": m["adaptiveDemotedCount"],
    }


def fmt_delta(before, after, lower_is_better=True):
    diff = after - before
    if before == 0:
        if after == 0:
            return "0.0%"
        return f"+{after:.1f} (new)"
    pct = (diff / before) * 100.0
    sign = "+" if pct > 0 else ""
    verdict = ""
    if abs(pct) >= 1.0:
        improved = (diff < 0) if lower_is_better else (diff > 0)
        verdict = " IMPROVED" if improved else " REGRESSED"
    return f"{sign}{pct:.1f}%{verdict}"


def print_cohort_summary(name, cohort_data):
    days, by_app, overall = aggregate_cohort(cohort_data)
    d = derived(overall)
    print(f"=== Cohort: {name} (v{cohort_data.get('appVersion')} build {cohort_data.get('appBuild')}) ===")
    print(f"  Window: {cohort_data.get('firstRecordedAt')} .. {cohort_data.get('lastUpdatedAt')} ({len(days)} day(s))")
    print(
        f"  OVERALL: keys={d['keys']} deltas={d['deltas']} "
        f"immBS/1k_deltas={d['imm_per_1k']:.1f} (n={d['imm_bursts']}) "
        f"bs/1k_keys={d['bs_per_1k']:.1f} "
        f"p95={d['p95_ms']:.2f}ms spikes={d['spikes']} timeouts={d['timeouts']} "
        f"pacing={d['pacing']} acFix={d['ac_fix']} imeFriction={d['ime_friction']}"
    )
    print("  Per-app breakdown (sorted by keystrokes):")
    for app_id, metrics in sorted(by_app.items(), key=lambda kv: -kv[1]["totalKeystrokes"]):
        if app_id == "global" and metrics["totalKeystrokes"] == 0:
            continue
        ad = derived(metrics)
        print(
            f"    - {app_id:34s} keys={ad['keys']:6d} deltas={ad['deltas']:5d} "
            f"immBS/1k={ad['imm_per_1k']:6.1f} bs/1k={ad['bs_per_1k']:6.1f} "
            f"p95={ad['p95_ms']:5.2f}ms pacing={ad['pacing']:4d} acFix={ad['ac_fix']:3d}"
        )


def print_comparison(base_name, base_data, cand_name, cand_data):
    _, base_apps, base_all = aggregate_cohort(base_data)
    _, cand_apps, cand_all = aggregate_cohort(cand_data)

    b_all = derived(base_all)
    c_all = derived(cand_all)

    print("\n========================================================================")
    print(f" BEFORE vs. AFTER COMPARISON: {base_name}  -->  {cand_name}")
    print("========================================================================")
    print(f"{'Metric':34s} | {'Before':>12s} | {'After':>12s} | {'Delta':>20s}")
    print("-" * 86)
    rows = [
        ("Vietnamese Keystrokes", f"{b_all['keys']}", f"{c_all['keys']}", "-"),
        ("Transformed Deltas", f"{b_all['deltas']}", f"{c_all['deltas']}", "-"),
        ("Immediate BS / 1k Deltas (↓)", f"{b_all['imm_per_1k']:.1f}", f"{c_all['imm_per_1k']:.1f}", fmt_delta(b_all["imm_per_1k"], c_all["imm_per_1k"], True)),
        ("Total BS / 1k Keys (↓)", f"{b_all['bs_per_1k']:.1f}", f"{c_all['bs_per_1k']:.1f}", fmt_delta(b_all["bs_per_1k"], c_all["bs_per_1k"], True)),
        ("Injection Latency P95 ms", f"{b_all['p95_ms']:.2f}", f"{c_all['p95_ms']:.2f}", fmt_delta(b_all["p95_ms"], c_all["p95_ms"], True)),
        ("Latency Spikes (>10ms) (↓)", f"{b_all['spikes']}", f"{c_all['spikes']}", fmt_delta(b_all["spikes"], c_all["spikes"], True)),
        ("EventTap Timeouts (↓)", f"{b_all['timeouts']}", f"{c_all['timeouts']}", fmt_delta(b_all["timeouts"], c_all["timeouts"], True)),
        ("IME Friction Logged (↓)", f"{b_all['ime_friction']}", f"{c_all['ime_friction']}", fmt_delta(b_all["ime_friction"], c_all["ime_friction"], True)),
        ("Pacing Applied Count", f"{b_all['pacing']}", f"{c_all['pacing']}", "-"),
        ("Autocomplete Fix Count", f"{b_all['ac_fix']}", f"{c_all['ac_fix']}", "-"),
    ]
    for label, bv, cv, dv in rows:
        print(f"{label:34s} | {bv:>12s} | {cv:>12s} | {dv:>20s}")

    common_apps = sorted(
        set(base_apps.keys()) | set(cand_apps.keys()),
        key=lambda a: -(base_apps[a]["totalKeystrokes"] + cand_apps[a]["totalKeystrokes"]),
    )
    print("\nPer-App Immediate Backspace / 1k Deltas (lower is better):")
    for app_id in common_apps:
        if app_id == "global":
            continue
        ba = derived(base_apps[app_id])
        ca = derived(cand_apps[app_id])
        if ba["deltas"] == 0 and ca["deltas"] == 0:
            continue
        print(
            f"  - {app_id:32s}: Before={ba['imm_per_1k']:6.1f} (d={ba['deltas']:4d}) "
            f"-> After={ca['imm_per_1k']:6.1f} (d={ca['deltas']:4d}) | "
            f"{fmt_delta(ba['imm_per_1k'], ca['imm_per_1k'], True)}"
        )


def main():
    parser = argparse.ArgumentParser(description="Compare VietFlow Runtime UX Metrics (Before vs. After)")
    parser.add_argument("--file", default=DEFAULT_METRICS_PATH, help="Path to ux_metrics.json")
    parser.add_argument("--baseline", help="Baseline cohort name")
    parser.add_argument("--candidate", help="Candidate cohort name")
    args = parser.parse_args()

    if not os.path.exists(args.file):
        print(f"No UX metrics file found yet at: {args.file}")
        sys.exit(0)

    with open(args.file) as f:
        data = json.load(f)

    cohorts = data.get("cohorts", {})
    if not cohorts:
        print("ux_metrics.json exists but has no recorded cohorts yet.")
        sys.exit(0)

    ordered = sorted(cohorts.items(), key=lambda kv: kv[1].get("firstRecordedAt", ""))
    for name, cdata in ordered:
        print_cohort_summary(name, cdata)

    if args.baseline and args.candidate:
        if args.baseline not in cohorts or args.candidate not in cohorts:
            print(f"Error: cohort not found. Available: {list(cohorts.keys())}", file=sys.stderr)
            sys.exit(1)
        print_comparison(args.baseline, cohorts[args.baseline], args.candidate, cohorts[args.candidate])
    elif len(ordered) >= 2:
        print_comparison(ordered[0][0], ordered[0][1], ordered[-1][0], ordered[-1][1])


if __name__ == "__main__":
    main()
