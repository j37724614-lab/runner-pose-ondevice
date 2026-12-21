"""Small videos for VideoFrameRateTests, with the frame rate Server reads (cv2.CAP_PROP_FPS).

header_longer_24fps.mp4: 10 frames of 1/24 s whose mvhd/tkhd/mdhd durations claim 50 ms more,
    like session fc3e06f7's file (AVFoundation's nominalFrameRate reads less than 24).
variable_rate.mp4: 6 frames of 1/60 s then 6 of 1/30 s; the muxer gives the last frame 1/60 s,
    so the samples last 17/60 s and the average is 720/17 = 42.35 fps (r_frame_rate says 60).

Usage: python scripts/parity/make_video_frame_rate_fixtures.py  (needs ffmpeg; cv2 to check)
"""

import struct
import subprocess
from pathlib import Path

OUT = Path(__file__).resolve().parents[2] / "Tests/RunnerAnalysisKitTests/Fixtures/video_frame_rate"
# No edit list, like the iPad recordings (session fc3e06f7 has none).
CODEC = ["-c:v", "libx264", "-bf", "0", "-pix_fmt", "yuv420p", "-an", "-map_metadata", "-1", "-use_editlist", "0"]


def ffmpeg(*args):
    subprocess.run(["ffmpeg", "-v", "error", "-y", *args], check=True)


def lengthen_header(path: Path, seconds: float):
    """Add `seconds` to the movie, track and media durations, leaving the samples alone."""
    data = bytearray(path.read_bytes())
    movie_timescale = None

    def walk(offset, end):
        nonlocal movie_timescale
        while offset < end:
            size, kind = struct.unpack(">I4s", data[offset:offset + 8])
            body = offset + 8
            if kind in (b"moov", b"trak", b"mdia"):
                walk(body, offset + size)
            elif kind in (b"mvhd", b"mdhd", b"tkhd"):
                assert data[body] == 0, "version 0 boxes only"
                if kind == b"tkhd":
                    at, timescale = body + 20, movie_timescale
                else:
                    timescale, duration = struct.unpack(">II", data[body + 12:body + 20])
                    at = body + 16
                    if kind == b"mvhd":
                        movie_timescale = timescale
                (duration,) = struct.unpack(">I", data[at:at + 4])
                struct.pack_into(">I", data, at, duration + round(seconds * timescale))
            offset += size

    walk(0, len(data))
    path.write_bytes(bytes(data))


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    header = OUT / "header_longer_24fps.mp4"
    ffmpeg("-f", "lavfi", "-i", "testsrc=size=64x64:rate=24", "-frames:v", "10", *CODEC, str(header))
    lengthen_header(header, 0.05)

    variable = OUT / "variable_rate.mp4"
    ffmpeg(
        "-f", "lavfi", "-i", "testsrc=size=64x64:rate=60", "-frames:v", "12",
        "-vf", "setpts='if(lt(N,6),N/60,(6+(N-6)*2)/60)/TB'", "-fps_mode", "vfr", *CODEC, str(variable),
    )

    try:
        import cv2
    except ImportError:
        return
    for path in (header, variable):
        capture = cv2.VideoCapture(str(path))
        print(path.name, "cv2 fps", capture.get(cv2.CAP_PROP_FPS), "frames", capture.get(cv2.CAP_PROP_FRAME_COUNT))


if __name__ == "__main__":
    main()
