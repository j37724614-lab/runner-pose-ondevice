# RunnerPoseKit test fixtures

The SimCC fixture is tracked under `simcc/`, Server's crop of random pixels under `bilinear_crop/` (`scripts/parity/dump_bilinear_crop_fixture.py`). Generate real HRNet fixtures on a machine with a working `runner-analysis-pipeline` and its PyTorch/HRNet environment.

```bash
cd runner-pose-ondevice
python scripts/parity/dump_parity_fixtures.py \
  --pipeline-root ../runner-analysis-pipeline \
  --video ../runner-analysis-pipeline/MotionAGFormer/demo/video/IMG_0033.MOV \
  --cases scripts/parity/parity_cases.example.json \
  --out Tests/RunnerPoseKitTests/Fixtures
```

Each fixture `<name>` is:

| file | content |
|---|---|
| `<name>.crop.png` | 288×384 RGB crop the model saw |
| `<name>.heatmap.f32` | raw little-endian float32, shape `[23, 96, 72]`, row-major |
| `<name>.geometry.json` | `frame_size, bbox, center, scale, forward_affine_crop[6], inverse_affine_heatmap[6]` |
| `<name>.keypoints.json` | expected `23 × [x, y, score]` in **original frame pixels** (`get_final_preds_dark`) |
| `manifest.json` | list of fixtures |

Geometry and DarkPose parity checks that require real HRNet fixtures are bypassed when there are no `*.geometry.json` fixture cases. Check the test output to confirm that the cases ran when reporting parity.

Acceptance: `DarkPoseParityTests` per-joint error < **0.5 px** vs these fixtures.
