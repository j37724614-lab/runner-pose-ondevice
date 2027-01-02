"""Record the server's long-jump analysis call by call, as parity fixtures for LongJumpKit.

LongJumpKit (Sources/LongJumpKit) is the Swift port of runner-analysis-pipeline core/longjump/.
This script runs the server's own ``analyse_long_jump`` on real attempts and records the arguments
and return value of every function the port mirrors, so each Swift function can be checked on the
exact inputs the server saw, and the whole analysis end to end.

    export LD_LIBRARY_PATH=$CONDA_PREFIX/lib:$TENSORRT_LIB_DIR   # as start_backend.sh does
    /home/jeter/.conda/envs/yolo_new/bin/python \
        scripts/longjump/dump_longjump_fixtures.py [--only gt_03]

The analysis runs the way a phone can run it: on the poses, the first frame, the pit calibration, the
operator's take-off line and the runner's outlines (``landing_filmed=False``, as in the server's
early_result.py).  The outlines are made here once per attempt by the server's segmentation model, which
needs TensorRT; the script stops when TensorRT cannot be imported.

Cases:
  gt_NN_*       the 27 jumps of the 16Pro CVAT ground truth (4K; no pit calibration, so no
                distance): pose from the latest ``longjump_gt_eval run`` (--gt-run), first frame
                from the cut segment;
  session_XXXX  older backend long-jump sessions (1080p, with the pit calibration rebuilt from the
                backend database by scripts.eval.rebuild_backend_configs, read only);
  stored_XXXX   every long jump the backend still has the analysis job of;
  <case>~WHAT   the same attempt changed so that rarer rules decide: mirrored, in dusk colours, with a
                line drawn by hand or taken from the board, with disturbed poses or outlines.  Only
                their results are recorded, not the calls.

Output (gitignored, ~2 GB): testdata/longjump/
  index.json                      cases + pipeline commit
  outlines/<case>.json            the runner's outlines (kept between runs)
  <case>/case.json                inputs, pit calibration, per-track signals
  <case>/pose/keypoints_2d.json   the pose input
  <case>/longjump/runner_outlines.json
  <case>/first_frame.bgr          raw BGR bytes of the first video frame (width x height x 3)
  <case>/calls.json               every recorded call: {"fn", "args", "result", "after"}
  <case>/result.json              analyse_long_jump's return value (internal "_" keys included, but not
                                  "_overlay", which the phone does not make)
  <case>/early.json               with a pit: the same jump as the server gets it from a phone (float
                                  boxes, frames without a detection) and what early_result.py makes of it
  <case>/first_frame.nv12         the first frame of a <case> that is no variant, as the decoder gives it

Encoding: NaN / inf are "nan" / "inf" / "-inf"; a PoseTrack is {"$track": n} (the first n
frames of the case's full track); a full-frame mask is {"$mask": {"width", "height", "runs":
[[row, start, end), ...]]}}; the first frame is {"$image": "first_frame"}; dataclasses carry
"$type"; PitHomography is {"$type": "PitHomography", calibration, matrix, rms_m, x_range}.

Pipeline location: $RUNNER_ANALYSIS_PIPELINE_ROOT, else ../runner-analysis-pipeline.
"""

from __future__ import annotations

import argparse
import copy
import dataclasses
import functools
import inspect
import json
import math
import os
import shutil
import subprocess
import sys
from concurrent.futures import ProcessPoolExecutor
from multiprocessing import get_context
from pathlib import Path

import numpy as np

REPO_ROOT = Path(__file__).resolve().parents[2]
OUT_DEFAULT = REPO_ROOT / "testdata" / "longjump"
GT_RUN_DEFAULT = Path.home() / "runner-eval" / "longjump_gt" / "current"
GT_SEGMENTS = Path.home() / "runner-eval" / "longjump_gt" / "segments"
CONFIG_WORK = Path.home() / "runner-eval" / "longjump_port"
BACKEND_DATA = Path.home() / "running-analysis-backend" / "data" / "run_sessions"
BACKEND_SESSIONS = ("9b749ffa", "a8ed164a", "38576b6e", "78215c73", "afb6775c", "3217001b")

