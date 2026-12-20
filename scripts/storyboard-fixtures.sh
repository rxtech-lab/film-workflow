#!/bin/bash
# Set TEST_RUNNER_STORYBOARD_FIXTURES to this directory when running StoryboardTests.
set -eu
dest="${1:?Supply an empty test directory}"
mkdir -p "$dest"
# Encode the frame index in nine high-contrast squares across the top.
counter="drawbox=x=0:y=0:w=180:h=20:color=black:t=fill"
for bit in {0..8}; do
    counter+=",drawbox=x=$((20 * bit)):y=0:w=20:h=20:color=white:t=fill:enable='bitand(n,$((1 << bit)))'"
done
ffmpeg -loglevel error -y -f lavfi -i color=red:s=320x180 -frames:v 1 "$dest/0.png"
# A muted tone, a trimmed pulse one second into the harbor scene, and a second muted tone on the ferry.
ffmpeg -loglevel error -y -f lavfi -i color=lime:s=320x180:r=30:d=3 -f lavfi -i sine=f=330:d=3 -c:v libx264 -c:a aac "$dest/1.mp4"
ffmpeg -loglevel error -y -f lavfi -i color=blue:s=320x180:r=60000/1001:d=6.2 -f lavfi -i sine=f=880:r=48000:d=6.2 -af 'volume=if(between(t\,1.5\,1.65)\,1\,0):eval=frame' -vf "$counter,drawbox=enable='lt(t,0.48)':color=black:t=fill" -c:v libx264 -c:a aac "$dest/2.mp4"
ffmpeg -loglevel error -y -f lavfi -i color=yellow:s=320x180:r=24:d=6 -f lavfi -i sine=f=330:r=48000:d=6 -vf "$counter" -c:a aac -c:v libx264 "$dest/3.mp4"
ffmpeg -loglevel error -y -f lavfi -i sine=f=330:d=3 "$dest/audio.m4a"
