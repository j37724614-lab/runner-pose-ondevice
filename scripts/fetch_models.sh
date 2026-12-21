#!/usr/bin/env bash
#
# fetch_models.sh — gather every Core ML model RunnerPoseKit / BenchApp load at
# runtime into ./models/, then stage them into Sources/RunnerPoseKit/Resources/.
#
# Models are large binaries and are .gitignore'd (規劃書 §02, Resources/README.md).
# This script is the reproducible way to get them onto a fresh checkout — run it
# once on the Mac before `swift build` / opening BenchApp, or on Linux to refresh
# the ./models staging copy.
#
#   scripts/fetch_models.sh                 # stage Mix B, MotionAGFormer and YOLO26l
#   scripts/fetch_models.sh --no-stage      # only populate ./models/
#   scripts/fetch_models.sh --scales l x    # explicitly stage these YOLO scales
#
# The 2D model is always RTMPose-L Halpe26 Mix B, the Server's checkpoint. It is
# converted locally and copied to models/coreml/ first (scripts/pose_models/README.md).
# HRNet is no longer staged; a staged copy left from an older run is removed.
#
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODELS_DIR="$REPO_ROOT/models"
RES_DIR="$REPO_ROOT/Sources/RunnerPoseKit/Resources"
ANALYSIS_RES_DIR="$REPO_ROOT/Sources/RunnerAnalysisKit/Resources"
SERVER_PIPELINE_ROOT="${RUNNER_ANALYSIS_PIPELINE_ROOT:-$REPO_ROOT/../runner-analysis-pipeline}"

# ---- config -----------------------------------------------------------------
YOLO_RELEASE="v8.3.0"
YOLO_BASE_URL="https://github.com/ultralytics/yolo-ios-app/releases/download/${YOLO_RELEASE}"
# Production defaults to YOLO26l. Other scales remain available for explicit
# benchmark runs, but are never staged implicitly into the shipping app.
YOLO_SCALES=(l)

MOTIONAGFORMER_RELEASE_TAG="${MOTIONAGFORMER_RELEASE_TAG:-models-v2}"
MOTIONAGFORMER_URL="${MOTIONAGFORMER_URL:-https://github.com/j37724614-lab/runner-pose-ondevice/releases/download/${MOTIONAGFORMER_RELEASE_TAG}/MotionAGFormerLarge243.mlpackage.zip}"
MOTIONAGFORMER_SRC="${MOTIONAGFORMER_SRC:-$REPO_ROOT/report/motionagformer_coreml/large_h36m_fp32/model.mlpackage}"
# models-v2: fp32 (compute_precision FLOAT32). The models-v1 package was fp16 and returned NaN on device.
MOTIONAGFORMER_SHA256="${MOTIONAGFORMER_SHA256:-552ea02e1227507d3a576c82a4b974961539d3f826de08b05b8ed87c07931a15}"

# ---- args -----------------------------------------------------------------
STAGE=1
while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-stage) STAGE=0; shift ;;
    --scales) shift; YOLO_SCALES=(); while [[ $# -gt 0 && "$1" != --* ]]; do YOLO_SCALES+=("$1"); shift; done ;;
    # Older instructions pass --pose-model mixb; Mix B is the only 2D model now.
    --pose-model)
      if [[ "${2:-}" != mixb ]]; then
        echo "invalid pose model: ${2:-} (only mixb is supported; HRNet was removed)" >&2; exit 2
      fi
      shift 2 ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

for scale in "${YOLO_SCALES[@]}"; do
  case "$scale" in
    n|s|m|l|x) ;;
    *) echo "invalid YOLO scale: $scale (expected n, s, m, l, or x)" >&2; exit 2 ;;
  esac
done

log() { printf '\033[1;34m•\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!\033[0m %s\n' "$*" >&2; }

package_sha256() {
  local package="$1"
  (
    cd "$package"
    find . -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256
  ) | shasum -a 256 | awk '{print $1}'
}

mkdir -p "$MODELS_DIR/coreml" "$MODELS_DIR/yolo"

# ---- RTMPose-L Halpe26 Mix B (PoseModels/rtmpose_l_halpe26_mixb.json) -----
MIXB_DST="$MODELS_DIR/coreml/rtmpose_l_halpe26_mixb.mlpackage"
if [[ ! -f "$MIXB_DST/Manifest.json" || ! -f "$MIXB_DST/Data/com.apple.CoreML/weights/weight.bin" ]]; then
  warn "Mix B package missing or incomplete: $MIXB_DST"
  warn "Convert the Server checkpoint first (scripts/pose_models/README.md)."
  exit 1
fi

# ---- MotionAGFormer large/H36M, fixed 243-frame Core ML package -----------
MOTIONAGFORMER_DST="$MODELS_DIR/coreml/MotionAGFormerLarge243.mlpackage"
motionagformer_ok=0
if [[ -d "$MOTIONAGFORMER_DST" && "$(package_sha256 "$MOTIONAGFORMER_DST")" != "$MOTIONAGFORMER_SHA256" ]]; then
  log "MotionAGFormer large/243: cached package is another version; replacing it with $MOTIONAGFORMER_RELEASE_TAG"
  rm -rf "$MOTIONAGFORMER_DST"
