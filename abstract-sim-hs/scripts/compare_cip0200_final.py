"""Write the CIP-0200 final-configuration evidence record.

Usage (from abstract-sim-hs, after scripts/run_cip0200_final.sh):
    python3 scripts/compare_cip0200_final.py [--root DIR] [--simulator EXE]
                                              [--output FILE]

Reads <root>/<set>/<load>/batch-*/summary.json for the 'headlines' set
(seeds 0-9, five loads) and the 'thousand' set (seeds 0-999, low and severe
congestion). Every summary scalar is compared, plus derived quantities, as a
paired mean difference with a two-sided 95% Student-t interval. Ratios and
service rates are in percentage points. The record keeps per-seed values for
the metrics the CIP quotes, and hashes of every input and summary.
"""
import argparse
import datetime
import glob
import hashlib
import json
import math
import os
import re
import statistics
import subprocess

PROJECT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# Two-sided 95% Student-t critical values by degrees of freedom
# (scipy.stats.t.ppf(0.975, df)).
T975 = {9: 2.2621571627409915, 999: 1.9623414611334487}

ARMS = {
    "flat-fee": ("config/variants/flat-fee.json",
                 "Flat fee: today's fee, posted at 1x and charged in full."),
    "final": ("config/variants/cip-0200-final/final.json",
              "The CIP's final configuration: no refunds (the full posted fee is charged); "
              "senders post the lane quote times (17/16)^2 and decide on the fee they sign; "
              "mempool fee checks as specified (admission against the current standard quote "
              "for either lane, eviction only when no inclusion path is covered, EB selection "
              "and certification against the EB quote, RB selection against the RB quote); "
              "EB-selection headroom bound without the legacy 1/D floor."),
    "final-4steps": ("config/variants/cip-0200-final/final-4steps.json",
                     "As final, with senders posting the quote times (17/16)^4."),
    "refunds-2x": ("config/variants/cip-0200-final/refunds-2x.json",
                   "As final, but with refunds down to the inclusion quote and senders posting 2x "
                   "the quote and deciding on the quotes: the settlement bridge."),
    "final-strict": ("config/variants/cip-0200-final/final-strict.json",
                     "As final, but with the simulator's historical mempool checks, which every "
                     "earlier experiment used: one update of admission headroom, and an urgent "
                     "transaction must cover the larger of the two quotes at admission, "
                     "revalidation, EB selection and EB certification."),
}

SETS = {
    "headlines": {
        "manifest": "config/sweeps/cip-0200-final-headlines.json",
        "loads": ["low", "mid-load", "severe-congestion", "eb-capacity-stress", "launch-day"],
        "comparisons": [
            ("final", "flat-fee"),
            ("refunds-2x", "flat-fee"),
            ("final", "refunds-2x"),
            ("final", "final-strict"),
        ],
    },
    "thousand": {
        "manifest": "config/sweeps/cip-0200-final-thousand.json",
        "loads": ["low", "severe-congestion"],
        "comparisons": [
            ("final", "flat-fee"),
            ("final-4steps", "flat-fee"),
            ("refunds-2x", "flat-fee"),
            ("final", "refunds-2x"),
            ("final-4steps", "final"),
            ("final", "final-strict"),
        ],
    },
}

PER_SEED = [
    "value.urgent.retainedRatio",
    "value.retainedRatio",
    "value.standard.retainedRatio",
    "urgentShareOfOffered",
    "shareOfOffered",
    "latency.urgent.meanBlocks",
    "latency.urgent.p50Blocks",
    "latency.urgent.p95Blocks",
    "latency.urgent.p50Slots",
    "latency.urgent.p95Slots",
    "urgentP95MinusP50Blocks",
    "urgentP95MinusP50Slots",
    "latency.standard.meanBlocks",
    "latency.standard.p95Blocks",
    "inclusion.urgent.serviceRate",
    "inclusion.urgent.submitted",
    "submittedUnits",
    "units.abandoned",
    "load.amplification",
    "feesPaidAda",
    "netUserValueAda",
]


def sha256(path):
    with open(path, "rb") as fh:
        return hashlib.sha256(fh.read()).hexdigest()