# module -> functions whose calls are recorded.  Calls go through module globals, so every
# core.longjump module that imported one of these names gets the recording wrapper too.
RECORDED = {
    "core.longjump.detection": (
        "load_pose_track_from_keypoints",
        "find_trim_end",
        "pit_side_of",
        "detect_board",
        "fit_takeoff_line",
        "find_flight",
        "flight_apex",
        "find_sand_landing",
        "board_side_foot_landing",
        "review_sand_landing",
        "_support_run_from_speed",
        "_adaptive_board_contact_from_speed",
        "_select_board_contact_from_speed",
        "find_board_contact",
        "find_toe_off",
        "find_board_contact_with_board",
        "detect_jump_events",
        "takeoff_foot",
        "white_mask",
        "red_runway_mask",
        "gray_world",
        "detect_board_color_corrected",
    ),
    "core.longjump.takeoff_board": (
        "confirmed_board",
        "board_row_width_px",
        "assess_takeoff",
        "find_partial_board",
        "assess_partial_takeoff",
        "_check_board_line_against_pit",
    ),
    "core.longjump.pit_homography": ("run_axis",),
    "core.longjump.distance": ("measure_distance",),
    "core.longjump.approach": ("foot_contacts", "_add_approach_points", "approach_profile"),
    "core.longjump.failed_attempt": ("airborne_profile", "analyse_failed_attempt"),
    "core.longjump.sand_mark": ("find_sand_mark", "sand_surface_y"),
    "core.longjump.analysis": ("analyse_long_jump",),
}
# Arguments a function changes in place: recorded again after the call ("after").
MUTATED = {
    "_add_approach_points": ("result",),
    "_check_board_line_against_pit": ("result",),
}
# Large intermediate images: only their hash is recorded (the Swift side recomputes it).
HASHED_RESULTS = {"white_mask", "red_runway_mask", "gray_world"}


def pipeline_root() -> Path:
    root = Path(
        os.environ.get(
            "RUNNER_ANALYSIS_PIPELINE_ROOT", REPO_ROOT.parent / "runner-analysis-pipeline"
        )
    )
    if not (root / "core" / "longjump" / "analysis.py").is_file():
        sys.exit(f"pipeline checkout not found at {root}; set RUNNER_ANALYSIS_PIPELINE_ROOT")
    return root


