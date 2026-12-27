#!/usr/bin/env python3
"""Dump a fixture that pins Local's pose crop to Server's.

Server crops the runner with `cv2.warpAffine(..., INTER_LINEAR)` (runner-analysis-pipeline
MotionAGFormer/demo/lib/hrnet/gen_kpts_rtmpose.py). This runs that call on a small image of random
pixels and writes its input and output, so the Swift port (`BilinearWarp`) can be checked against
it:

  Tests/RunnerPoseKitTests/Fixtures/bilinear_crop/cases.json
    { "opencv": version, "source": {"width", "height", "bgr"},
      "cases": [{"name", "width", "height", "scale": [x, y], "offset": [x, y], "bgr"}] }

`bgr` is base64 of 3 bytes per pixel, row by row. Needs only numpy and opencv:

  python scripts/parity/dump_bilinear_crop_fixture.py
"""

from __future__ import annotations

import base64
import json
from pathlib import Path

import cv2
import numpy as np

OUT = (
    Path(__file__).resolve().parents[2]
    / "Tests/RunnerPoseKitTests/Fixtures/bilinear_crop/cases.json"
)
WIDTH, HEIGHT = 36, 48  # the model input's 3:4, small enough to keep in git
PADDING = 1.25
BOXES = {  # x1, y1, x2, y2 in the 60 x 40 source
    "enlarged": (22, 12, 30, 26),
    "wide box": (15.5, 14, 33, 25),
    "over the top left corner": (-4, -3, 9, 14),
    "over the bottom right corner": (50, 28, 63, 43),
    "shrunk": (2, 1, 58, 39),
}


def crop_affine(box):
    """Server's crop_affine (gen_kpts_rtmpose.py): the frame -> crop matrix of a box."""
    x1, y1, x2, y2 = box
    cx, cy = (x1 + x2) / 2, (y1 + y2) / 2
    w, h = (x2 - x1) * PADDING, (y2 - y1) * PADDING
    aspect = WIDTH / HEIGHT
    if w > h * aspect:
        h = w / aspect
    else:
        w = h * aspect
    s = WIDTH / w
    return np.array([[s, 0.0, -(cx - w / 2) * s], [0.0, s, -(cy - h / 2) * s]])


def encoded(image):
    return base64.b64encode(image.tobytes()).decode()


def main():
    source = np.random.default_rng(0).integers(0, 256, (40, 60, 3), np.uint8)
    cases = []
    for name, box in BOXES.items():
        m = crop_affine(box)
        crop = cv2.warpAffine(source, m, (WIDTH, HEIGHT), flags=cv2.INTER_LINEAR)
        cases.append(
            {
                "name": name,
                "width": WIDTH,
                "height": HEIGHT,
                "scale": [m[0, 0], m[1, 1]],
                "offset": [m[0, 2], m[1, 2]],
                "bgr": encoded(crop),
            }
        )
    OUT.write_text(
        json.dumps(
            {
                "opencv": cv2.__version__,
                "source": {"width": 60, "height": 40, "bgr": encoded(source)},
                "cases": cases,
            },
            indent=1,
        )
        + "\n"
    )
    print(f"{OUT}: {len(cases)} cases, {OUT.stat().st_size} bytes")


if __name__ == "__main__":
    main()
