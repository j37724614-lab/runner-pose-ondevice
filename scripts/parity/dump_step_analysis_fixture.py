"""Record Server's step analysis on its own session inputs, for ServerStepAnalysisTests.

For each Server session folder given, this reads (never writes) the inputs Server's gait stage
used -- sequential_tracked/input_2D/keypoints.npz (cleaned body 2D), foot_keypoints.npz (heel and
big toe after Server's leg correction), <video>_offsets.npz and the cameras of analysis_job.json,
turned around as run_direction.json says -- and runs runner-analysis-pipeline core/steps on them
as the pipeline does for a run: detect_steps per camera, labels across cameras, then
correct_steps (contact selection, high-contact reselection) and measure_steps (homography passes).
It first checks the result against the session's own cam1_step_events.csv.

Writes Tests/RunnerAnalysisKitTests/Fixtures/step_analysis/cases.json: per session the ankle
rows, foot contacts, cameras, fps and Server's step events.

    python scripts/parity/dump_step_analysis_fixture.py \
        --pipeline ~/runner-analysis-pipeline SESSION_DIR [SESSION_DIR ...]
"""

from __future__ import annotations

import argparse
import copy
import csv
import json
import math
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
OUT = REPO / "Tests" / "RunnerAnalysisKitTests" / "Fixtures" / "step_analysis" / "cases.json"
EVENT_FIELDS = (
    "seq_frame", "orig_frame", "cam", "foot", "ankle_x", "ankle_y", "contact_joint", "contact_x",
    "contact_y", "contact_valid", "world_x_m", "world_y_m", "step_length_m",
    "homography_lateral_valid", "homography_y_interpolated", "contact_rejection_reason",
    "contact_selection_reason",
)


def number(value):
    if value is None or value == "":
        return None
    value = float(value)
    return value if math.isfinite(value) else None


def plain(value):
    if isinstance(value, bool) or value is None or isinstance(value, str):
        return value
    if hasattr(value, "item"):
        value = value.item()
    if isinstance(value, float):
        return value if math.isfinite(value) else None
    return value


def server_cameras(session: Path):
    from core.tracking.run_direction import reverse_run_direction

    config = json.loads((session / "analysis_job.json").read_text())["config"]
    cameras = copy.deepcopy(config["cameras"])
    report_path = session / "run_direction.json"
    if report_path.exists():
        report = json.loads(report_path.read_text())
        for entry in report.get("cameras", []):
            if entry.get("reversed"):
                reverse_run_direction(cameras[int(entry["camera"]) - 1])
    return config, cameras


