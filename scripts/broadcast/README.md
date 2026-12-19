# Broadcast timing checks

`BroadcastEnduranceTests.simultaneousOutputs` drives the program compositor, preview,
audio mixer, QuickTime recorder and RTMP publisher with synthetic inputs on the
host clock. A local FFmpeg listener binds to `127.0.0.1:19361`. The test requires
no capture permissions, Keychain entries or accounts.

## Run the probe on macOS

1. Install FFmpeg with `ffprobe` and the `prores_ks` encoder. Use Python 3.9 or
   newer. Choose a new, empty directory in your scratch area for each run.
2. Run `python3 scripts/broadcast/probe.py prepare "$PROBE_DIR"` from the repository
   root, with `PROBE_DIR` set to that absolute directory path. This creates an
   animated ProRes 4444 graphic with transparent areas.
3. Set these environment variables on the **Test** action of the local
   `film-workflow` scheme. Run only `BroadcastEnduranceTests.simultaneousOutputs`.

   | Variable | Value |
   | --- | --- |
   | `BROADCAST_PROBE` | Absolute path to the prepared directory |
   | `BROADCAST_SECONDS` | `1800` for 30 minutes or `90` for a short check |
   | `FFMPEG` | Absolute path to FFmpeg, defaulting to `/opt/homebrew/bin/ffmpeg` |

4. Run `python3 scripts/broadcast/probe.py check "$PROBE_DIR" --seconds 1800`.
   For the short check use `--seconds 90`. Remove the test environment variables
   afterward. The test skips unless `BROADCAST_PROBE` is set.

The receiver stops for 30 seconds around the midpoint. The webcam inset moves
from the top right to the bottom right during the outage. Each frame carries its
number in the top stripe. The game flashes and audio clicks once per second,
and the simulated camera flashes one frame later. A lower third animates every
three seconds. The checker decodes the recording and both received segments,
checks each frame number and timestamp, and verifies that both streams start
with a keyframe. It allows up to eight seconds of reconnect backoff and one
second for the handshake. It checks delivery up to the outage and through
the end of the show, and reports the measured recovery delay.

The checker compares webcam flashes and audio clicks with game flashes and
limits audio drift across all three files to two frames. It compares the
graphic in both streams and in `preview.csv` with the recording, allowing a
one-frame difference at fade boundaries. At least 95% of preview frames
must arrive in order, including a frame within two ticks of the end.

## Checks that need a live setup

Repeat the 30-minute run on the minimum supported Mac with a moving game
window, a physical webcam aimed at the flash, microphone and game audio.
Compare numbered cues before and after the outage and at the end. Allow two
frames of drift from the initial audio and webcam offsets, and one frame of
difference in the graphic between outputs. Check recovery after closing the
game and unplugging the camera in separate runs. Verify the healthy layers
and outputs continue while the missing input is replaced.

Use private test broadcasts to verify each provider and key retrieval after
reopening. Run stream-only and record-only sessions, then stop each output
independently in two simultaneous sessions. Check disk failure using a
disposable, size-limited destination and verify the receiver stays live.