fi
if [[ -d "$MOTIONAGFORMER_DST" ]]; then
  log "MotionAGFormer large/243: already present"
  motionagformer_ok=1
elif [[ -n "$MOTIONAGFORMER_URL" ]]; then
  log "MotionAGFormer large/243: downloading $MOTIONAGFORMER_URL"
  tmp="$(mktemp -d)"
  if curl -fL --progress-bar -o "$tmp/motionagformer.zip" "$MOTIONAGFORMER_URL"; then
    unzip -q "$tmp/motionagformer.zip" -d "$MODELS_DIR/coreml/"
    [[ -d "$MOTIONAGFORMER_DST" ]] && motionagformer_ok=1
  else
    warn "  download failed (Release asset not published yet?) — trying local copy"
  fi
  rm -rf "$tmp"
fi
if [[ "$motionagformer_ok" -eq 0 && -d "$MOTIONAGFORMER_SRC" ]]; then
  log "MotionAGFormer large/243: copying from $MOTIONAGFORMER_SRC"
  rm -rf "$MOTIONAGFORMER_DST"
  cp -R "$MOTIONAGFORMER_SRC" "$MOTIONAGFORMER_DST"
  motionagformer_ok=1
fi
if [[ "$motionagformer_ok" -eq 1 ]]; then
  actual_sha256="$(package_sha256 "$MOTIONAGFORMER_DST")"
  if [[ "$actual_sha256" != "$MOTIONAGFORMER_SHA256" ]]; then
    warn "MotionAGFormer package hash mismatch"
    warn "  expected: $MOTIONAGFORMER_SHA256"
    warn "  actual:   $actual_sha256"
    exit 1
  fi
  log "MotionAGFormer large/243: hash verified"
else
  warn "MotionAGFormer large/243 not obtained. Set MOTIONAGFORMER_URL=<zip> or MOTIONAGFORMER_SRC=<path to .mlpackage>"
fi

# ---- YOLO26 detector candidates (S0 + S2, DetectorModel.yolo26{n,s,m,l,x}) --
# iOS-ready .mlpackage from ultralytics/yolo-ios-app — NOT the same as the
# ultralytics `.pt` weights used by scripts/parity/make_prescan_reference.py.
for s in "${YOLO_SCALES[@]}"; do
  name="yolo26${s}"
  dst="$MODELS_DIR/yolo/${name}.mlpackage"
  if [[ -d "$dst" ]]; then
    log "YOLO $name: already present"
    continue
  fi
  url="${YOLO_BASE_URL}/${name}.mlpackage.zip"
  log "YOLO $name: downloading $url"
  tmp="$(mktemp -d)"
  if curl -fL --progress-bar -o "$tmp/${name}.zip" "$url"; then
    unzip -q "$tmp/${name}.zip" -d "$MODELS_DIR/yolo/"
  else
    warn "  download failed — get ${name}.mlpackage.zip manually from"
    warn "  https://github.com/ultralytics/yolo-ios-app/releases/tag/${YOLO_RELEASE}"
  fi
  rm -rf "$tmp"
done

# ---- stage into the SwiftPM resource dir -----------------------------------
if [[ "$STAGE" -eq 1 ]]; then
  mkdir -p "$RES_DIR" "$ANALYSIS_RES_DIR"
  log "staging into $RES_DIR"
  # Resources are an allowlist, not an append-only cache. SwiftPM copies every
  # top-level resource it finds, so an old benchmark scale would otherwise add
  # tens of MiB to the app even when Config selects YOLO26l.
  find "$RES_DIR" -maxdepth 1 -type d -name 'yolo26*.mlpackage' -exec rm -rf {} +
  rm -rf "$RES_DIR/HRNetRunnerWholeBody23.mlpackage"
  rm -rf "$RES_DIR/rtmpose_l_halpe26_mixb.mlpackage"
  cp -R "$MIXB_DST" "$RES_DIR/"
  for s in "${YOLO_SCALES[@]}"; do
    src="$MODELS_DIR/yolo/yolo26${s}.mlpackage"
    [[ -d "$src" ]] && cp -R "$src" "$RES_DIR/"
  done
  if [[ -d "$MOTIONAGFORMER_DST" ]]; then
    log "staging MotionAGFormer large/243 into $ANALYSIS_RES_DIR"
    rm -rf "$ANALYSIS_RES_DIR/MotionAGFormerLarge243.mlpackage"
    cp -R "$MOTIONAGFORMER_DST" "$ANALYSIS_RES_DIR/MotionAGFormerLarge243.mlpackage"
  else
    warn "MotionAGFormer large/243 is unavailable; Step 17 will be skipped"
  fi
  log "staged: $(cd "$RES_DIR" && ls -d ./*.mlpackage 2>/dev/null | tr '\n' ' ')"
fi

# ---- summary --------------------------------------------------------------
echo
log "models/ contents:"
find "$MODELS_DIR" -maxdepth 2 \( -name '*.mlpackage' -o -name '*.pt' \) | sort | sed 's/^/    /'
echo
log "done. Next: swift build  (Mac only)"
