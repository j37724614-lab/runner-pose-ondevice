#!/usr/bin/env bash
# One command on the Mac: the whole Local engine on the fixed video with the fixed anchors, then
# the backend's Compare against the same Server run.
#
#   scripts/fixed_run/mac_fixed_run.sh                           # run + Compare on the server
#   scripts/fixed_run/mac_fixed_run.sh --no-compare              # run only (no network)
#   scripts/fixed_run/mac_fixed_run.sh --detector yolo26l_1280   # another person detector
#   scripts/fixed_run/mac_fixed_run.sh --max-in-flight 1         # sequential 2D, the pipelining reference
#   scripts/fixed_run/mac_fixed_run.sh --pose-model rtmpose_mobileone_s4_halpe26_r6   # another 2D model
#   scripts/fixed_run/mac_fixed_run.sh --detect-every 2          # detect every 2nd frame
#
# 1. swift run LocalFixedRun: builds the request as the iPad app does, runs RunnerAnalysisEngine
#    (the app's running 2D unless told otherwise, leg fix, MotionAGFormer 3D, speed, gait), writes the result bundle to
#    ~/fixed_run/runs/<time>/ and prints Local's steps next to Server's.
# 2. copies the bundle to the server (~/fixed_runs/<time>/) and runs compare_with_server.py there:
#    the backend's own Compare code on the Server session (read only) and this bundle.
#
# Settings: CASE, VIDEO, RUNS from the environment; for Compare also SERVER, PORT, SERVER_REPO and
# SERVER_PYTHON in local.env (see local.env.example).
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
CASE="${CASE:-$REPO/scripts/fixed_run/cases/37d03be0.json}"
VIDEO="${VIDEO:-$HOME/fixed_run/cam1.mp4}"
RUNS="${RUNS:-$HOME/fixed_run/runs}"
COMPARE=1
EXTRA=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-compare) COMPARE=0; shift ;;
    --detector) EXTRA+=(--detector "$2"); shift 2 ;;
    --max-in-flight) EXTRA+=(--max-in-flight "$2"); shift 2 ;;
    --pose-model) EXTRA+=(--pose-model "$2"); shift 2 ;;
    --detect-every) EXTRA+=(--detect-every "$2"); shift 2 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done

if [[ "$COMPARE" == 1 ]]; then
  LOCAL="$REPO/scripts/fixed_run/local.env"
  [[ -f "$LOCAL" ]] || { echo "Missing $LOCAL: copy local.env.example and fill it in." >&2; exit 1; }
  source "$LOCAL"
fi

if [[ ! -f "$VIDEO" ]]; then
  echo "The fixed video is not at $VIDEO. Copy it once (see scripts/fixed_run/README.md)." >&2
  exit 1
fi

stamp="$(date +%Y%m%d-%H%M%S)"
out="$RUNS/$stamp"
mkdir -p "$out"
cd "$REPO"
swift run -c release LocalFixedRun --case "$CASE" --video "$VIDEO" --out "$out" ${EXTRA[@]+"${EXTRA[@]}"} 2>&1 \
  | tee "$out/run.log"

bundle="$(find "$out" -mindepth 1 -maxdepth 1 -type d ! -name '.*' | head -n 1)"
if [[ -z "$bundle" ]]; then
  echo "No result bundle in $out (see $out/run.log)." >&2
  exit 1
fi
if [[ "$COMPARE" == 0 ]]; then
  echo "Skipped Compare. Bundle: $bundle"
  exit 0
fi

remote="fixed_runs/$stamp"
ssh -p "$PORT" "$SERVER" "mkdir -p ~/fixed_runs"
scp -P "$PORT" -q -r "$bundle" "$SERVER:$remote"
ssh -p "$PORT" "$SERVER" \
  "$SERVER_PYTHON -W ignore $SERVER_REPO/scripts/fixed_run/compare_with_server.py ~/$remote --case $SERVER_REPO/scripts/fixed_run/cases/$(basename "$CASE")" \
  | tee "$out/compare.log"
