#!/usr/bin/env bash
# Test for fetch_models.sh: staging copies only the requested YOLO scale, the wide detector and the
# landing outline model into the package Resources/ and removes stale ones. Runs in a temp copy of the repo layout.
#   scripts/test_fetch_models_stage.sh
set -euo pipefail

SOURCE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT

mkdir -p \
  "$TEST_ROOT/scripts" \
  "$TEST_ROOT/models/coreml/rtmpose_l_halpe26_mixb.mlpackage/Data/com.apple.CoreML/weights" \
  "$TEST_ROOT/models/coreml/rtmpose_mobileone_s4_halpe26_r6.mlpackage/Data/com.apple.CoreML/weights" \
  "$TEST_ROOT/Sources/RunnerPoseKit/Resources/HRNetRunnerWholeBody23.mlpackage" \
  "$TEST_ROOT/models/coreml/MotionAGFormerSmall81.mlpackage" \
  "$TEST_ROOT/Sources/RunnerAnalysisKit/Resources/MotionAGFormerLarge243.mlpackage" \
  "$TEST_ROOT/models/yolo/yolo26l.mlpackage" \
  "$TEST_ROOT/models/yolo/yolo26l_640x384.mlpackage" \
  "$TEST_ROOT/models/yolo/yolo26l-seg_384.mlpackage" \
  "$TEST_ROOT/Sources/RunnerPoseKit/Resources/yolo26x.mlpackage" \

cp "$SOURCE_ROOT/scripts/fetch_models.sh" "$TEST_ROOT/scripts/fetch_models.sh"
for id in rtmpose_l_halpe26_mixb rtmpose_mobileone_s4_halpe26_r6; do
  printf 'manifest' > "$TEST_ROOT/models/coreml/$id.mlpackage/Manifest.json"
  printf 'weights' > "$TEST_ROOT/models/coreml/$id.mlpackage/Data/com.apple.CoreML/weights/weight.bin"
done
printf 'old' > "$TEST_ROOT/Sources/RunnerPoseKit/Resources/HRNetRunnerWholeBody23.mlpackage/model"
printf 'motion' > "$TEST_ROOT/models/coreml/MotionAGFormerSmall81.mlpackage/model"
printf 'old' > "$TEST_ROOT/Sources/RunnerAnalysisKit/Resources/MotionAGFormerLarge243.mlpackage/model"
printf 'large' > "$TEST_ROOT/models/yolo/yolo26l.mlpackage/model"
printf 'manifest' > "$TEST_ROOT/models/yolo/yolo26l_640x384.mlpackage/Manifest.json"
printf 'manifest' > "$TEST_ROOT/models/yolo/yolo26l-seg_384.mlpackage/Manifest.json"
printf 'stale' > "$TEST_ROOT/Sources/RunnerPoseKit/Resources/yolo26x.mlpackage/model"

motion_hash="$({
  cd "$TEST_ROOT/models/coreml/MotionAGFormerSmall81.mlpackage"
  find . -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256
} | shasum -a 256 | awk '{print $1}')"

MOTIONAGFORMER_SHA256="$motion_hash" \
  "$TEST_ROOT/scripts/fetch_models.sh" --scales l >/dev/null

staged_yolo="$(
  find "$TEST_ROOT/Sources/RunnerPoseKit/Resources" \
    -maxdepth 1 -type d -name 'yolo26*.mlpackage' \
    -exec basename {} \; | LC_ALL=C sort | paste -sd ' ' -
)"

if [[ "$staged_yolo" != "yolo26l-seg_384.mlpackage yolo26l.mlpackage yolo26l_640x384.mlpackage" ]]; then
  printf 'expected only yolo26l-seg_384, yolo26l and yolo26l_640x384; got: %s\n' "${staged_yolo:-(none)}" >&2
  exit 1
fi

test -d "$TEST_ROOT/Sources/RunnerPoseKit/Resources/rtmpose_l_halpe26_mixb.mlpackage"
test -d "$TEST_ROOT/Sources/RunnerPoseKit/Resources/rtmpose_mobileone_s4_halpe26_r6.mlpackage"
test ! -e "$TEST_ROOT/Sources/RunnerPoseKit/Resources/HRNetRunnerWholeBody23.mlpackage"
test -d "$TEST_ROOT/Sources/RunnerAnalysisKit/Resources/MotionAGFormerSmall81.mlpackage"
test ! -e "$TEST_ROOT/Sources/RunnerAnalysisKit/Resources/MotionAGFormerLarge243.mlpackage"
printf 'PASS: model staging contains Mix B, MobileOne-S4, only the selected YOLO scale, the wide detector and the outline model, no HRNet and only the small 3D model\n'
