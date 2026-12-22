"""Record Ultralytics' BYTETracker, as Server runs it, for ByteTrackerTests.

Server tracks people with `model.track(..., tracker="bytetrack.yaml")` (runner-analysis-pipeline
core/tracking/pass1.py), which builds `BYTETracker(bytetrack.yaml, frame_rate=30)` and feeds it
each frame's person boxes. This script feeds the same tracker recorded detections and writes,
per frame, the detections that went in and the tracks that came out (Kalman box, id, score).

Detections come from two places:
  - real: YOLO26-L at 640 (Local's detector) on session videos, kept down to conf 0.1 so the
    tracker's low-score second association is exercised too;
  - synthetic: seeded random people that cross, vanish and come back, with scores either side of
    the thresholds.

Writes Tests/RunnerPoseKitTests/Fixtures/bytetrack/cases.json.

    python scripts/parity/dump_bytetrack_fixture.py --weights ~/runner-analysis-pipeline/models/yolo26l.pt \
        VIDEO [VIDEO ...]
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path

import numpy as np
from ultralytics.cfg import get_cfg
from ultralytics.engine.results import Boxes
from ultralytics.trackers.byte_tracker import BYTETracker
from ultralytics.utils import IterableSimpleNamespace, YAML
from ultralytics.utils.checks import check_yaml

REPO = Path(__file__).resolve().parents[2]
OUT = REPO / "Tests" / "RunnerPoseKitTests" / "Fixtures" / "bytetrack" / "cases.json"


def new_tracker() -> BYTETracker:
    cfg = IterableSimpleNamespace(**YAML.load(check_yaml("bytetrack.yaml")))
    return BYTETracker(args=cfg, frame_rate=30)


def run_tracker(frames: list[np.ndarray], shape) -> list[dict]:
    """frames: per frame an (n, 5) float32 array x1 y1 x2 y2 conf."""
    tracker = new_tracker()
    out = []
    for dets in frames:
        data = np.zeros((len(dets), 6), dtype=np.float32)
        if len(dets):
            data[:, :5] = dets
        tracks = tracker.update(Boxes(data, shape))
        out.append({
            "detections": [[float(v) for v in row] for row in dets],
            # x1 y1 x2 y2 id score (cls and detection index dropped)
            "tracks": [[float(v) for v in row[:6]] for row in tracks],
        })
    return out


def video_detections(weights: str, video: Path, imgsz: int) -> tuple[list[np.ndarray], tuple]:
    from ultralytics import YOLO

    model = YOLO(weights)
    frames, shape = [], None
    for result in model.predict(str(video), stream=True, imgsz=imgsz, conf=0.1, classes=[0],
                                verbose=False, device=0):
        shape = result.orig_shape
        boxes = result.boxes
        dets = np.concatenate([boxes.xyxy.cpu().numpy(), boxes.conf.cpu().numpy()[:, None]], axis=1)
        frames.append(dets.astype(np.float32))
    return frames, shape


def synthetic(seed: int, count: int = 90) -> list[np.ndarray]:
    rng = np.random.default_rng(seed)
    people = []
    for _ in range(rng.integers(1, 5)):
        people.append({
            "x": rng.uniform(50, 1100), "y": rng.uniform(200, 500),
            "vx": rng.uniform(-14, 14), "vy": rng.uniform(-1.5, 1.5),
            "w": rng.uniform(30, 80), "h": rng.uniform(80, 220),
            "gone": (int(rng.integers(0, count)), int(rng.integers(1, 40))),
        })
    frames = []
    for f in range(count):
        dets = []
        for p in people:
            start, length = p["gone"]
            if start <= f < start + length and rng.random() < 0.9:
                continue
            if rng.random() < 0.06:
                continue
            cx = p["x"] + p["vx"] * f + rng.normal(0, 2)
            cy = p["y"] + p["vy"] * f + rng.normal(0, 2)
            w = p["w"] * rng.uniform(0.9, 1.1)
            h = p["h"] * rng.uniform(0.93, 1.07)
            score = float(rng.choice([rng.uniform(0.11, 0.26), rng.uniform(0.25, 0.97)], p=[0.25, 0.75]))
            dets.append([cx - w / 2, cy - h / 2, cx + w / 2, cy + h / 2, score])
        if rng.random() < 0.15:  # clutter
            x, y = rng.uniform(0, 1200), rng.uniform(100, 600)
            dets.append([x, y, x + rng.uniform(20, 60), y + rng.uniform(50, 150), rng.uniform(0.05, 0.4)])
        frames.append(np.asarray(dets, dtype=np.float32).reshape(-1, 5))
    return frames


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--weights", required=True)
    parser.add_argument("--imgsz", type=int, default=640)
    parser.add_argument("--synthetic", type=int, default=12)
    parser.add_argument("videos", nargs="*", type=Path)
    args = parser.parse_args()

    cases = []
    for seed in range(args.synthetic):
        cases.append({"name": f"synthetic-{seed}", "frames": run_tracker(synthetic(seed), (720, 1280))})
    for video in args.videos:
        frames, shape = video_detections(args.weights, video, args.imgsz)
        name = f"{video.parent.name[:8]}-{video.stem}"
        cases.append({"name": name, "frames": run_tracker(frames, shape)})
        print(name, len(frames), "frames")

    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(json.dumps({"cases": cases}, separators=(",", ":")))
    print("wrote", OUT, sum(len(c["frames"]) for c in cases), "frames")


if __name__ == "__main__":
    main()