def load_runs(paths):
    runs = {}
    for path in paths:
        with open(path, encoding="utf-8") as fh:
            summary = json.load(fh)
        for variant in summary["variants"]:
            arm = runs.setdefault(variant["name"], {})
            for run in variant["runs"]:
                if run["seed"] in arm:
                    raise SystemExit(f"duplicate seed {run['seed']} for {variant['name']} in {path}")
                arm[run["seed"]] = run["scalars"]
    return runs


def metrics(s, flat):
    m = {}
    for k, v in s.items():
        if v is None:
            continue
        m[k] = 100 * v if k.endswith("Ratio") or k.endswith("serviceRate") else v
    offered = flat["value.retainedLovelace"] + flat["value.lostLovelace"] + flat["value.unresolvedLovelace"]
    offered_u = (flat["value.urgent.retainedLovelace"] + flat["value.urgent.lostLovelace"]
                 + flat["value.urgent.unresolvedLovelace"])
    fees = s["revenue.feesCollectedLovelace"] - s["revenue.refundsPaidLovelace"]
    # Offered value is proxied per seed by the flat-fee arm's submitted value,
    # so demand that declines to submit under an arm counts against it.
    m["shareOfOffered"] = 100 * s["value.retainedLovelace"] / offered
    m["urgentShareOfOffered"] = 100 * s["value.urgent.retainedLovelace"] / offered_u if offered_u else float("nan")
    m["feesPaidAda"] = fees / 1e6
    m["netUserValueAda"] = (s["value.retainedLovelace"] - fees) / 1e6
    m["submittedUnits"] = s["inclusion.priority.submitted"] + s["inclusion.standard.submitted"]
    # Width of the band between a typical urgent wait and a long one.
    for unit in ("Blocks", "Slots"):
        hi, lo = s.get(f"latency.urgent.p95{unit}"), s.get(f"latency.urgent.p50{unit}")
        if hi is not None and lo is not None:
            m[f"urgentP95MinusP50{unit}"] = hi - lo
    return m


def paired(arm, base):
    pairs = [(a, b) for a, b in zip(arm, base) if not (math.isnan(a) or math.isnan(b))]
    diffs = [a - b for a, b in pairs]
    n = len(diffs)
    if n < 2:
        return None
    mean = statistics.fmean(diffs)
    half = T975[n - 1] * statistics.stdev(diffs) / math.sqrt(n)
    return {
        "baseMean": statistics.fmean(b for _, b in pairs),
        "armMean": statistics.fmean(a for a, _ in pairs),
        "difference": mean,
        "ci95": [mean - half, mean + half],
        "armHigher": sum(d > 0 for d in diffs),
        "armLower": sum(d < 0 for d in diffs),
        "seeds": n,
    }


