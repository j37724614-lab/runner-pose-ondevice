# RunnerAnalysisKit resources

Place the production MotionAGFormer Core ML package here on the Mac:

```text
MotionAGFormerSmall81.mlpackage
```

The expected interface is fixed by Step 17:

- input `pose2d_input`: float32 `[1, 81, 17, 3]`
- output `pose3d_output`: float32 `[1, 81, 17, 3]`
- H36M17 joint order
- iOS 16 minimum deployment target
- fp32 compute precision, loaded on CPU only (`MotionAGFormerComputeUnits.default`): the fp16
  `models-v1` package returned NaN on the iPad's Neural Engine (2026-12-21)
- deterministic package hash (sorted file SHA-256 list):
  `5aa1edd08f3e4bc6c4cd8f07ee5e7bb911fadf45435ccf06e8d07ce74774440b`

The model package is ignored by Git. `scripts/fetch_models.sh --scales l` uses the cached package or the local conversion artifact (`report/motionagformer_coreml/small_ap3d_fp32/model.mlpackage`); the `models-v3` release asset is not published yet. It verifies the package hash before staging. If the package is missing from the app, the manifest records a skipped `pose3d` stage and a degraded result. See the [model staging guide](../../../models/README.md).
