# testdata

Git-ignored except this file, `.gitkeep`s, and `prescan_reference/**/*.json`.

```
videos/                     3–5 fixed source clips (規劃書 §05 P0). NOT clipped.
prescan_reference/<scale>/  <video>_valid_ranges.json  — S0 parity baseline per detector scale
manifest.json               clip list + properties + which conditions each covers
longjump/                   recorded Server cases for LongJumpKit parity (ignored)
```

## manifest.json template

```json
{
  "videos": [
    {
      "file": "meet_2026_lane4.mp4",
      "resolution": [1920, 1080],
      "fps": 60,
      "duration_s": 42.0,
      "conditions": ["side-on", "bright", "single runner", "moderate motion blur"],
      "notes": "prescan on n/s/m/l kept ~0.55"
    }
  ],
  "prescan_params_source": "running-analysis-backend config as of <date>",
  "prescan_params": { "stride": 15, "conf": 0.45, "min_height": 40, "buffer_sec": 0.5, "max_gap_sec": 1.0 }
}
```

The example lists Swift defaults. For Server parity, record the actual backend settings and the parameters used to generate each reference. `scripts/parity/make_prescan_reference.py` currently fixes both buffer and max gap at one second, so its output needs a matching Swift config to compare ranges directly.

For the jump corpus, see [LongJumpKit validation](../docs/longjump_on_device.md#怎麼驗證).
