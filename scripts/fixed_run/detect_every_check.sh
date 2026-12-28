#!/usr/bin/env bash
# Detecting every 2nd frame against every frame, with Mix B and MobileOne-S4. Start it on the Mac.
#
#   scripts/fixed_run/detect_every_check.sh            # the fixed video
#   scripts/fixed_run/detect_every_check.sh FOLDER     # FOLDER/<name>/{cam1.mp4,case.json,ipad_case.json}
#
# For each video:
# 1. The 2D stage's time on the iPad with the app's settings and both detector inputs, if it is
#    connected and unlocked (ipad_model_check.sh).
# 2. The whole Local analysis on this Mac in the four combinations (mac_fixed_run.sh): steps,
#    stride and angles.
# The results are copied to the server, in ~/fixed_runs/every2_<time>/.
#
# Settings: scripts/fixed_run/local.env, as ipad_model_check.sh.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
[[ -f "$HERE/local.env" ]] && source "$HERE/local.env"
S4=rtmpose_mobileone_s4_halpe26_r6
runs="$HOME/fixed_run/every2_$(date +%Y%m%d-%H%M%S)"

# check NAME VIDEO CASE IPAD_CASE; NAME "" is the fixed video, with the scripts' own files.
check() {
  local out="$runs${1:+/$1}"
  mkdir -p "$out/ipad"
  printf '\n================ %s\n' "${1:-固定影片}"
  if [[ -n "$1" ]]; then export VIDEO="$2"; fi
  env ${1:+CASE="$4"} OUT="$out/ipad" "$HERE/ipad_model_check.sh" \
    || echo "iPad 這部分沒有完成，先繼續跑 Mac 的完整分析" >&2
  if [[ -e "$out/ipad/installed" ]]; then export INSTALLED=1; fi  # the next videos use the same app
  [[ -d "$HERE/../../Sources/RunnerPoseKit/Resources/$S4.mlpackage" ]] || { echo "停止：沒有下載到 $S4" >&2; exit 1; }
  local model every
  for model in rtmpose_l_halpe26_mixb "$S4"; do
    for every in 1 2; do
      printf '\n######## %s %s，每 %s 幀找人\n' "$1" "$model" "$every"
      env ${1:+CASE="$3"} RUNS="$out/${model}_every$every" \
        "$HERE/mac_fixed_run.sh" --no-compare --pose-model "$model" --detect-every "$every"
    done
  done
}

if [[ $# -eq 0 ]]; then
  check "" "" "" ""
else
  folder="$(cd "$1" && pwd)"
  for case in "$folder"/*/case.json; do
    dir="$(dirname "$case")"
    check "$(basename "$dir")" "$dir/cam1.mp4" "$dir/case.json" "$dir/ipad_case.json"
  done
fi

ssh -p "$PORT" "$SERVER" "mkdir -p ~/fixed_runs"
scp -P "$PORT" -q -r "$runs" "$SERVER:fixed_runs/"
printf '\n完成，結果在伺服器的 ~/fixed_runs/%s\n' "$(basename "$runs")"
