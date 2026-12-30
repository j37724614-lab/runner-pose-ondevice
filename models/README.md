# models/ — Core ML model staging area

Local staging copy of every model that `RunnerPoseKit` / `BenchApp` load. **Only this
README is tracked in git** — the model binaries are `.gitignore`d (規劃書 §02).

Populate with:

```bash
scripts/fetch_models.sh --scales l    # stage YOLO26L (square and wide input), MobileOne-S4, Mix B and MotionAGFormer
scripts/fetch_models.sh --scales l x  # include YOLO26X for a BenchApp comparison
scripts/fetch_models.sh --scales l --no-stage   # only fill ./models/
```

## Where the binaries live

| model | hosted at | how `fetch_models.sh` gets it |
|---|---|---|
| YOLO26 | ultralytics/yolo-ios-app v8.3.0 release | download |
| MotionAGFormer small/81 | the Server's `motionagformer-s-ap3d` checkpoint, converted in fp32; meant for **GitHub Release** `models-v3` (not published yet), asset `MotionAGFormerSmall81.mlpackage.zip` | download and verify the package hash; falls back to local `MOTIONAGFORMER_SRC` (`report/motionagformer_coreml/small_ap3d_fp32/model.mlpackage`) |
| RTMPose-L Halpe26 Mix B | local conversion of the Server's Mix B epoch 12 checkpoint | copy `rtmpose_l_halpe26_mixb.mlpackage` to `models/coreml/`, the script stops if it is missing |
| MobileOne-S4 Halpe26 (round 6) | local conversion of the student trained from Mix B | copy `rtmpose_mobileone_s4_halpe26_r6.mlpackage` to `models/coreml/`, the script stops if it is missing |

To publish / refresh the model Release assets:

```bash
cd models/coreml
zip -r MotionAGFormerSmall81.mlpackage.zip MotionAGFormerSmall81.mlpackage
# web UI:  github.com/j37724614-lab/runner-pose-ondevice/releases/new  (tag models-v3, attach the zip)
# or gh: gh release upload models-v3 MotionAGFormerSmall81.mlpackage.zip --clobber
```

Use `HRNET_RELEASE_TAG` and `MOTIONAGFORMER_RELEASE_TAG` to select asset versions. Update the expected `MOTIONAGFORMER_SHA256` when the package changes.

## What the code loads

