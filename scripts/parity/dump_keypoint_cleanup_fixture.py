#!/usr/bin/env python3
"""Dump a fixture that pins Local's 2D cleanup to Server's.

Server cleans the H36M17 2D points before MotionAGFormer with
`MotionAGFormer/demo/vis.py::_smooth_and_constrain_2d` (Mix B runs it with
leg_identity_dp_enabled=False). This script runs that function on the 2D points an
on-device run uploaded and writes its input and output, so the Swift port
(`Keypoint2DCleanup`) can be checked against it:

  Tests/RunnerAnalysisKitTests/Fixtures/keypoint_cleanup/<name>.json
    { "source": ..., "crop_side": int,
      "points":   [T][17][2]  H36M17 in the runner crop's pixels (input),
      "scores":   [T][17],
      "box_heights": [T],      runner box height per frame,
      "expected": [T][17][2]  Server's cleaned points }

The input is built the way Local builds it: WholeBody23 -> H36M17
(lib/preprocess.py h36m_coco_format, the same formulas as the Swift conversion) and
moved into the person-centred crop with the Swift RunnerCrop rule.

Run in the pipeline's Python environment:

  python scripts/parity/dump_keypoint_cleanup_fixture.py \\
      --pipeline ~/runner-analysis-pipeline \\
      --keypoints <run_sessions>/<session>/local/pose/keypoints_2d.json \\
      --frame-size 1280 720 --name ipad_mixb_24fps
"""

from __future__ import annotations

import argparse
import contextlib
import io
import json
import math
import os
import sys
import tempfile
from pathlib import Path

import numpy as np

REPO = Path(__file__).resolve().parents[2]
OUT_DIR = REPO / "Tests/RunnerAnalysisKitTests/Fixtures/keypoint_cleanup"


def percentile(values, p=95.0):
    """numpy's default linear percentile, as RunnerCrop computes it."""
    ordered = sorted(values)
    rank = (len(ordered) - 1) * p / 100
    lower, upper = math.floor(rank), math.ceil(rank)
    return ordered[lower] + (ordered[upper] - ordered[lower]) * (rank - lower)


def crop_corners(frames, width, height):
    """RunnerCrop: side from the 95th-percentile box, corner from each box centre."""
    widths = [int(f["bbox"]["x2"]) - int(f["bbox"]["x1"]) for f in frames]
    heights = [int(f["bbox"]["y2"]) - int(f["bbox"]["y1"]) for f in frames]
    side = math.ceil(max(percentile(heights), percentile(widths) / 0.75) * 1.25)

    def edge(centre, limit):
        start = centre - side // 2
        if start < 0:
            return 0
        if start + side > limit:
            return max(0, limit - side)
        return start

    corners = [
        (edge(int((f["bbox"]["x1"] + f["bbox"]["x2"]) / 2), width),
         edge(int((f["bbox"]["y1"] + f["bbox"]["y2"]) / 2), height))
        for f in frames
    ]
    return side, np.asarray(corners, dtype=np.float64)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--pipeline", type=Path, required=True)
    parser.add_argument("--keypoints", type=Path, required=True, help="local pose/keypoints_2d.json")
    parser.add_argument("--frame-size", type=int, nargs=2, required=True, metavar=("W", "H"))
    parser.add_argument("--name", required=True)
    args = parser.parse_args()

    pipeline = args.pipeline.resolve()
    sys.path[:0] = [str(pipeline), str(pipeline / "MotionAGFormer"), str(pipeline / "MotionAGFormer/demo")]
    os.chdir(pipeline / "MotionAGFormer")
    import vis  # noqa: E402
    from lib.preprocess import h36m_coco_format  # noqa: E402

    frames = sorted(
        (f for f in json.loads(args.keypoints.read_text())["frames"]
         if f["valid"] and len(f["joints"]) == 23 and f.get("bbox")),
        key=lambda f: f["source_frame"],
    )
    side, corners = crop_corners(frames, *args.frame_size)
    # Three decimals keep the file small; the Swift test reads the same rounded input.
    wholebody = np.round(
        np.array([[[j["x"], j["y"]] for j in f["joints"]] for f in frames]) - corners[:, None, :], 3)
    scores = np.round(np.array([[j["score"] for j in f["joints"]] for f in frames]), 4)
    box_heights = np.round(np.array([f["bbox"]["y2"] - f["bbox"]["y1"] for f in frames]), 3)

    h36m, h36m_scores, _ = h36m_coco_format(
        wholebody[None, :, :17].astype(np.float32), scores[None, :, :17].astype(np.float32))
    points = np.round(h36m[0].astype(np.float64), 3)
    point_scores = np.round(h36m_scores[0].astype(np.float64), 4)

    with tempfile.TemporaryDirectory() as scratch:
        bbox_csv = Path(scratch) / "bbox_map.csv"
        with bbox_csv.open("w") as handle:
            handle.write("output_frame,cam,x1,y1,x2,y2\n")
            for index, height in enumerate(box_heights):
                handle.write(f"{index},1,0,0,1,{height}\n")
        with contextlib.redirect_stdout(io.StringIO()):
            cleaned, _, _, _, _ = vis._smooth_and_constrain_2d(
                points[None].astype(np.float32),
                point_scores[None].astype(np.float32),
                str(bbox_csv),
                leg_identity_dp_enabled=False,
            )

    OUT_DIR.mkdir(parents=True, exist_ok=True)
    out = OUT_DIR / f"{args.name}.json"
    out.write_text(json.dumps({
        "source": f"{args.keypoints.parent.parent.parent.name}/local, "
                  "vis._smooth_and_constrain_2d(leg_identity_dp_enabled=False)",
        "crop_side": int(side),
        "points": points.tolist(),
        "scores": point_scores.tolist(),
        "box_heights": box_heights.tolist(),
        "expected": np.round(cleaned[0].astype(np.float64), 4).tolist(),
    }, separators=(",", ":")))
    moved = np.linalg.norm(cleaned[0] - points, axis=-1)
    print(f"{out.relative_to(REPO)}: {len(frames)} frames, crop side {side}, "
          f"points moved mean {moved.mean():.2f} px, max {moved.max():.2f} px")


if __name__ == "__main__":
    main()
