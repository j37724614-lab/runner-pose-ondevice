# Resources — Core ML models (not in git)

`.mlpackage` files are large binaries and are `.gitignore`d. Place them here **on the Mac**
before `swift build` / opening BenchApp.

From the repository root, run `scripts/fetch_models.sh --scales l` to stage HRNet and the default YOLO26L package here. Use `--scales l x` to also stage YOLO26X for BenchApp. The script caches downloads under `models/`. See the [model staging guide](../../../models/README.md) for release assets and local fallbacks.

| File | Source | Notes |
|---|---|---|
| `HRNetRunnerWholeBody23.mlpackage` | `runner-analysis-pipeline/models/coreml/` | the trained model; FP16. Optionally also `HRNetRunnerWholeBody23FP32.mlpackage` (`--precision float32`) for the §07 three-way accuracy split |
| `yolo26n.mlpackage` | [yolo-ios-app v8.3.0 release](https://github.com/ultralytics/yolo-ios-app/releases/tag/v8.3.0) `yolo26n.mlpackage.zip` | detector candidate |
| `yolo26s.mlpackage` | same release, `yolo26s.mlpackage.zip` | detector candidate |
| `yolo26m.mlpackage` | same release, `yolo26m.mlpackage.zip` | detector candidate |
| `yolo26l.mlpackage` | same release, `yolo26l.mlpackage.zip` | detector candidate — default |
| `yolo26x.mlpackage` | same release, `yolo26x.mlpackage.zip` | detector candidate — high-accuracy benchmark |
| `yolo26l_640x384.mlpackage` | `scripts/detector/export_yolo26_coreml.py models/yolo/yolo26l.pt --imgsz 640x384 --int8` | the app's detector for 16:9 video (`DetectorModel.yolo26lWide`) |
| `yolo26l-seg_384.mlpackage` | `scripts/detector/export_yolo26_coreml.py models/yolo/yolo26l-seg.pt --imgsz 384` | the runner's outline around a long jump's landing (`RunnerSegmenter`) |
| `yolo26l_1280.mlpackage` | `scripts/detector/export_yolo26_coreml.py models/yolo/yolo26l.pt --imgsz 1280` | detector candidate — Server's 1280 input (`DetectorModel.yolo26l1280`) |

```bash
# from the release page, per scale:
curl -L -o yolo26n.mlpackage.zip \
  https://github.com/ultralytics/yolo-ios-app/releases/download/v8.3.0/yolo26n.mlpackage.zip
unzip yolo26n.mlpackage.zip -d .
```

BenchApp can run the detector scales staged before the build. `YOLO26Detector` loads those packages through `UltralyticsYOLO` on iOS. Vision is also available as a comparison detector.

## `PoseModels/` — 2D pose model specs (in git)

JSON descriptions of the 2D pose models the app can run (input size, output kind, keypoint
mapping, Core ML package name). Copied from `runner-analysis-pipeline/core/pose_models/specs/`
by `scripts/pose_models/sync_pose_specs.py` — edit them in the pipeline, not here. See
the [2D model tooling guide](../../../scripts/pose_models/README.md).
