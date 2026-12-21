#!/usr/bin/env python3
"""Dump one MotionAGFormer clip as a Core ML parity fixture for the Mac tests.

Linux has no Core ML runtime, so the converted package cannot be checked here.
This script takes the first clip of a real iPad run (the Server-cleaned 2D points
in tests/.../keypoint_cleanup/ipad_mixb_24fps.json, already in crop coordinates),
normalizes it the way vis.get_pose3D does, and records the Server's PyTorch output
for the model the Server loads (small / ap3d, 81 frames). The Swift test feeds the
same input to the bundled Core ML package and compares.

    /home/jeter/.conda/envs/yolo_new/bin/python scripts/parity/dump_motionagformer_fixture.py
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

import numpy as np
import torch

REPO_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "scripts" / "motionagformer"))

from motionagformer_coreml_spike import VARIANTS, _load_model  # noqa: E402

VARIANT = "small_ap3d"
FIXTURES = REPO_ROOT / "Tests" / "RunnerAnalysisKitTests" / "Fixtures"
SOURCE = FIXTURES / "keypoint_cleanup" / "ipad_mixb_24fps.json"
OUTPUT = FIXTURES / "motionagformer" / "small_ap3d_81.json"


def normalized_clip(points: np.ndarray, scores: np.ndarray, side: float) -> np.ndarray:
    """vis.normalize_screen_coordinates with w = h = crop side, plus the confidence channel."""
    xy = points / side * 2 - np.array([1.0, 1.0])
    return np.concatenate([xy, scores[..., None]], axis=-1).astype(np.float32)


def main() -> None:
    variant = VARIANTS[VARIANT]
    n_frames = variant["n_frames"]
    source = json.loads(SOURCE.read_text())
    points = np.asarray(source["expected"], dtype=np.float64)[:n_frames]
    scores = np.asarray(source["scores"], dtype=np.float64)[:n_frames]
    if len(points) < n_frames:
        raise SystemExit(f"{SOURCE.name} has {len(points)} frames; need {n_frames}")

    clip = normalized_clip(points, scores, float(source["crop_side"]))[None]
    model = _load_model(variant).eval()
    with torch.no_grad():
        output = model(torch.from_numpy(clip)).numpy()

    OUTPUT.parent.mkdir(parents=True, exist_ok=True)
    fixture = {
        "source": f"{source['source']}, first {n_frames} frames of {SOURCE.name}",
        "checkpoint": Path(variant["checkpoint"]).name,
        "shape": list(clip.shape),
        "input": [float(f"{v:.9g}") for v in clip.ravel()],
        "expected": [float(f"{v:.9g}") for v in output.ravel()],
    }
    OUTPUT.write_text(json.dumps(fixture) + "\n")
    print(f"wrote {OUTPUT.relative_to(REPO_ROOT)}: input {clip.shape}, output range "
          f"{output.min():.3f}..{output.max():.3f}")


if __name__ == "__main__":
    main()