def fnv1a64(data: bytes) -> str:
    h = 0xCBF29CE484222325
    for byte in data:
        h ^= byte
        h = (h * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return f"{h:016x}"


def fnv1a64_rows(array: np.ndarray) -> str:
    """Same as make_unit_fixtures.fnv1a64_rows (LongJumpKit FNV1a64.rows)."""
    rows = np.ascontiguousarray(array, dtype=np.uint8).reshape(array.shape[0], -1)
    h = np.full(rows.shape[0], 0xCBF29CE484222325, dtype=np.uint64)
    prime = np.uint64(0x100000001B3)
    with np.errstate(over="ignore"):
        for column in range(rows.shape[1]):
            h = (h ^ rows[:, column].astype(np.uint64)) * prime
    return fnv1a64(h.astype("<u8").tobytes())


def mask_runs(mask: np.ndarray) -> list:
    runs = []
    rows = np.flatnonzero(np.asarray(mask).any(axis=1))
    for y in rows:
        padded = np.concatenate([[False], np.asarray(mask[y]) != 0, [False]])
        edges = np.flatnonzero(padded[1:] != padded[:-1])
        runs.extend([int(y), int(a), int(b)] for a, b in zip(edges[::2], edges[1::2]))
    return runs


class Recorder:
    """Encodes values and collects the calls of one case."""

    def __init__(self) -> None:
        self.calls: list = []
        self.full_track = None
        self.first_frame: np.ndarray | None = None

    # ---------------------------------------------------------------- encoding
    def encode(self, value):
        from core.longjump.detection import PoseTrack
        from core.longjump.pit_homography import PitHomography

        if value is None or isinstance(value, (str, bool)):
            return value
        if isinstance(value, PoseTrack):
            return {"$track": self._track_prefix(value)}
        if isinstance(value, PitHomography):
            return {
                "$type": "PitHomography",
                "calibration": self.encode(value.calibration),
                "matrix": self.encode(value.matrix),
                "rms_m": self.encode(value.rms_m),
                "x_range": self.encode(value.x_range),
            }
        if dataclasses.is_dataclass(value) and not isinstance(value, type):
            encoded = {"$type": type(value).__name__}
            for field in dataclasses.fields(value):
                encoded[field.name] = self.encode(getattr(value, field.name))
            return encoded
        if isinstance(value, dict):
            return {str(k): self.encode(v) for k, v in value.items()}
        if isinstance(value, (list, tuple)):
            return [self.encode(v) for v in value]
        if isinstance(value, Path):
            return {"$path": str(value)}
        if isinstance(value, np.ndarray):
            return self._encode_array(value)
        if isinstance(value, (np.bool_,)):
            return bool(value)
        if isinstance(value, (np.integer, int)):
            return int(value)
        if isinstance(value, (np.floating, float)):
            value = float(value)
            if math.isnan(value):
                return "nan"
            if math.isinf(value):
                return "inf" if value > 0 else "-inf"
            return value
        if type(value).__name__ == "GivenOutlines":
            return {"$outlines": True}
        raise TypeError(f"cannot encode {type(value).__name__}")

    def _encode_array(self, array: np.ndarray):
        if array.ndim == 3 and array.dtype == np.uint8:
            if (
                self.first_frame is not None
                and array.shape == self.first_frame.shape
                and (array is self.first_frame or np.array_equal(array, self.first_frame))
            ):
                return {"$image": "first_frame"}
            return {"$image": "colour_corrected"}
        if (
            array.ndim == 2
            and array.size > 4096
            and (array.dtype == bool or array.dtype == np.uint8)
        ):
            if array.dtype == np.uint8 and array.max(initial=0) > 1:
                raise TypeError("a non-binary uint8 image reached a recorded call")
            return {
                "$mask": {
                    "width": int(array.shape[1]),
                    "height": int(array.shape[0]),
                    "runs": mask_runs(array),
                }
            }
        return self.encode(array.tolist())

    def _track_prefix(self, track) -> int:
        n = len(track.frames)
        full = self.full_track
        if (
            full is None
            or n > len(full.frames)
            or not (
                np.array_equal(track.frames, full.frames[:n])
                and np.array_equal(track.boxes, full.boxes[:n], equal_nan=True)
                and np.array_equal(track.joints_xy, full.joints_xy[:n], equal_nan=True)
            )
        ):
            raise TypeError("a PoseTrack that is not a prefix of the case's full track")
        return n

    # ---------------------------------------------------------------- wrapping
    def wrap(self, qualname: str, fn):
        signature = inspect.signature(fn)
        name = qualname.rsplit(".", 1)[1]
        recorder = self

        @functools.wraps(fn)
        def wrapper(*args, **kwargs):
            bound = signature.bind(*args, **kwargs)
            bound.apply_defaults()
            entry = {
                "fn": qualname,
                "args": {k: recorder.encode(v) for k, v in bound.arguments.items()},
            }
            result = fn(*bound.args, **bound.kwargs)
            if name == "load_pose_track_from_keypoints":
                recorder.full_track = result
            if name in HASHED_RESULTS:
                entry["result"] = {
                    "$hash": fnv1a64_rows(np.asarray(result, np.uint8)),
                    "count": int(np.count_nonzero(result)),
                }
            else:
                entry["result"] = recorder.encode(result)
            for mutated in MUTATED.get(name, ()):
                entry.setdefault("after", {})[mutated] = recorder.encode(bound.arguments[mutated])
            recorder.calls.append(entry)
            return result

        return wrapper


def install(recorder_ref: list) -> None:
    """Replace every recorded function, in its module and in each core.longjump module that
    imported it, by a wrapper that records into recorder_ref[0]."""
    import importlib

    modules = {name: importlib.import_module(name) for name in RECORDED}
    for extra in ("core.longjump.step_events",):
        modules[extra] = importlib.import_module(extra)
    for module_name, names in RECORDED.items():
        for name in names:
            original = getattr(modules[module_name], name)
            qualname = f"{module_name}.{name}"

            def make(original=original, qualname=qualname):
                @functools.wraps(original)
                def dispatch(*args, **kwargs):
                    recorder = recorder_ref[0]
                    if recorder is None:
                        return original(*args, **kwargs)
                    return recorder.wrap(qualname, original)(*args, **kwargs)

                return dispatch

            wrapper = make()
            for module in list(sys.modules.values()):
                if (
                    getattr(module, "__name__", "").startswith("core.longjump")
                    and getattr(module, name, None) is original
                ):
                    setattr(module, name, wrapper)


# ------------------------------------------------------------------------------- cases


def gt_cases(gt_run: Path) -> list[dict]:
    cases = []
    for jump_dir in sorted(p for p in gt_run.iterdir() if p.is_dir()):
        keypoints = jump_dir / "pose" / "keypoints_2d.json"
        segment = GT_SEGMENTS / f"{jump_dir.name}.mp4"
        if not keypoints.exists() or not segment.exists():
            continue
        number = jump_dir.name.split("跳")[0].replace("第", "")
        cases.append(
            {
                "name": f"gt_{number}_{jump_dir.name.split('_')[-1]}",
                "kind": "gt",
                "source": str(jump_dir),
                "keypoints": keypoints,
                "video": segment,
                "pit": None,
            }
        )
    return cases


def session_cases(pipeline: Path) -> list[dict]:
    configs = CONFIG_WORK / "configs"
    missing = [p for p in BACKEND_SESSIONS if not (configs / f"{p}.json").exists()]
    if missing:
        subprocess.run(
            [
                sys.executable,
                "-m",
                "scripts.eval.rebuild_backend_configs",
                "--sessions",
                *missing,
                "--work",
                str(CONFIG_WORK),
            ],
            cwd=pipeline,
            check=True,
        )
    from scripts.eval.regression_check import session_dir

    cases = []
    for prefix in BACKEND_SESSIONS:
        config = json.loads((configs / f"{prefix}.json").read_text())
        camera = config["cameras"][-1]
        folder = session_dir(prefix)
        cases.append(
            {
                "name": f"session_{prefix}",
                "kind": "session",
                "source": str(folder),
                "keypoints": folder / "pose" / "keypoints_2d.json",
                "video": Path(camera["video_path"]),
                "pit": camera,
            }
        )
    return cases


def stored_cases() -> list[dict]:
    cases = []
    for job in sorted(BACKEND_DATA.glob("*/*/analysis_job.json")):
        config = json.loads(job.read_text())["config"]
        folder = job.parent
        keypoints = folder / "pose" / "keypoints_2d.json"
        if not (config.get("running_long_jump") or {}).get("enabled") or not keypoints.exists():
            continue
        camera = config["cameras"][-1]
        cases.append(
            {
                "name": f"stored_{folder.name[:8]}",
                "kind": "stored",
                "source": str(folder),
                "keypoints": keypoints,
                "video": Path(camera["video_path"]),
                "pit": camera,
            }
        )
    return cases


def track_signals(track) -> dict:
    return {
        "length": len(track.frames),
        "fps": track.fps,
        "bottom_y": track.bottom_y,
        "box_heights": track.box_heights,
        "hip_speed_toward_pit": track.hip_speed_toward_pit(),
        "toe_speed_left": track.toe_center_speed_2d_per_s("left"),
        "toe_speed_right": track.toe_center_speed_2d_per_s("right"),
    }


def load_inputs(case: dict, out: Path) -> dict:
    """What one analysis reads, as plain data a variant can change."""
    from core.longjump.detection import read_first_frame
    from core.longjump.pit_homography import PitCalibration

    document = json.loads(case["keypoints"].read_text())
    cameras = {int(f.get("camera_index", 0)) for f in document["frames"] if f["valid"]}
    camera = max(cameras)
    document["frames"] = [f for f in document["frames"] if int(f.get("camera_index", 0)) == camera]
    outlines = out / "outlines" / f"{case['name']}.json"
    return {
        "document": document,
        "camera_index": camera,
        "video": case["video"],
        "frame": read_first_frame(case["video"]),
        "pit": PitCalibration.from_camera(case["pit"]) if case["pit"] else None,
        "line": (case["pit"] or {}).get("takeoff_line"),
        "outlines": json.loads(outlines.read_text()) if outlines.exists() else None,
    }


def make_outlines(case: dict, out: Path, segmenter) -> None:
    """The runner around the landing, as the phone sends it (given_outlines.py)."""
    from core.longjump.detection import (
        detect_jump_events,
        find_trim_end,
        load_pose_track_from_keypoints,
    )
    from core.longjump.sand_mark import iterate_frames

    path = out / "outlines" / f"{case['name']}.json"
    if path.exists():
        return
    track = load_pose_track_from_keypoints(case["keypoints"])
    track = track.until(find_trim_end(track).end_index)
    events = detect_jump_events(track)
    if events is None or events.sand_landing is None:
        return
    boxes = dict(zip(track.frames.tolist(), track.boxes))
    first, last = events.sand_landing, int(track.frames[-1])
    entries, size = [], None
    for number, image in iterate_frames(case["video"], first - 6, last + 6):
        size = image.shape[:2]
        box = boxes.get(number)
        mask = roi = None
        if box is not None and np.isfinite(box).all():
            roi = segmenter._roi(image, box)
            mask = segmenter.runner_mask(image, box)
        entry = {"frame": number, "roi": list(roi or (0, 0, 0, 0))}
        if mask is not None:
            left, top, right, bottom = roi
            values = np.concatenate([[False], mask[top:bottom, left:right].ravel()])
            edges = np.flatnonzero(values[1:] != values[:-1])
            entry["runs"] = np.diff([0, *edges, len(values) - 1]).tolist()
        entries.append(entry)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps({"width": size[1], "height": size[0], "frames": entries}))


