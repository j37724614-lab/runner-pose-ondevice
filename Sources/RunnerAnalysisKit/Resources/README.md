# RunnerAnalysisKit resources

Place the production MotionAGFormer Core ML package here on the Mac:

```text
MotionAGFormerLarge243.mlpackage
```

The expected interface is fixed by Step 17:

- input `pose2d_input`: float32 `[1, 243, 17, 3]`
- output `pose3d_output`: float32 `[1, 243, 17, 3]`
- H36M17 joint order
- iOS 16 minimum deployment target
- fp32 compute precision, loaded on CPU only (`MotionAGFormerComputeUnits.default`): the fp16
  `models-v1` package returned NaN on the iPad's Neural Engine (2026-12-21)
- deterministic package hash (sorted file SHA-256 list):
  `552ea02e1227507d3a576c82a4b974961539d3f826de08b05b8ed87c07931a15`

The model package is ignored by Git. `scripts/fetch_models.sh --scales l` uses the cached package or downloads the `models-v2` asset, with the local conversion artifact as a fallback. It verifies the package hash before staging. If the package is missing from the app, the manifest records a skipped `pose3d` stage and a degraded result. See the [model staging guide](../../../models/README.md).