| File | Loaded by | Source | Size |
|---|---|---|---|
| `coreml/HRNetRunnerWholeBody23.mlpackage` | [HRNetRunner](../Sources/RunnerPoseKit/PoseModel/HRNet/HRNetRunner.swift) (`resourceName`) — S4 pose | our `runner-analysis-pipeline` (`scripts/tools/convert_hrnet_to_coreml.py`, FP16, iOS 15+) | ~122 MB |
| `coreml/HRNetRunnerWholeBody23.conversion.json` | contract reference (joint order, I/O shapes) — see `RunnerPose.swift`, `OutputSchemaTests.swift` | same | 1 KB |
| `yolo/yolo26{n,s,m,l,x}.mlpackage` | `Sources/RunnerPoseKit/Pipeline/PersonDetector.swift` (`YOLO26Detector`: Core ML through Vision, decoded by `YOLOEnd2EndDecoder`) — S0 prescan + S2 gate | [ultralytics/yolo-ios-app v8.3.0 release](https://github.com/ultralytics/yolo-ios-app/releases/tag/v8.3.0), `yolo26<scale>.mlpackage.zip` (COCO detect, INT8, 640, NMS-free) | local package sizes vary by scale; x≈54 MB |
| `yolo/yolo26l_640x384.mlpackage` | `YOLO26Detector` as `DetectorModel.yolo26lWide` — the app's detector for 16:9 video; `yolo26l` takes every other shape | `scripts/detector/export_yolo26_coreml.py models/yolo/yolo26l.pt --imgsz 640x384 --int8` (INT8 as the release, NMS-free); `fetch_models.sh` stops if it is missing | 25 MB |
| `yolo/yolo26l-seg_384.mlpackage` | [RunnerSegmenter](../Sources/RunnerPoseKit/Outline/RunnerSegmenter.swift) — the runner's outline around a long jump's landing, from the pit camera | `scripts/detector/export_yolo26_coreml.py models/yolo/yolo26l-seg.pt --imgsz 384` (fp16, NMS-free); `fetch_models.sh` stops if it is missing | 54 MB |
| `yolo/yolo26l_1280.mlpackage` | `YOLO26Detector` as `DetectorModel.yolo26l1280` (not the default) — the input size Server detects at | `scripts/detector/export_yolo26_coreml.py models/yolo/yolo26l.pt --imgsz 1280` (fp16, 1280 x 1280, NMS-free) | 48 MB |
| `coreml/MotionAGFormerSmall81.mlpackage` | `Sources/RunnerAnalysisKit/Pipeline/MotionAGFormer3DProcessor.swift` — Step 17 3D | small/AP3D conversion, `compute_precision` FP32 (`motionagformer_coreml_spike.py --variant small_ap3d --precision fp32`), `[1,81,17,3]`, runs on CPU only | ~20 MB |
| `yolo/yolo26{n,s,m,l,x}.pt` | `scripts/parity/make_prescan_reference.py` (Linux tooling, `ultralytics.YOLO`) — **not** an iOS model | ultralytics assets (also mirrored in `runner-analysis-pipeline/models/`) | 5–114 MB |

`yolo26x` is included as a high-accuracy BenchApp candidate because `yolo26l` can miss
the runner in difficult frames. It is heavier on ANE, so the production default remains
`yolo26l` until the same-video accuracy and performance comparison is complete.

The input size matters more than the scale. Session 37d03be0 (runner about 60 x 95 px in a
1280 x 720 frame), PyTorch, mean IoU with Server's boxes: L@640 0.744 (the device gave 0.742),
X@640 0.763, L@1280 0.792, X@1280 0.801; frame 86 scored 0.47 / 0.43 / 0.86 / 0.85.
Those are raw detector boxes. Server's boxes are ByteTrack Kalman boxes; through the same
tracker (Local's ByteTracker since this note) L@640 reaches 0.887 and L@1280 0.945.

A 16:9 frame is as large in the 640 x 384 input as in the 640 x 640 one, which only pads it more
(51.9 instead of 86.4 GFLOPs). Both packages, run op by op on Linux over 1641 frames of the Server's
63 stored cameras (2026-12-28), against Server's boxes: runner missed 82 times by the square one and 77
by the wide one, mean IoU 0.80 for both on running and on long jump; their boxes differ by 0.1 % of the
runner's height (median; 99 %: 3 %). With their tracked boxes and the Server's skeletons and rules, 15
stored jumps measured 0.2 cm apart (median; the most 7.4 cm), and as far from the Server's own result:
4.5 cm on average with the square one, 5.1 cm with the wide one.

## Notes

- The **`.pt`** files and the **`.mlpackage`** files are different artifacts. `.pt` =
  PyTorch weights for the desktop parity scripts; `.mlpackage` = compiled Core ML for
  the phone. Do not feed one where the other is expected.
- The script stages MobileOne-S4, Mix B and YOLO into `Sources/RunnerPoseKit/Resources/` and MotionAGFormer into `Sources/RunnerAnalysisKit/Resources/`. SwiftPM copies each top-level resource separately to preserve the structure of each `.mlpackage`.
- Use `--scales l` explicitly for a single-detector build. The staging change in the working tree clears older YOLO packages from the resource folder before copying the selected scales. Cached packages under `models/yolo/` remain available for later benchmarks.
- The app's 2D model is MobileOne-S4; Mix B, Server's model, is there to compare with. HRNet is no longer fetched or staged, and a staged copy from an older run is removed. `--pose-model mixb` is still accepted for older instructions. The converted package is local and needs to be copied to the Mac before building. See the [Mix B conversion and verification guide](../scripts/pose_models/README.md#正式伺服器-mix-b).
