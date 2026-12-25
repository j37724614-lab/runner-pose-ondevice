"""Do two Local runs give the same 2D keypoints? For checking a speed change that must not change outputs.
usage: compare_2d_runs.py BUNDLE_A BUNDLE_B [--tol 0]

Compares, from both result bundles (the folders LocalFixedRun prints as "bundle:"):
  - pose/keypoints_2d.json, walked side by side: every number must agree within --tol (default 0,
    exact), every other value must be equal;
  - diagnostics/runner_pose_frames.csv without its timing, thermal and memory columns: the same
    frames emitted, in the same order, with the same valid / extrapolated flags;
  - the frame counts in diagnostics/runner_pose_bench.json (processed, skipped by the gate,
    detected, extrapolated, in the kept ranges).
Prints how many values differ, the largest difference and the first few places; exits 1 if anything
differs. Example: the same fixed video with --max-in-flight 1 (sequential) and 3.
"""
import argparse
import csv
import json
import math
import sys
from pathlib import Path


def walk(a, b, path, tol, out):
    if isinstance(a, dict) and isinstance(b, dict):
        for key in sorted(set(a) | set(b)):
            if key not in a or key not in b:
                out.append((path + "/" + key, "only in " + ("A" if key in a else "B"), math.inf))
            else:
                walk(a[key], b[key], path + "/" + key, tol, out)
    elif isinstance(a, list) and isinstance(b, list):
        if len(a) != len(b):
            out.append((path, f"length {len(a)} vs {len(b)}", math.inf))
        for i, (x, y) in enumerate(zip(a, b)):
            walk(x, y, f"{path}[{i}]", tol, out)
    elif isinstance(a, (int, float)) and isinstance(b, (int, float)) and not isinstance(a, bool):
        both_nan = isinstance(a, float) and isinstance(b, float) and math.isnan(a) and math.isnan(b)
        diff = 0.0 if both_nan else abs(a - b)
        if diff > tol:
            out.append((path, f"{a} vs {b}", diff))
    elif a != b:
        out.append((path, f"{a!r} vs {b!r}", math.inf))


FRAME_COLUMNS = ("frame", "time_s", "valid", "bbox_extrapolated")
COUNTS = ("framesProcessed", "framesSkippedByGate", "detectionFrames", "extrapolatedFrames",
          "validRangeFrames", "totalVideoFrames")


def frame_rows(bundle):
    path = bundle / "diagnostics" / "runner_pose_frames.csv"
    if not path.exists():
        return None
    with path.open() as f:
        return [{k: row[k] for k in FRAME_COLUMNS} for row in csv.DictReader(f)]


def counts(bundle):
    path = bundle / "diagnostics" / "runner_pose_bench.json"
    if not path.exists():
        return None

    def find(node):
        if isinstance(node, dict):
            if "framesProcessed" in node:
                return {k: node.get(k) for k in COUNTS}
            for value in node.values():
                if (hit := find(value)) is not None:
                    return hit
        elif isinstance(node, list):
            for value in node:
                if (hit := find(value)) is not None:
                    return hit
        return None

    return find(json.loads(path.read_text()))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("a", type=Path)
    ap.add_argument("b", type=Path)
    ap.add_argument("--tol", type=float, default=0.0)
    args = ap.parse_args()
    a, b = (json.loads((p / "pose" / "keypoints_2d.json").read_text()) for p in (args.a, args.b))
    diffs = []
    walk(a, b, "/keypoints_2d", args.tol, diffs)
    for name, read in (("/runner_pose_frames", frame_rows), ("/report_counts", counts)):
        x, y = read(args.a), read(args.b)
        if x is None or y is None:
            print(f"{name[1:]}: missing in {'A' if x is None else 'B'}, not compared")
        else:
            walk(x, y, name, 0.0, diffs)
    if not diffs:
        print("same 2D keypoints" + (f" (within {args.tol})" if args.tol else " (exact)")
              + ", same emitted frames and counts")
        return 0
    print(f"{len(diffs)} values differ; largest difference {max(d for _, _, d in diffs)}")
    for path, what, _ in diffs[:10]:
        print(f"  {path}: {what}")
    return 1


if __name__ == "__main__":
    sys.exit(main())