# ------------------------------------------------------------------------------- variants


def mirrored(inputs: dict, _random) -> dict:
    width = inputs["frame"].shape[1]
    for frame in inputs["document"]["frames"]:
        for joint in frame["joints"]:
            if joint["x"] is not None:
                joint["x"] = width - joint["x"]
        box = frame.get("bbox")
        if box:
            box["x1"], box["x2"] = width - box["x2"], width - box["x1"]
    inputs["frame"] = np.ascontiguousarray(inputs["frame"][:, ::-1])
    pit = inputs["pit"]
    if pit is not None:
        points = pit.image_points.copy()
        points[:, 0] = width - points[:, 0]
        # the anchors keep their order: top left, top right, bottom right, bottom left, top, bottom
        order = [1, 0, 3, 2, *range(4, len(points))]
        inputs["pit"] = dataclasses.replace(
            pit, image_points=points[order], world_points=pit.world_points[order]
        )
    if inputs["line"]:
        for point in inputs["line"]["points"]:
            point["x"] = 1 - point["x"]
    for entry in (inputs["outlines"] or {"frames": []})["frames"]:
        left, top, right, bottom = entry["roi"]
        if "runs" in entry:
            mask = np.repeat(np.arange(len(entry["runs"])) % 2 == 1, entry["runs"])
            mask = mask.reshape(bottom - top, right - left)[:, ::-1].ravel()
            edges = np.flatnonzero(np.diff(np.concatenate([[False], mask]).astype(int)))
            entry["runs"] = np.diff([0, *edges, mask.size]).tolist()
        entry["roi"] = [width - right, top, width - left, bottom]
    return inputs


