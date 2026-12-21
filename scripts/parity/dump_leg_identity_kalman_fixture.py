"""Record Server's switching-Kalman leg fix on fixed inputs, for LegIdentityKalmanTests.

Runs runner-analysis-pipeline core/steps/leg_identity_kalman.py (swapfix, then
reject_asymmetric_swaps) on:
  - synthetic side-on runners from the pipeline's own tests, clean and with a whole-leg swap;
  - the pipeline's i17 Mix B fixture (tests/fixtures/local/leg_identity_kalman_i17_mixb.npz),
    when present;
  - Local's stored Mix B 2D of sessions 37d03be0 and fc3e06f7 over the tracked stretch
    (frames 22-100), frames without joints as NaN, in 1280 x 720 video pixels.
and writes the inputs and Server's decisions to
Tests/RunnerAnalysisKitTests/Fixtures/leg_identity_kalman/cases.json.

    python scripts/parity/dump_leg_identity_kalman_fixture.py \
        --pipeline ~/runner-analysis-pipeline \
        --local-sessions ~/running-analysis-backend/data/run_sessions
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

import numpy as np

REPO = Path(__file__).resolve().parents[2]
OUT = REPO / "Tests" / "RunnerAnalysisKitTests" / "Fixtures" / "leg_identity_kalman" / "cases.json"
SESSIONS = {
    "ipad_37d03be0": "37d03be0-9d07-4ebb-8620-b3430e75a21f",
    "ipad_fc3e06f7": "fc3e06f7-9dce-41d9-b22f-12594f9ac025",
}
STRETCH = (22, 100)


def local_case(path: Path):
    """(kpts (T, 23, 2) with NaN where Local has no joints, bbox (T, 4)) over the stretch."""
    frames = {f["source_frame"]: f for f in json.loads(path.read_text())["frames"] if f.get("camera_index", 0) == 0}
    kpts, boxes = [], []
    for source in range(STRETCH[0], STRETCH[1] + 1):
        frame = frames.get(source) or {}
        joints = frame.get("joints") or []
        kpts.append([[j["x"], j["y"]] for j in joints[:23]] if len(joints) >= 23 else [[np.nan, np.nan]] * 23)
        box = frame.get("bbox")
        boxes.append([box["x1"], box["y1"], box["x2"], box["y2"]] if box else [np.nan] * 4)
    boxes = np.array(boxes, float)
    listed = np.flatnonzero(np.isfinite(boxes).all(1))   # the pipeline's _bboxes_from_csv fill
    before = np.searchsorted(listed, np.arange(len(boxes)), side="right") - 1
    return np.array(kpts, float), boxes[listed[np.maximum(before, 0)]]


def record(lik, name, kpts, bbox, width, height):
    state, unknown, info = lik.swapfix(kpts, bbox, img_w=width, img_h=height)
    observed = np.isfinite(kpts[:, 11, 0])
    checked, rejected = lik.reject_asymmetric_swaps(kpts, state, unknown | ~observed)
    as_list = lambda a: [None if not np.isfinite(v) else float(v) for v in np.ravel(a)]
    return {
        "name": name,
        "width": width,
        "height": height,
        "keypoints": [as_list(frame) for frame in kpts],
        "boxes": [as_list(box) for box in bbox],
        "decodable": bool(lik._decodable(kpts, bbox, width, height)),
        "state": state.tolist(),
        "unknown": unknown.astype(int).tolist(),
        "noise_r": as_list(info["R"]),
        "noise_q": as_list(info["q"]),
        "v0": as_list(info["v0"]),
        "p_chosen": as_list(info["p_chosen"]),
        "checked_state": checked.tolist(),
        "rejected": rejected.tolist(),
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--pipeline", type=Path, default=Path.home() / "runner-analysis-pipeline")
    parser.add_argument("--local-sessions", type=Path,
                        default=Path.home() / "running-analysis-backend" / "data" / "run_sessions")
    args = parser.parse_args()
    sys.path.insert(0, str(args.pipeline))
    sys.path.insert(0, str(args.pipeline / "tests"))
    from core.steps import leg_identity_kalman as lik
    import test_leg_identity_kalman as pipeline_tests

    cases = []
    K, bbox = pipeline_tests._runner()
    cases.append(record(lik, "synthetic_whole_leg_swap_7_9", pipeline_tests._swap_whole_leg(K, [7, 8, 9]), bbox, 2000, 400))
    K, bbox = pipeline_tests._runner(seed=1)
    cases.append(record(lik, "synthetic_clean", K, bbox, 2000, 400))
    K, bbox = pipeline_tests._runner(T=90, seed=2)
    cases.append(record(lik, "synthetic_whole_leg_swap_52_53", pipeline_tests._swap_whole_leg(K, [52, 53]), bbox, 2000, 400))
    i17 = args.pipeline / "tests" / "fixtures" / "local" / "leg_identity_kalman_i17_mixb.npz"
    if i17.exists():
        data = np.load(i17)
        cases.append(record(lik, "i17_mixb_jump9", data["kpts"].astype(float), data["bbox"].astype(float), 1920, 1080))
    for name, session in SESSIONS.items():
        path = args.local_sessions / session / "local" / "pose" / "keypoints_2d.json"
        if path.exists():
            kpts, bbox = local_case(path)
            cases.append(record(lik, name, kpts, bbox, 1280, 720))
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(json.dumps({"source": "runner-analysis-pipeline core/steps/leg_identity_kalman.py",
                               "cases": cases}, separators=(",", ":")) + "\n")
    for case in cases:
        swapped = [i for i, s in enumerate(case["checked_state"]) if s]
        print(f"{case['name']}: {len(case['state'])} frames, swapped {swapped}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
