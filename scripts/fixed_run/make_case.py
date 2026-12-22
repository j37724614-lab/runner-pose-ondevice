"""Write a fixed-run case: one Server session's video, anchors and results, for LocalFixedRun.

Reads (never writes) the backend database and the Server session folder:
- the video row's six (or four) anchors, exactly as the app sent them for that session;
- the video's sha256, so a fixed run refuses any other file;
- Server's steps (cam1_step_events.csv) and summary (analysis_result.json) as the baseline.

Writes scripts/fixed_run/cases/<session[:8]>.json. The video itself is not in the repo: copy it to
the Mac once (see scripts/fixed_run/README.md).

    python scripts/fixed_run/make_case.py SERVER_SESSION_DIR [--db running.db]
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import sqlite3
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
DEFAULT_DB = Path.home() / "running-analysis-backend" / "running-analysis-backend" / "running.db"


def number(value):
    return float(value) if value not in (None, "") else None


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("session", type=Path, help="Server session folder: data/run_sessions/<runner>/<session>")
    parser.add_argument("--db", type=Path, default=DEFAULT_DB)
    args = parser.parse_args()

    session = args.session.resolve()
    session_id = session.name
    with sqlite3.connect(f"file:{args.db}?mode=ro", uri=True) as db:
        rows = db.execute(
            "select camera_index, video_path, anchors from video where run_session_id = ? order by camera_index",
            (session_id.replace("-", ""),),
        ).fetchall()
    if len(rows) != 1:
        raise SystemExit(f"{session_id}: {len(rows)} videos; a fixed run takes one running camera")
    camera_index, video_path, anchors_json = rows[0]
    anchors = json.loads(anchors_json)
    if len(anchors) not in (4, 6):
        raise SystemExit(f"{session_id}: {len(anchors)} anchors; the app sends 4 or 6")
    world = [(a["world_x_m"], a["world_y_m"]) for a in anchors]
    total = world[1][0] - world[0][0]
    left_to_mid = world[4][0] - world[0][0] if len(anchors) == 6 else total / 2
    runway_width = world[3][1] - world[0][1]

    video = Path(video_path)
    config = json.loads((session / "analysis_job.json").read_text())["config"]
    if (config.get("running_long_jump") or {}).get("enabled"):
        raise SystemExit(f"{session_id}: a long jump; a fixed run is a running trial")
    result = json.loads((session / "analysis_result.json").read_text())["result_fields"]
    steps = list(csv.DictReader((session / f"{video.stem}_step_events.csv").open()))

    case = {
        "name": session_id[:8],
        "video": {
            "file_name": video.name,
            "sha256": sha256(video),
            "camera_index": camera_index,
            "rotation_degrees": 0,
        },
        "analysis_kind": "running",
        # As the app sends them (running-analysis-frontend local_analysis_adapter.dart).
        "anchors": {
            "points": [[a["x"], a["y"]] for a in anchors],
            "left_to_mid_distance_m": left_to_mid,
            "mid_to_right_distance_m": total - left_to_mid,
            "runway_width_m": runway_width,
        },
        "kinematics_policy": {
            "speed_mode": "auto",
            "butterworth_cutoff_hz": 3.5,
            "flat_interpolation_epsilon_m": 0.001,
            "lane_width_m": runway_width,
        },
        "include_overlays": False,
        "server": {
            "session_dir": str(session),
            "total_time_s": result.get("total_time"),
            "average_speed_mps": result.get("avg_velocity"),
            "average_step_length_m": result.get("avg_step_length"),
            "average_cadence_spm": number(steps[0]["avg_cadence_spm"]) if steps else None,
            "steps": [
                {
                    "source_frame": int(row["orig_frame"]),
                    "foot": row["foot"],
                    "contact_joint": row["contact_joint"],
                    "world_x_m": number(row["world_x_m"]),
                    "step_length_m": number(row["step_length_m"]),
                }
                for row in steps
            ],
        },
    }
    out = REPO / "scripts" / "fixed_run" / "cases" / f"{case['name']}.json"
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(case, indent=2, ensure_ascii=False) + "\n")
    print(f"wrote {out.relative_to(REPO)}: {len(steps)} Server steps, video sha256 {case['video']['sha256'][:16]}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