def in_dusk_colours(inputs: dict, random) -> dict:
    gains = np.array([random.uniform(1.0, 1.35), 1.0, random.uniform(0.55, 0.85)]) * 0.8
    inputs["frame"] = np.clip(inputs["frame"] * gains, 0, 255).astype(np.uint8)
    inputs["line"] = None
    return inputs


def without_line(inputs: dict, _random) -> dict:
    inputs["line"] = None
    return inputs


def _line_through_take_off(inputs: dict, random, source: str) -> dict:
    """The board's own edge when there is one, else a line somewhere near the pit's near end."""
    from core.longjump.detection import detect_board, fit_takeoff_line

    height, width = inputs["frame"].shape[:2]
    board = detect_board(inputs["frame"]).mask
    if board is not None:
        line = fit_takeoff_line(board, "left")
        ends = [line.top, line.bottom]
    else:
        x = random.uniform(0.3, 0.7) * width
        ends = [(x, 0.6 * height), (x - 0.03 * width, 0.7 * height)]
    shift = random.uniform(-30, 30) if source == "manual" else random.uniform(-3, 3)
    points = [{"x": (x + shift) / width, "y": y / height} for x, y in ends]
    inputs["line"] = {"source": source, "points": points}
    return inputs


def with_drawn_line(inputs: dict, random) -> dict:
    return _line_through_take_off(inputs, random, "manual")


