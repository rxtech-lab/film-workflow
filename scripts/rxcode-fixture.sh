#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(cd "$1" && pwd)
stage=$(mktemp -d "$out/check.XXXXXX")
trap 'rm -rf "$stage"' EXIT
unzip -q "$out/FlowcyCut.zip" -d "$stage"
res="$stage/FlowcyCut.app/Contents/Extensions/Service.appex/Contents/Resources"
bin="$res/Renderer"
project="$stage/project"
mkdir -p "$project/public"
for i in 0 1; do
  say -o "$stage/voice.aiff" "$(jq -r ".scenes[$i].narration" RxCodeExtension/Fixture/scenes.json)"
  "$bin/ffmpeg" -loglevel error -i "$stage/voice.aiff" "$project/public/scene-$i.mp3"
  cp "$project/public/scene-$i.mp3" "$out/fixture-$i.mp3"
  "$bin/ffprobe" -v error -show_entries format=duration -of csv=p=0 "$project/public/scene-$i.mp3" >> "$stage/timing"
done
python3 - "$stage/timing" "$res/PlanVideoTemplates/index.tsx" "$project/index.tsx" <<'PY'
import json,sys,math,pathlib
timing,template,out=map(pathlib.Path,sys.argv[1:])
data=json.loads(pathlib.Path('RxCodeExtension/Fixture/scenes.json').read_text())
data['frames']=[math.ceil(float(t)*30)+10 for t in timing.read_text().splitlines()]
data['style']='Technical'
out.write_text(template.read_text().replace('/*PLAN_DATA*/',json.dumps(data)))
PY
expected=$(awk '{sum+=$1} END {print sum}' "$stage/timing")
jqpath=$(which jq)
export PATH="$bin:/usr/bin:/bin"
"$bin/motionswift" render --project "$project" --entry index.tsx --compiler=portable PlanVideo "$out/sample.mp4"
ffprobe -v error -show_streams -of json "$out/sample.mp4" > "$out/streams.json"
ffmpeg -v error -i "$out/sample.mp4" -vf 'select=eq(n\,30)+eq(n\,80)' -fps_mode passthrough -y "$out/frame-%d.png"
test -s "$out/frame-2.png" && ! cmp -s "$out/frame-1.png" "$out/frame-2.png"
# The filter reads the jq variable bound by --argjson.
# shellcheck disable=SC2016
"$jqpath" -e --argjson expected "$expected" '
  any(.streams[]; .codec_type=="video" and .width==1920 and .height==1080 and .avg_frame_rate=="30/1"
    and (.duration|tonumber)>=$expected and (.duration|tonumber)<($expected+1))
  and any(.streams[]; .codec_type=="audio" and (.duration|tonumber)>=$expected)' "$out/streams.json"
