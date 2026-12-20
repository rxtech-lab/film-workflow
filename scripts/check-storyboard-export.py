"""Check decoded marker frames and the trimmed AAC pulse from StoryboardTests."""
import array
import pathlib
import subprocess
import sys


def decode(path, *options):
    return subprocess.check_output(["ffmpeg", "-v", "error", "-i", path, *options, "-"])


def pulse(path):
    samples = array.array("f", decode(path, "-vn", "-ac", "1", "-ar", "48000", "-f", "f32le"))
    positions = [i for i, sample in enumerate(samples) if abs(sample) > 0.02]
    assert positions, "No pulse detected"
    return positions[0], positions[-1], max(abs(x) for x in samples[:positions[0]])


root = pathlib.Path(sys.argv[1])
movie = root / "courier.mp4"
pixels = decode(movie, "-vf", "crop=2:2:160:90,scale=1:1", "-fps_mode", "passthrough", "-pix_fmt", "rgb24", "-f", "rawvideo")
assert len(pixels) == 540 * 3
markers = [(1, 0, 0)] * 120 + [(0, 1, 0)] * 90 + [(0, 0, 1)] * 150 + [(1, 1, 0)] * 180
for index, expected in enumerate(markers):
    actual = tuple(int(x > 128) for x in pixels[index * 3:index * 3 + 3])
    assert expected == actual, (index, expected, actual)
print("540 frames decoded. All four marker ranges match.")
rows = decode(movie, "-vf", "crop=220:2:0:10", "-fps_mode", "passthrough", "-pix_fmt", "gray", "-f", "rawvideo")
for index in range(120, 540):
    row = rows[index * 440:index * 440 + 220]
    if index < 210:
        # Each Remotion frame advances two pixels. The left edge is transparent.
        start = 10 + 2 * (index - 120)
        # The scene's transparent margin reveals the edited red background.
        assert all(40 < pixel < 95 for pixel in row[:6]), (index, list(row[:6]))
        white = [i for i, value in enumerate(row) if value > 210]
        assert white == list(range(start, start + 16)), (index, start, white)
    else:
        # Sample-and-hold uses the most recent frame at the requested time.
        # The 24 fps source repeats one frame out of every five by design.
        original = sum(1 << i for i in range(9) if row[i * 20 + 10] > 128)
        expected = ((index - 210 + 15) * 2000 // 1001 if index < 360 else (index - 360) * 24 // 30)
        assert original == expected, (index, expected, original)
print("All 420 motion frames match the animation, 59.94 fps trim and 24 fps sequence.")
source_start, source_end, _ = pulse(root / "2.mp4")
start, end, _ = pulse(movie)
# AVAudioFile's 48 kHz AAC mix has 2112 priming samples in this passthrough MP4.
for original, output in ((source_start, start), (source_end, end)):
    delta = (output - original - 2112) / 48000 - (7 - 0.5)
    print(f"Pulse edge error after priming {delta * 1000:.3f} ms")
    assert abs(delta) < 1 / 30
assert start > 7 * 48000 and end < 12 * 48000, "Unexpected signal outside harbor shot"
print("No signal above threshold outside the harbor shot.")
