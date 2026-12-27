#!/usr/bin/env bash
# The 2D speed check on the iPad. Start it on the Mac the iPad is connected to; the Mac only
# builds and installs BenchApp and fetches the result, every analysis runs on the iPad.
#
#   scripts/fixed_run/ipad_speed_check.sh
#
# BenchApp runs one fixed video in turns with maxInFlight 1 and 3, compares every run's 2D with
# what the iPad gave before the change (cases/993af419_ipad.json) and writes a summary, which is
# printed here and kept in ~/fixed_run/ipad_checks/.
#
# Settings (environment): DEVICE, VIDEO, OUT, SERVER, PORT, SERVER_VIDEO.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
CASE="$REPO/scripts/fixed_run/cases/993af419_ipad.json"
DEVICE="${DEVICE:-00008122-001910622279801C}"   # iPad (3)
VIDEO="${VIDEO:-$HOME/fixed_run/cam1.mp4}"
OUT="${OUT:-$HOME/fixed_run/ipad_checks}"
SERVER="${SERVER:-jeter@140.116.177.158}"
PORT="${PORT:-9227}"
SERVER_VIDEO="${SERVER_VIDEO:-/home/jeter/running-analysis-backend/data/run_sessions/a294e593-9e2f-4ce5-b768-1217eb31fd58/993af419-4f4b-436f-b42d-be127c3e9f79/cam1.mp4}"
APP_ID=com.runneranalysis.BenchApp
WAIT_SECONDS="${WAIT_SECONDS:-300}"

stop() { echo "停止：$1" >&2; exit 1; }

stamp="$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUT" "$(dirname "$VIDEO")"
log="$OUT/$stamp.log"

# Runs one step, its output in the log only.
step() {
  local what="$1"; shift
  echo "$what"
  "$@" >>"$log" 2>&1 || { tail -n 25 "$log" >&2; stop "$what 失敗，完整紀錄在 $log"; }
}

for model in rtmpose_l_halpe26_mixb yolo26l; do
  [[ -d "$REPO/Sources/RunnerPoseKit/Resources/$model.mlpackage" ]] \
    || stop "Mac 上沒有模型 Sources/RunnerPoseKit/Resources/$model.mlpackage"
done
[[ -f "$VIDEO" ]] || step "下載固定影片" scp -P "$PORT" "$SERVER:$SERVER_VIDEO" "$VIDEO"
want="$(sed -n 's/.*"video_sha256": "\([0-9a-f]*\)".*/\1/p' "$CASE")"
[[ "$(shasum -a 256 "$VIDEO" | cut -d' ' -f1)" == "$want" ]] || stop "$VIDEO 不是固定影片"

build="$REPO/.build/bench-app"
step "編譯 BenchApp（第一次要幾分鐘）" xcodebuild -project "$REPO/BenchApp/BenchApp.xcodeproj" \
  -scheme BenchApp -configuration Release -destination generic/platform=iOS -derivedDataPath "$build" build
step "安裝到 iPad" xcrun devicectl device install app --device "$DEVICE" \
  "$build/Build/Products/Release-iphoneos/BenchApp.app"

put() {
  xcrun devicectl device copy to --device "$DEVICE" --domain-type appDataContainer \
    --domain-identifier "$APP_ID" --source "$1" --destination "Documents/$2"
}
step "把影片放進 iPad" put "$VIDEO" speed_check.mp4
step "把標準答案放進 iPad" put "$CASE" speed_check.json

result="speed_check_$stamp.txt"
step "在 iPad 上開始檢查" xcrun devicectl device process launch --device "$DEVICE" --terminate-existing \
  "$APP_ID" speed-check "$result"

echo "iPad 分析中，請讓 App 留在畫面上"
until xcrun devicectl device copy from --device "$DEVICE" --domain-type appDataContainer \
  --domain-identifier "$APP_ID" --source "Documents/$result" --destination "$OUT/$result" >>"$log" 2>&1 \
  && [[ -s "$OUT/$result" ]]; do
  (( SECONDS_WAITED = ${SECONDS_WAITED:-0} + 3 ))
  (( SECONDS_WAITED < WAIT_SECONDS )) || stop "等了 $WAIT_SECONDS 秒還沒有結果，看 iPad 畫面上「速度檢查」寫什麼"
  sleep 3
done

printf '\n==== 結果\n'
cat "$OUT/$result"
printf '\n\n存在 %s\n' "$OUT/$result"
! grep -q '^沒過\|^停止' "$OUT/$result"