def with_board_line(inputs: dict, random) -> dict:
    return _line_through_take_off(inputs, random, "candidate")


def with_disturbed_poses(inputs: dict, random) -> dict:
    order = inputs["document"]["joint_order"]
    for frame in inputs["document"]["frames"]:
        for name, joint in zip(order, frame["joints"]):
            if joint["x"] is None:
                continue
            # a few px of noise, now and then a one-frame glitch or an unsure or missing joint
            reach = random.uniform(20, 60) if random.random() < 0.02 else 2.0
            joint["x"] += random.normal(0, reach)
            joint["y"] += random.normal(0, reach)
            if random.random() < 0.05:
                joint["score"] = random.uniform(0, 0.4)
            # not the hips: scipy's median filter has no defined answer for a missing hip speed
            if random.random() < 0.01 and not name.endswith("hip"):
                joint["x"] = joint["y"] = None
        if frame.get("bbox"):
            for corner in frame["bbox"]:
                frame["bbox"][corner] += float(random.integers(-2, 3))
            if random.random() < 0.02:
                frame["bbox"] = None
    return inputs


def with_disturbed_outlines(inputs: dict, random) -> dict:
    for entry in (inputs["outlines"] or {"frames": []})["frames"]:
        if random.random() < 0.15:
            entry.pop("runs", None)  # no runner found in this frame
        elif "runs" in entry:
            dx, dy = (int(v) for v in random.integers(-6, 7, 2))
            left, top, right, bottom = entry["roi"]
            width, height = inputs["outlines"]["width"], inputs["outlines"]["height"]
            if left + dx >= 0 and top + dy >= 0 and right + dx <= width and bottom + dy <= height:
                entry["roi"] = [left + dx, top + dy, right + dx, bottom + dy]
    return inputs


VARIANTS = {
    "mirror": (mirrored,),
    "dusk": (in_dusk_colours,),
    "dusk2": (mirrored, in_dusk_colours),
    "noline": (without_line,),
    "drawn": (with_drawn_line,),
    "drawn2": (mirrored, with_drawn_line),
    "board": (with_board_line,),
    "poses1": (with_disturbed_poses,),
    "poses2": (with_disturbed_poses, with_disturbed_outlines),
    "poses3": (mirrored, with_disturbed_poses),
    "outlines1": (with_disturbed_outlines,),
    "outlines2": (with_disturbed_outlines, with_board_line),
}


# ------------------------------------------------------------------------------- early result


def early_result_of(inputs: dict, random, folder: Path) -> dict:
    """The server's early result of poses as a phone's detector leaves them."""
    from core.longjump import early_result
    from core.longjump.given_outlines import OUTLINES_FILE

    frames = copy.deepcopy(inputs["document"]["frames"])
    for frame in frames:
        if frame.get("bbox"):
            for corner in frame["bbox"]:
                frame["bbox"][corner] += random.uniform(0, 1)
        frame["bbox_extrapolated"] = bool(random.random() < 0.06)
    for frame in frames[: random.integers(0, 4)]:
        frame["bbox_extrapolated"] = True
    pit = inputs["pit"]
    camera = {
        "video_path": str(inputs["video"]),
        "homography_src_points": pit.image_points.tolist(),
        "homography_dst_world": pit.world_points.tolist(),
        "board_offset_m": pit.board_offset_m,
        "takeoff_line": inputs["line"],
    }
    fps = early_result.camera_fps_list([camera])[0]
    shutil.rmtree(folder, ignore_errors=True)
    (folder / "longjump").mkdir(parents=True)
    if inputs["outlines"] is not None:
        (folder / "longjump" / OUTLINES_FILE).write_text(json.dumps(inputs["outlines"]))
    try:
        result = early_result.early_result(camera, frames, folder)
    except ValueError:  # the outlines do not cover the landing
        result = None
    shutil.rmtree(folder)
    return {
        "fps": fps,
        "joint_order": inputs["document"]["joint_order"],
        "frames": frames,
        "result": result,
    }