def source_revision():
    rev = subprocess.run(
        ["git", "log", "-1", "--format=%H", "--", "src", "app", "test", "package.yaml", "stack.yaml"],
        cwd=PROJECT, capture_output=True, text=True, check=True).stdout.strip()
    dirty = subprocess.run(
        ["git", "status", "--porcelain", "--", "src", "app", "test", "package.yaml", "stack.yaml"],
        cwd=PROJECT, capture_output=True, text=True, check=True).stdout.strip()
    return rev, not dirty


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", default="sweep-results/cip-0200-final")
    parser.add_argument("--simulator", help="path of the simulator executable that produced the runs")
    parser.add_argument("--output", default="../docs/phase-2/experiment-results/cip-0200-final.json")
    args = parser.parse_args()
    os.chdir(PROJECT)

    revision, clean = source_revision()
    inputs = sorted({cfg for cfg, _ in ARMS.values()}
                    | {s["manifest"] for s in SETS.values()}
                    | set(glob.glob("config/loads/*.json"))
                    | {"scripts/run_cip0200_final.sh", "scripts/compare_cip0200_final.py"})
    record = {
        "schema_version": 1,
        "experiment": "cip-0200-final",
        "generatedAt": datetime.date.today().isoformat(),
        "description": (
            "Evidence for CIP-0200 at its final configuration: the recommended construction "
            "(0.75 standard and 0.5 urgent targets, D = 16, five-sample urgent window, ten-block "
            "standard window, half-RB announcement threshold, K = 10 age escape reset at "
            "certification) with the full posted fee charged and no refunds."),
        "method": "paired mean difference with two-sided 95% Student-t confidence interval",
        "units": "ratios and service rates in percentage points; latencies in blocks; fees and "
                 "net user value (retained value minus fees paid) in ADA per run",
        "arms": {name: {"config": cfg, "description": desc} for name, (cfg, desc) in ARMS.items()},
        "provenance": {
            "sourceRevision": revision,
            "sourceClean": clean,
            "simulatorSha256": sha256(args.simulator) if args.simulator else None,
            "inputsSha256": {path: sha256(path) for path in inputs},
            "reproduction": [
                "cd abstract-sim-hs",
                "./scripts/run_cip0200_final.sh",
            ],
        },
        "sets": {},
        "notes": [
            "Flat-fee senders decide on the fee they sign, including escalated retries. In records "
            "made before this source revision they decided on the unescalated quote, which lowers "
            "the flat-fee arm wherever retries occur (launch day, EB-capacity stress, slightly at "
            "severe congestion); low and mid load are unaffected.",
            "Offered value (shareOfOffered, urgentShareOfOffered) is proxied per seed by the flat-fee "
            "arm's submitted value, so demand that declines to submit under an arm counts against it.",
            "Launch-day urgent-class figures are not comparable across time because that profile "
            "changes the urgency-rate multiplier over time; the overall ratio is the launch-day "
            "measure.",
            "Seeds 0-9 overlap the seed range of the earlier selection screens; the thousand-seed set "
            "and the disjoint-seed confirmations are the guard against selection bias.",
            "The final-strict arm uses the simulator's historical mempool checks, as every earlier "
            "experiment did; 'final - final-strict' measures what the specified checks change.",
        ],
    }

    for set_name, spec in SETS.items():
        with open(spec["manifest"], encoding="utf-8") as fh:
            manifest = json.load(fh)
        set_entry = {"manifest": spec["manifest"], "slots": manifest["slots"],
                     "randomness": manifest["randomness"], "loads": {}}
        print(f"\n######## {set_name}")
        for load in spec["loads"]:
            paths = sorted(glob.glob(os.path.join(args.root, set_name, load, "batch-*", "summary.json")))
            if not paths:
                raise SystemExit(f"no summaries for {set_name} {load} under {args.root}")
            runs = load_runs(paths)
            flat = runs["flat-fee"]
            seeds = sorted(set.intersection(*[set(v) for v in runs.values()]))
            rows = {name: [metrics(arm[sd], flat[sd]) for sd in seeds] for name, arm in runs.items()}
            names = sorted(set.intersection(*[set(r) for r in rows["flat-fee"]]))
            load_entry = {
                "seeds": [seeds[0], seeds[-1]],
                "pairedSeeds": len(seeds),
                "summariesSha256": {os.path.relpath(p, args.root): sha256(p) for p in paths},
                "comparisons": {},
                "perSeed": {name: {k: [round(r[k], 6) for r in rows[name]] for k in PER_SEED}
                            for name in rows},
            }
            print(f"\n===== {load}: {len(seeds)} paired seeds")
            for arm, base in spec["comparisons"]:
                comp = {k: c for k in names
                        if (c := paired([r[k] for r in rows[arm]], [r[k] for r in rows[base]]))}
                load_entry["comparisons"][f"{arm} - {base}"] = comp
                print(f"  -- {arm} - {base}")
                for k in PER_SEED:
                    c = comp.get(k)
                    if c:
                        lo, hi = c["ci95"]
                        print(f"     {k:30s} {c['baseMean']:13.3f} -> {c['armMean']:13.3f} "
                              f"{c['difference']:+11.3f} [{lo:+.3f}, {hi:+.3f}] "
                              f"higher {c['armHigher']}/{c['seeds']}")
            set_entry["loads"][load] = load_entry
        record["sets"][set_name] = set_entry

    text = json.dumps(record, indent=1)
    # Keep each list of numbers on one line.
    text = re.sub(r"\[\s*([-+0-9.eE,\s]*?)\s*\]",
                  lambda m: "[" + ", ".join(m.group(1).split()).replace(",,", ",") + "]", text)
    with open(args.output, "w", encoding="utf-8") as fh:
        fh.write(text + "\n")
    print(f"\nwrote {os.path.normpath(os.path.join(PROJECT, args.output))}")


if __name__ == "__main__":
    main()
