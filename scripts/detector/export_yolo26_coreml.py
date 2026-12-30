"""Export a YOLO26 detector to Core ML in the format YOLO26Detector reads, or a YOLO26-seg model as
RunnerSegmenter reads it.

The bundled yolo26{n,s,m,l,x}.mlpackage are Ultralytics' iOS release: 640 x 640, end-to-end
([1, 300, 6] boxes, no NMS), INT8 weights. This writes the same format at another input size,
with fp16 weights (Server runs fp16) or, with --int8, compressed as in that release:

    python scripts/detector/export_yolo26_coreml.py models/yolo/yolo26l.pt --imgsz 1280
    python scripts/detector/export_yolo26_coreml.py models/yolo/yolo26l.pt --imgsz 640x384 --int8

for DetectorModel.yolo26l1280 and DetectorModel.yolo26lWide, the app's. The outline of a long jump's
landing (boxes with mask coefficients [1, 300, 38] and prototypes [1, 32, 96, 96]):

    python scripts/detector/export_yolo26_coreml.py models/yolo/yolo26l-seg.pt --imgsz 384

coremltools 9.0 cannot convert under numpy >= 2.3 ("only 0-dimensional arrays can be converted
to Python scalars"). On 2026-12-22 it ran with numpy 2.2.6, torch 2.7.0, ultralytics 8.4.103,
coremltools 9.0 (a venv with --system-site-packages over the pose_eval env, plus coremltools).
"""

import argparse
import shutil
from pathlib import Path

from ultralytics import YOLO


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("weights", type=Path)
    parser.add_argument("--imgsz", default="1280", help="side of a square, or WIDTHxHEIGHT")
    parser.add_argument("--int8", action="store_true")
    args = parser.parse_args()
    width, _, height = args.imgsz.partition("x")
    exported = Path(YOLO(str(args.weights)).export(
        format="coreml", imgsz=[int(height or width), int(width)], half=not args.int8, int8=args.int8,
        nms=False, batch=1, device="cpu",
    ))
    target = exported.with_name(f"{args.weights.stem}_{args.imgsz}.mlpackage")
    if target.exists():
        shutil.rmtree(target)
    exported.rename(target)
    print(f"wrote {target}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
