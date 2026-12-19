"""Create and measure the synthetic cues used by BroadcastEnduranceTests."""

import argparse
import csv
import json
import re
import subprocess
from pathlib import Path


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def prepare(folder):
    folder.mkdir(parents=True, exist_ok=True)
    require(not any(folder.iterdir()), "Choose an empty probe directory.")
    cue = (
        "color=black@0:s=320x90:r=30:d=1,format=rgba,"
        "drawbox=x=0:y=0:w=120:h=90:color=red:t=fill:replace=1,"
        "drawbox=x=150:y=0:w=80:h=90:color=white:t=fill:replace=1,"
        "fade=t=in:s=0:n=10:alpha=1,format=yuva444p10le"
    )
    subprocess.run(["ffmpeg", "-v", "error", "-n", "-f", "lavfi", "-i", cue,
                    "-c:v", "prores_ks", "-profile:v", "4", folder / "cue.mov"], check=True)


def measure(path, cut):
    packets = json.loads(subprocess.check_output([
        "ffprobe", "-v", "error", "-select_streams", "v", "-show_entries",
        "packet=pts_time,flags", "-of", "json", path
    ]))["packets"]
    require(packets and "K" in packets[0]["flags"], f"{path.name} missing first keyframe")
    # Decode the frame number, two possible webcam positions, and both opaque
    # and transparent regions of the animation. Keep only three scanlines.
    stripes = ("[0:v]split=3[a][b][c];[a]crop=1280:2:0:20[t];"
               "[b]crop=1280:2:0:560[m];[c]crop=1280:2:0:620[b2];"
               "[t][m][b2]vstack=inputs=3,format=gray")
    overlay, flashes = {}, []
    with subprocess.Popen(["ffmpeg", "-v", "error", "-i", path, "-filter_complex", stripes,
                           "-fps_mode", "passthrough", "-f", "rawvideo", "-"],
                          stdout=subprocess.PIPE) as player:
        for index, packet in enumerate(packets):
            # The image counters can be consecutive even if delivery timestamps
            # are duplicated or stretched. FLV rounds timestamps to milliseconds.
            pts = float(packet["pts_time"])
            require(abs(pts - index / 30) <= 0.001,
                    f"{path.name} unexpected timestamp {pts} at packet {index}")
            raw = player.stdout.read(1280 * 6)
            require(len(raw) == 1280 * 6, f"{path.name} incomplete video")
            tick = sum(1 << i for i in range(16) if raw[i * 40 + 20] > 128)
            if overlay:
                require(tick == next(reversed(overlay)) + 1, f"{path.name} discontinuity at {tick}")
            game = raw[800] > 192
            camera = raw[1100 + (0 if tick < cut else 2560)] > 192
            require(game == (tick % 30 == 0), f"{path.name} game flash mismatch at {tick}")
            require(camera == (tick % 30 == 1), f"{path.name} webcam flash or position mismatch at {tick}")
            require((raw[5120 + 600] > 192) == game, f"{path.name} alpha mismatch at {tick}")
            if game:
                flashes.append(pts)
            overlay[tick] = raw[5120 + 400]
        require(player.wait() == 0, f"{path.name} decoding failed")
    # An AAC priming delay can affect the initial offset. Test the absolute
    # offset and drift for every complete flash/click pair after startup.
    audio = subprocess.run(["ffmpeg", "-nostats", "-i", path, "-vn", "-af",
                            "silencedetect=n=0.15:d=0.15", "-f", "null", "-"],
                           check=True, stderr=subprocess.PIPE, text=True)
    clicks = [float(v) for v in re.findall(r"silence_end: ([\d.]+)", audio.stderr)]
    offsets = [30 * (min(clicks, key=lambda t: abs(t - flash)) - flash)
               for flash in flashes if flash > 0.2 and clicks]
    require(offsets and max(map(abs, offsets)) <= 2 and max(offsets) - min(offsets) <= 2,
            f"{path.name} missing click or audio offset outside two frames")
    print(f"{path.name}  frames {min(overlay)}–{max(overlay)}  "
          f"flash to click {min(offsets):+.2f} to {max(offsets):+.2f} frames  webcam +1 frame")
    return overlay, offsets


def check(folder, seconds):
    files = list(folder.glob("Broadcast *.mov"))
    require(len(files) == 1, "Expected one recording in the probe directory.")
    total = seconds * 30
    cut = seconds // 2 * 30
    recording, recorded_offsets = measure(files[0], cut)
    require(len(recording) == total and min(recording) == 0, "Recording missed frames")
    first, first_offsets = measure(folder / "first.flv", cut)
    second, second_offsets = measure(folder / "second.flv", cut)
    offsets = recorded_offsets + first_offsets + second_offsets
    require(max(offsets) - min(offsets) <= 2, "Audio drift between outputs exceeds two frames")
    half_outage = min(15, seconds // 6) * 30
    offline, online = cut - half_outage, cut + half_outage
    # Allow for one second of initial handshake, then up to eight seconds
    # of publisher backoff plus one handshake after the receiver returns.
    require(min(first) <= 30 and offline - 3 <= max(first) <= offline,
            "First receiver did not carry the show up to the outage")
    require(online <= min(second) <= online + 9 * 30 and total - 3 <= max(second) < total,
            "Receiver did not resume the current scene and carry it to the end")
    print(f"Receiver resumed {(min(second) - online) / 30:.2f} s after restart.")
    with (folder / "preview.csv").open() as handle:
        preview = {}
        for k, v in csv.reader(handle):
            tick = int(k)
            require(0 <= tick < total and (not preview or tick > next(reversed(preview))),
                    f"Stale or invalid preview frame {tick}")
            preview[tick] = int(v)
    require(len(preview) >= 0.95 * total and max(preview) >= total - 3,
            "Preview ended early or dropped over 5% of the frames")
    # Ignore the white game flashes. The graphic fades in, holds, then
    # fades out. Allow a one-frame difference around threshold crossings.
    for name, samples in [("recording", recording), ("preview", preview),
                          ("first receiver", first), ("second receiver", second)]:
        for tick, brightness in samples.items():
            frame = tick % 90
            if frame % 30 == 0:
                continue
            if frame not in (5, 6, 64, 65):
                require((brightness > 190) == (6 <= frame <= 64),
                        f"{name} graphic timing mismatch at frame {tick} ({brightness})")
            if samples is not recording:
                require(any((brightness > 190) == (recording[near] > 190)
                            for near in (tick - 1, tick, tick + 1)
                            if near in recording and near % 30 != 0),
                        f"{name} graphic differs from recording by over a frame at {tick}")
    print(f"Preview delivered {len(preview)}/{total} frames. Graphic and scene cues passed.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["prepare", "check"])
    parser.add_argument("directory", type=Path)
    parser.add_argument("--seconds", type=int, default=1800)
    args = parser.parse_args()
    if args.action == "prepare":
        prepare(args.directory)
    else:
        check(args.directory, args.seconds)
