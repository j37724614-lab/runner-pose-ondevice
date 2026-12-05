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
- deterministic package hash (sorted file SHA-256 list):
  `a8acff3fa52397272e5ff21625d02cce80957931f9e455a7653031b4ec43c007`

The model package is ignored by Git. `scripts/fetch_models.sh --scales l` uses the cached package or downloads the `models-v1` asset, with the local conversion artifact as a fallback. It verifies the package hash before staging. If the package is missing from the app, the manifest records a skipped `pose3d` stage and a degraded result. See the [model staging guide](../../../models/README.md).
