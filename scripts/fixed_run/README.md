# Fixed run

The whole Local engine on one fixed video with fixed anchors, on the Mac, compared with the
same Server run. Every run starts from identical inputs, so a change in the numbers comes from
the code, not from a new recording or hand-clicked anchors.

The case `cases/37d03be0.json` is session 37d03be0: cam1.mp4 (sha256 `a2ec352d…`, 1280x720,
24 fps, the runner runs right to left), six anchors over 20 m x 2.64 m, and Server's steps and
summary for that session. `make_case.py` writes a case from any running session (it reads the
backend database and the session folder, and writes nothing there).

## Once, on the Mac

The repo is public, so the device ID and the server's login and paths are in
`scripts/fixed_run/local.env`, which git ignores. Copy `local.env.example` to that name and fill it
in. The video is not in the repo either; copy it from the server:

```sh
source scripts/fixed_run/local.env
mkdir -p ~/fixed_run
scp -P "$PORT" "$SERVER:$SERVER_VIDEO" ~/fixed_run/cam1.mp4
```

The models must be where the app build finds them: `rtmpose_mobileone_s4_halpe26_r6.mlpackage`,
`rtmpose_l_halpe26_mixb.mlpackage` and the YOLO26 packages in `Sources/RunnerPoseKit/Resources/`, `MotionAGFormerSmall81.mlpackage` in
`Sources/RunnerAnalysisKit/Resources/`. Without the 3D package the run says `3D OFF` and skips 3D.

## Every time

```sh
scripts/fixed_run/mac_fixed_run.sh               # run, then Compare on the server
scripts/fixed_run/mac_fixed_run.sh --no-compare  # run only
```

It prints the stage times, Local's summary and steps next to Server's, and (with Compare) the
metrics the Compare screen shows. Everything stays in `~/fixed_run/runs/<time>/`: the result
bundle, `run.log` and `compare.log`; the server keeps its copy in `~/fixed_runs/<time>/` with
`comparison.json`.

On 2026-12-22 the Mac's 2D (Mac mini, Neural Engine) was identical to iPad (3)'s on all 78 frames
with joints, so the accuracy numbers stand for the iPad's. The stage times do not: time on the
iPad.

Since 2026-12-28 a run without options uses the app's running defaults, MobileOne-S4 detecting every
2nd frame. For numbers to set against older runs, add
`--pose-model rtmpose_l_halpe26_mixb --detect-every 1`.

`--pose-model ID` and `--detect-every N` run the same analysis with another 2D model or fewer
detections; `--detector yolo26l` with the square detector input, which the app only uses for video
that is not 16:9. `scripts/fixed_run/detect_every_check.sh` analyses the video in full on the Mac with
Mix B and MobileOne-S4 at every frame and every 2nd, after timing the 2D stage on the iPad
(`ipad_model_check.sh`: the app's settings for long jump and for running, each with both detector
inputs; `ipad_model_check.sh pose-gpu detector-gpu` instead compares both models on the Neural Engine
with one of them on the GPU); given a folder of videos with their cases it checks those instead of the fixed video.

## Speed check on the iPad

```sh
scripts/fixed_run/ipad_speed_check.sh
```

Started on the Mac the iPad is connected to: it installs BenchApp, puts the video and
`cases/993af419_ipad.json` on the iPad and starts the check there. BenchApp runs the 2D stage ten
times, in turns with `maxInFlight` 1 and 3, and compares every run's 2D with what iPad (3) gave on
2026-12-22. The summary is printed and kept in `~/fixed_run/ipad_checks/`; 開始速度檢查 in the app
repeats it without the Mac.