def first_frame_nv12(video: Path) -> tuple[bytes, str]:
    """The first frame before any colour conversion, and the matrix the file names."""
    probe = ["ffprobe", "-v", "error", "-select_streams", "v", "-of", "csv=p=0"]
    matrix = subprocess.run(
        [*probe, "-show_entries", "stream=color_space", str(video)],
        capture_output=True,
        text=True,
        check=True,
    ).stdout.strip()
    picture = subprocess.run(
        ["ffmpeg", "-v", "error", "-threads", "1", "-i", str(video), "-frames:v", "1"]
        + ["-f", "rawvideo", "-pix_fmt", "nv12", "-"],
        capture_output=True,
        check=True,
    ).stdout
    return picture, "bt709" if matrix == "bt709" else "bt601"


# ------------------------------------------------------------------------------- one case


def run_case(case: dict, out_dir: Path, recorder_ref: list, variant: str | None = None) -> dict:
    from core.longjump import analysis
    from core.longjump.detection import load_pose_track_from_keypoints
    from core.longjump.given_outlines import OUTLINES_FILE

    name = case["name"] + (f"~{variant}" if variant else "")
    case_dir = out_dir / name
    shutil.rmtree(case_dir, ignore_errors=True)
    (case_dir / "pose").mkdir(parents=True)
    (case_dir / "longjump").mkdir()

    inputs = load_inputs(case, out_dir)
    original_frame = inputs["frame"]
    if variant:
        random = np.random.default_rng([ord(c) for c in name])
        inputs = {k: v if k in ("frame", "pit") else copy.deepcopy(v) for k, v in inputs.items()}
        for change in VARIANTS[variant]:
            inputs = change(inputs, random)
    keypoints = case_dir / "pose" / "keypoints_2d.json"
    keypoints.write_text(json.dumps(inputs["document"]))
    if inputs["outlines"] is not None:
        (case_dir / "longjump" / OUTLINES_FILE).write_text(json.dumps(inputs["outlines"]))
    frame, pit = inputs["frame"], inputs["pit"]
    analysis.read_first_frame = lambda _video: frame

    recorder = Recorder()
    recorder.first_frame = frame
    recorder_ref[0] = None if variant else recorder
    result = analysis.analyse_long_jump(
        keypoints,
        inputs["video"],
        pit,
        camera_index=inputs["camera_index"],
        confirmed_takeoff_line=inputs["line"],
        landing_filmed=False,
    )
    recorder_ref[0] = None  # nothing below is recorded
    result.pop("_overlay", None)
    if any(w.startswith("sand_mark_failed") for w in result.get("warnings", [])):
        sys.exit(f"{name}: {result['warnings']}")

    if pit is not None:
        early = early_result_of(inputs, np.random.default_rng(len(name)), case_dir / "early")
        (case_dir / "early.json").write_text(json.dumps(recorder.encode(early)))
    matrix = None
    if not variant:
        picture, matrix = first_frame_nv12(case["video"])
        (case_dir / "first_frame.nv12").write_bytes(picture)

    signals = {}
    if not variant:
        full = load_pose_track_from_keypoints(keypoints, inputs["camera_index"])
        trims = [c for c in recorder.calls if c["fn"].endswith(".find_trim_end")]
        signals = {"full": recorder.encode(track_signals(full))}
        if trims:
            signals["trimmed"] = recorder.encode(
                track_signals(full.until(trims[0]["result"]["end_index"]))
            )

    # a variant with the case's own picture reads the case's file
    own_frame = not variant or frame is not original_frame
    if own_frame:
        (case_dir / "first_frame.bgr").write_bytes(np.ascontiguousarray(frame).tobytes())
    case_doc = {
        "name": name,
        "kind": case["kind"],
        "source": case["source"],
        "video": str(case["video"]),
        "camera_index": inputs["camera_index"],
        "pit": None
        if pit is None
        else {
            "image_points": pit.image_points.tolist(),
            "world_points": pit.world_points.tolist(),
            "board_offset_m": pit.board_offset_m,
        },
        "takeoff_line": inputs["line"],
        "first_frame": {
            "file": "first_frame.bgr" if own_frame else f"../{case['name']}/first_frame.bgr",
            "width": int(frame.shape[1]),
            "height": int(frame.shape[0]),
            "channels": 3,
            "order": "BGR",
            "matrix": matrix,
        },
        "signals": signals,
    }
    (case_dir / "case.json").write_text(json.dumps(case_doc, indent=1, ensure_ascii=False))
    (case_dir / "calls.json").write_text(json.dumps({"calls": recorder.calls}, ensure_ascii=False))
    (case_dir / "result.json").write_text(
        json.dumps(recorder.encode(result), indent=1, ensure_ascii=False)
    )
    counts = {}
    for call in recorder.calls:
        short = call["fn"].rsplit(".", 1)[1]
        counts[short] = counts.get(short, 0) + 1
    print(
        f"[fixtures] {name}: {result['status']} "
        f"{(result.get('distance') or {}).get('official_m')} m, "
        f"{(result.get('takeoff') or {}).get('line_source')}, {len(recorder.calls)} calls",
        flush=True,
    )
    return {
        "name": name,
        "kind": "variant" if variant else case["kind"],
        "status": result["status"],
        "has_pit": pit is not None,
        "has_first_frame": True,
        "calls": counts,
    }