def run_case(session: Path):
    from core.camera_time import camera_fps_list, fps_for_camera
    from core.steps.analyze import _StepStrideAnalyzer, StepStrideAnalysisRequest
    from core.steps.calibration import _build_sequential_calibrations
    from core.steps.records import load_ankle_positions, load_foot_contact_positions
    from core.steps.refresh import StepAnalysisRefreshRequest, _mean_step_length_m, correct_steps, measure_steps
    from core.steps.touchdown import _inherit_foot_labels_across_cameras, add_global_cadence

    config, cameras = server_cameras(session)
    if (config.get("running_long_jump") or {}).get("enabled"):
        raise ValueError("a long jump: Server measures its steps in a further stage")
    config = {**config, "cameras": cameras}
    stem = Path(cameras[0]["video_path"]).stem
    keypoints = session / "sequential_tracked" / "input_2D" / "keypoints.npz"
    foot = session / "sequential_tracked" / "input_2D" / "foot_keypoints.npz"
    offsets = session / f"{stem}_offsets.npz"
    fps_by_camera = camera_fps_list(cameras)
    ankle_rows = load_ankle_positions(str(keypoints), str(offsets), fps_by_camera)
    calibrations = _build_sequential_calibrations(cameras, config)
    analyzer = _StepStrideAnalyzer(StepStrideAnalysisRequest(config=config, output_dir=str(session)))
    events = analyzer._detect_steps_by_camera(ankle_rows, calibrations, fps_by_camera)
    events.sort(key=lambda event: int(event["seq_frame"]))
    events = _inherit_foot_labels_across_cameras(events)
    detected = [dict(event) for event in events]
    steps = correct_steps(StepAnalysisRefreshRequest(
        step_analysis={"step_events": events}, config=config, output_dir="/nonexistent",
        keypoints_npz=str(keypoints), offsets_npz=str(offsets), foot_npz=str(foot),
    ))
    measure_steps(steps)
    for index, event in enumerate(steps.events, start=1):
        event["step_index"] = index
    cadence = add_global_cadence(steps.events, steps.ankle_rows)
    foot_contacts = load_foot_contact_positions(str(foot), str(offsets))
    return {
        "name": session.name[:8],
        "cameras": [
            {key: camera.get(key) for key in ("homography_src_points", "homography_dst_world",
                                              "start_line", "end_line", "distance_m")}
            for camera in cameras
        ],
        "distance_m": config.get("distance_m"),
        "fps": [fps_for_camera(fps_by_camera, index) for index in range(len(cameras))],
        "ankle_rows": [{key: plain(value) for key, value in row.items()} for row in ankle_rows],
        "foot_contacts": {
            str(seq): {side: {joint: {k: plain(v) for k, v in point.items()} for joint, point in joints.items()}
                       for side, joints in per_side.items()}
            for seq, per_side in foot_contacts.items()
        },
        "detected": [{"seq_frame": int(e["seq_frame"]), "foot": e["foot"]} for e in detected],
        "events": [{key: plain(event.get(key)) for key in EVENT_FIELDS} for event in steps.events],
        "rejected": [{key: plain(event.get(key)) for key in EVENT_FIELDS} for event in steps.rejected_events],
        "average_step_length_m": _mean_step_length_m(steps.events),
        "average_cadence_spm": cadence,
    }


def check_against_session(case, session: Path) -> list[str]:
    stem = Path(json.loads((session / "analysis_job.json").read_text())["config"]["cameras"][0]["video_path"]).stem
    stored = list(csv.DictReader(open(session / f"{stem}_step_events.csv")))
    problems = []
    if len(stored) != len(case["events"]):
        problems.append(f"{len(case['events'])} events, session has {len(stored)}")
    for mine, theirs in zip(case["events"], stored):
        for key in ("seq_frame", "foot", "contact_joint"):
            if str(mine[key]) != theirs[key]:
                problems.append(f"seq {mine['seq_frame']} {key}: {mine[key]} vs {theirs[key]}")
        for key in ("contact_x", "world_x_m", "step_length_m"):
            a, b = number(mine[key]), number(theirs[key])
            if (a is None) != (b is None) or (a is not None and abs(a - b) > 1e-6):
                problems.append(f"seq {mine['seq_frame']} {key}: {a} vs {b}")
    return problems


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--pipeline", type=Path, default=Path.home() / "runner-analysis-pipeline")
    parser.add_argument("sessions", type=Path, nargs="+")
    args = parser.parse_args()
    sys.path.insert(0, str(args.pipeline))

    cases = []
    for session in args.sessions:
        try:
            case = run_case(session)
        except Exception as error:  # a session without gait inputs (long jump, failed run)
            print(f"{session.name[:8]}: skipped ({type(error).__name__}: {error})")
            continue
        problems = check_against_session(case, session)
        lengths = [e["step_length_m"] for e in case["events"]]
        reasons = sorted({part.split(":")[0] for e in case["events"] + case["rejected"]
                          for part in str(e["contact_rejection_reason"] or "").split(";") if part}
                         | {"reselected" for e in case["events"] if "high_vs" in str(e["contact_selection_reason"])}
                         | {"opposite" for e in case["events"] if "opposite_side" in str(e["contact_selection_reason"])})
        print(f"{case['name']}: {len(case['cameras'])} cam, {len(case['events'])} steps, "
              f"{len(case['rejected'])} rejected, matches session csv: {not problems}, {reasons}")
        for problem in problems[:5]:
            print("   ", problem)
        if problems:
            continue
        cases.append(case)
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(json.dumps({"source": "runner-analysis-pipeline core/steps", "cases": cases},
                              separators=(",", ":")) + "\n")
    print(f"wrote {len(cases)} cases to {OUT.relative_to(REPO)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
