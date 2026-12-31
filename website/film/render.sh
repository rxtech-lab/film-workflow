#!/bin/bash
# Renders every shot of the landing page film, wide and tall, and packs them for the website.
# Needs Blender 5, bun and a GPU, and takes a few hours. Stop it whenever you like: finished
# frames are kept, and the next run carries on. To render a shot anew, delete its folder in film/frames.
#
#   film/render.sh         two scenes at a time, which is fastest
#   film/render.sh --one   one at a time, to leave room for other work
film="$(cd "$(dirname "$0")" && pwd)"; out="$film/frames"; mkdir -p "$out"
[ "$1" = --one ] && one=1
# A frame cut off while it was being written has no ending. Render it again.
for frame in "$out"/*/*.png; do
  [ -f "$frame" ] && ! tail -c 12 "$frame" | grep -q IEND && echo "Unfinished: $frame" && rm "$frame"
done
shot() { # scene, folder, frames, shape
  blender -b -P "$film/$1.py" -- "$out/$2" "$3" 48 100 "$4" > "$out/$2.log" 2>&1
  if [ $? -ne 0 ] || grep -q "Traceback" "$out/$2.log"; then echo "$2 failed, see $out/$2.log"; return 1; fi
  echo "$2 done"
}
places() {
  shot coast "coast$1" 0-95 "$2" && shot shore "shore$1" 0-95 "$2" && shot road "road$1" 0-95 "$2" &&
    shot rain "rain$1" 0-95 "$2" && shot coast "beacon$1" 0-95 "$2" && shot set "set$1" 0-63 "$2"
}
room() { shot room "edit$1" 0-191 "$2" && shot room "sound$1" 0-39 "$2" && shot room "live$1" 0-83 "$2"; }
both() {
  if [ -n "$one" ]; then "$1" "" wide && "$1" -tall tall; return; fi
  "$1" "" wide & local wide=$!
  "$1" -tall tall & local tall=$!
  wait $wide; local a=$?; wait $tall; local b=$?
  [ $a -eq 0 ] && [ $b -eq 0 ]
}
# The screens in the room show the places, so those come first.
both places && bun "$film/../scripts/film.ts" loop && both room && bun "$film/../scripts/film.ts" pack