_RECORDER_REF: list = [None]


def start_worker(pipeline: str) -> None:
    sys.path.insert(0, pipeline)
    os.chdir(pipeline)
    install(_RECORDER_REF)


def run_in_worker(case: dict, out: Path, variant: str | None) -> dict:
    return run_case(case, out, _RECORDER_REF, variant)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--out", type=Path, default=OUT_DEFAULT)
    parser.add_argument("--gt-run", type=Path, default=GT_RUN_DEFAULT)
    parser.add_argument("--only", help="substring of the case names to (re)generate")
    parser.add_argument("--jobs", type=int, default=4)
    args = parser.parse_args()
    args.out = args.out.resolve()

    pipeline = pipeline_root()
    sys.path.insert(0, str(pipeline))
    os.chdir(pipeline)

    cases = gt_cases(args.gt_run) + session_cases(pipeline) + stored_cases()
    if args.only:
        cases = [c for c in cases if args.only in c["name"]]
    args.out.mkdir(parents=True, exist_ok=True)
    missing = [
        c
        for c in cases
        if c["pit"] and not (args.out / "outlines" / f"{c['name']}.json").exists()
    ]
    if missing:
        from core.longjump.sand_mark import RunnerSegmenter
        from scripts.eval.common import require_tensorrt

        require_tensorrt()
        segmenter = RunnerSegmenter()
        for case in missing:
            make_outlines(case, args.out, segmenter)

    index_path = args.out / "index.json"
    index = json.loads(index_path.read_text()) if index_path.exists() else {"cases": []}
    entries = {entry["name"]: entry for entry in index["cases"]}
    work = [(case, args.out, None) for case in cases]
    work += [(case, args.out, variant) for case in cases if case["pit"] for variant in VARIANTS]
    work += [
        (case, args.out, variant)
        for case in cases
        if not case["pit"]
        for variant in ("drawn", "board", "poses1", "poses2")
    ]
    with ProcessPoolExecutor(
        args.jobs, get_context("spawn"), start_worker, (str(pipeline),)
    ) as pool:
        for entry in pool.map(run_in_worker, *zip(*work)):
            entries[entry["name"]] = entry
    commit = subprocess.run(
        ["git", "describe", "--always", "--dirty"], cwd=pipeline, capture_output=True, text=True
    ).stdout.strip()
    index = {
        "pipeline_commit": commit,
        "gt_run": str(args.gt_run),
        "cases": [entries[name] for name in sorted(entries)],
    }
    index_path.write_text(json.dumps(index, indent=1, ensure_ascii=False))
    print(f"[fixtures] {len(index['cases'])} cases -> {args.out}")


if __name__ == "__main__":
    main()
