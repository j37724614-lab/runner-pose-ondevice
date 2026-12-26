"""Server's pass-1 tracks of stored jumps and the runner it follows, for RunnerTrackChoiceTests.

    python dump_runner_choice_fixture.py <runner-analysis-pipeline> <out dir> <session folder>...

Each camera of each session (its analysis_job.json holds the calibration) becomes one JSON file:
everyone ByteTrack followed on every frame, and the boxes core/tracking picks from them.
"""

import json
import sys
from pathlib import Path


def dump(pipeline, out, sessions):
    sys.path.insert(0, str(pipeline))
    from core import tracking
    from core.pipeline import tracking_step
    from core.pipeline.orchestration import _tracking_camera_configs

    tracking.PRESCAN_ENABLED = True
    model = tracking_step._load_and_warm_up_tracking_model(None)
    for session in sessions:
        cameras = json.loads((session / "analysis_job.json").read_text())["config"]["cameras"]
        front = 0 if len(cameras) == 2 else None
        for index, entry in enumerate(_tracking_camera_configs(cameras, front)):
            document = _camera(tracking, tracking_step, model, entry)
            path = out / f"{session.name[:8]}_cam{index + 1}.json"
            path.write_text(json.dumps(document, separators=(",", ":")))
            print("##", path.name, len(document["frames"]), "frames, chosen", len(document["chosen"]),
                  "of", len({track[0] for _, tracks in document["frames"] for track in tracks}), "people")


def _camera(tracking, tracking_step, model, entry):
    cameras = [tracking.build_camera_from_entry(entry)]
    captures = tracking_step._open_video_captures(cameras)
    fps = captures[0].get(5)  # CAP_PROP_FPS
    ranges = tracking.run_temporal_prescan(cameras)  # None: the whole video
    rows, cache = tracking.collect_all_detections(captures, cameras, model, frame_ranges_by_cam=ranges)
    document = {
        "fps": fps,
        # what score_and_select_runners measures coverage against
        "range_frames": sum(end - start + 1 for start, end in ranges[0])
        if ranges
        else max(row["frame_idx"] for row in rows) + 1,
        "start_line": entry.get("start_line"),
        "end_line": entry.get("end_line"),
        "frames": [
            [frame, [[t["track_id"], t["bx1"], t["by1"], t["bx2"], t["by2"]] for t in tracks]]
            for (_, frame), tracks in sorted(cache.items())
        ],
    }
    tracking.merge_track_handovers(cache, rows, range(1), fps=fps)
    tracking.orient_cameras_along_run(rows, cameras, [entry], frame_ranges_by_cam=ranges)
    chosen, _ = tracking.score_and_select_runners(rows, cameras, frame_ranges_by_cam=ranges)
    tracking.stitch_target_id(cache, chosen, fps=fps)
    document["chosen"] = [
        [frame, [t["bx1"], t["by1"], t["bx2"], t["by2"]]]
        for (_, frame), tracks in sorted(cache.items())
        for t in tracks
        if t["track_id"] == chosen[0]
    ]
    return document


if __name__ == "__main__":
    pipeline, out, *sessions = map(Path, sys.argv[1:])
    out.mkdir(parents=True, exist_ok=True)
    dump(pipeline.resolve(), out.resolve(), [session.resolve() for session in sessions])
