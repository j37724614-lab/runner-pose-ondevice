#!/usr/bin/env bash
# The app's 2D and Server's model on every frame, each as it is and with one thing changed, on the iPad.
# Start it on the Mac the iPad is connected to; the Mac fetches the S4 and the wide detector packages
# from the server, builds and installs BenchApp and fetches the result, every analysis runs on the iPad.
#
#   scripts/fixed_run/ipad_model_check.sh [COMPARISON...]
#
#   detector-input  the detector's square input, and its wide one (without arguments: this one)
#   pose-gpu        both models on the Neural Engine, and the pose model on the GPU
#   detector-gpu    both models on the Neural Engine, and the detector on the GPU
#
# BenchApp runs the speed check's fixed video in the four combinations (three timed runs each, order
# rotated; a case with "long_jump": true as a jump, with either model) and writes a summary: the 2D
# time, each model's time with and without the other running, the chips Core ML plans to use, and how far
# the lower-body joints move. The summary and every 2D (JSON) are kept in ~/fixed_run/ipad_checks/.
# Every comparison is a launch of its own: compiling a model for the GPU can abort the app, and then the
# next comparison still runs.
#
# Settings, from the environment or scripts/fixed_run/local.env (git-ignored; this repo is public,
# so no device IDs or addresses in tracked files):
#   DEVICE        the iPad (`xcrun devicectl list devices`)
#   SERVER, PORT  login and SSH port of the server with the models and the video
#   SERVER_REPO   this repo on the server (the Core ML packages are in its models/)
#   SERVER_VIDEO  the fixed video on the server
# and optionally VIDEO and CASE (another video and its lines), OUT, WAIT_SECONDS, and INSTALLED=1
# when this same BenchApp is on the iPad already (no download, build or install).
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
CASE="${CASE:-$REPO/scripts/fixed_run/cases/993af419_ipad.json}"
LOCAL="$REPO/scripts/fixed_run/local.env"
[[ -f "$LOCAL" ]] && source "$LOCAL"
VIDEO="${VIDEO:-$HOME/fixed_run/cam1.mp4}"
OUT="${OUT:-$HOME/fixed_run/ipad_checks}"
APP_ID=com.runneranalysis.BenchApp
WAIT_SECONDS="${WAIT_SECONDS:-900}"
STILL_SECONDS=180  # no new step for this long: the app is gone (loading a model takes the longest)
FETCHED=(coreml/rtmpose_mobileone_s4_halpe26_r6 yolo/yolo26l_640x384)

stop() { echo "停止：$1" >&2; exit 1; }

for name in DEVICE SERVER PORT SERVER_REPO SERVER_VIDEO; do
  [[ -n "${!name:-}" ]] || stop "沒有設定 $name：寫在 $LOCAL（例如 : \"\${$name:=...}\"），或在指令前面設定"
done

[[ $# -gt 0 ]] || set -- detector-input
for comparison in "$@"; do
  case "$comparison" in
    detector-input|pose-gpu|detector-gpu) ;;
    *) stop "不認得的比較 $comparison（可用 detector-input、pose-gpu、detector-gpu）" ;;
  esac
done

stamp="$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUT" "$(dirname "$VIDEO")"
log="$OUT/model_check_$stamp.log"

# Runs one step, its output in the log only.
step() {
  local what="$1"; shift
  echo "$what"
  "$@" >>"$log" 2>&1 || { tail -n 25 "$log" >&2; stop "$what 失敗，完整紀錄在 $log"; }
}

resources="$REPO/Sources/RunnerPoseKit/Resources"
for model in rtmpose_l_halpe26_mixb yolo26l; do
  [[ -d "$resources/$model.mlpackage" ]] || stop "Mac 上沒有模型 Sources/RunnerPoseKit/Resources/$model.mlpackage"
done
# Always fetched again: a newer checkpoint is converted under the same name.
if [[ -z "${INSTALLED:-}" ]]; then
  for model in "${FETCHED[@]}"; do
    rm -rf "$resources/$(basename "$model").mlpackage"
    step "從伺服器下載 $(basename "$model")" scp -r -P "$PORT" "$SERVER:$SERVER_REPO/models/$model.mlpackage" "$resources/"
  done
fi
[[ -f "$VIDEO" ]] || step "下載固定影片" scp -P "$PORT" "$SERVER:$SERVER_VIDEO" "$VIDEO"
want="$(sed -n 's/.*"video_sha256": "\([0-9a-f]*\)".*/\1/p' "$CASE")"
[[ "$(shasum -a 256 "$VIDEO" | cut -d' ' -f1)" == "$want" ]] || stop "$VIDEO 不是固定影片"

if [[ -z "${INSTALLED:-}" ]]; then
  build="$REPO/.build/bench-app"
  step "編譯 BenchApp（第一次要幾分鐘）" xcodebuild -project "$REPO/BenchApp/BenchApp.xcodeproj" \
    -scheme BenchApp -configuration Release -destination generic/platform=iOS -derivedDataPath "$build" build
  step "安裝到 iPad" xcrun devicectl device install app --device "$DEVICE" \
    "$build/Build/Products/Release-iphoneos/BenchApp.app"
  touch "$OUT/installed"  # detect_every_check.sh: no need to build again, even if the check fails
fi

put() {
  xcrun devicectl device copy to --device "$DEVICE" --domain-type appDataContainer \
    --domain-identifier "$APP_ID" --source "$1" --destination "Documents/$2"
}
fetch() {
  xcrun devicectl device copy from --device "$DEVICE" --domain-type appDataContainer \
    --domain-identifier "$APP_ID" --source "Documents/$1" --destination "$OUT/$1"
}
step "把影片放進 iPad" put "$VIDEO" speed_check.mp4
step "把影片的起終點線放進 iPad" put "$CASE" speed_check.json

# compare COMPARISON: one launch; fails when the app wrote no result or stopped on an error.
compare() {
  local result="model_check_${stamp}_$1" now="" last="" waited=0 still=0
  step "在 iPad 上開始比較 $1" xcrun devicectl device process launch --device "$DEVICE" --terminate-existing \
    "$APP_ID" model-check "$result" "$1"
  echo "iPad 分析中（每種組合跑 5 次，約 2～5 分鐘），請讓 App 留在畫面上"
  until fetch "$result.txt" >>"$log" 2>&1 && [[ -s "$OUT/$result.txt" ]]; do
    fetch "$result.step" >>"$log" 2>&1 || true
    now="$(cat "$OUT/$result.step" 2>/dev/null || true)"
    if [[ "$now" == "$last" ]]; then (( still += 5 )); else still=0; last="$now"; fi
    (( waited += 5 ))
    if (( still >= STILL_SECONDS || waited >= WAIT_SECONDS )); then
      echo "$1 沒有結果：停在「${last:-還沒開始}」，App 可能當掉了，看 iPad 畫面" >&2
      return 1
    fi
    sleep 5
  done
  rm -f "$OUT/$result.step"
  fetch "${result}_2d.json" >>"$log" 2>&1 || echo "（沒有拿到 2D 檔 ${result}_2d.json）"

  printf '\n==== 結果 %s\n' "$1"
  cat "$OUT/$result.txt"
  printf '\n\n存在 %s\n' "$OUT/$result.txt"
  ! grep -q '^停止' "$OUT/$result.txt"
}

failed=0
for comparison in "$@"; do compare "$comparison" || failed=1; done
exit "$failed"
