# FlowcyCut landing page artwork

The landing page plays one silent film. Its pictures are path traced in Blender from the scripts in [website/film](../website/film/). In the browser, MotionSwift draws those frames and everything over them: captions, labels, waveforms, wires, and transitions. The website copies the renderer from the installed `@motionswift/wasm` distribution during development and production builds.

- [film-script.ts](../website/app/film-script.ts) holds the copy and when each title shows.
- [cues.ts](../website/app/movie/cues.ts) holds when each shot starts, and which frame belongs to a scroll position.
- [movie.ts](../website/app/movie/movie.ts) turns a scroll position and a clock into layers.
- [footage.ts](../website/app/movie/footage.ts) fetches frames, a shot at a time, shortly before they are needed.
- [projector.ts](../website/app/projector.ts) plays the result on the page.

## Shots

| Script | Shots | Moved by |
| --- | --- | --- |
| `coast.py` | `coast`, and `beacon` at night | the clock, as an 84-frame loop |
| `shore.py`, `road.py`, `rain.py` | `shore`, `road`, `rain` | the clock, as an 84-frame loop |
| `room.py` | `edit` (storyboard to timeline), `sound`, `live` | the scroll |
| `set.py` | `set`, which ends on the camera of the 3D editor screenshot | the scroll |

Each shot is rendered twice: 1440 × 810, and 720 × 1280 for portrait screens. The page fills the window with the picture and sets the scene titles over the bottom of it, so keep anything important away from the top and bottom.

## Rendering

You need Blender 5, bun, and a GPU. A full render takes a few hours.

```sh
website/film/render.sh          # two scenes at a time
website/film/render.sh --one    # one at a time, to leave room for other work
```

This renders into `website/film/frames`, which git ignores. It then packs the result into `public/film`, the stills, and `app/movie/marks.json`. Finished frames are kept, so you can stop and restart it. To change a shot, delete its folder in `film/frames` and run it again. The screens in `room.py` show frames of the other shots, so if you change a place, delete `loop`, `edit`, `sound`, and `live` too, for both shapes.

To try a scene quickly, render a few small frames: `blender -b -P website/film/road.py -- /tmp/road 0,40 24 40 wide`.

`marks.json` records the size of every frame and where named things are in it, so labels can follow them. Packing also writes the five stills in [website/public/videos](../website/public/videos/), the social preview background `coast-share.jpg`, and `animatic.webp`.

## Mac screenshots

The [website/public/images](../website/public/images/) files `timeline.webp`, `sound.webp`, `subtitles.webp`, and `render.webp` are 2800 × 1800 captures from the native Mac editor. The Northbound sample project uses five earlier photographic stills, a sound bed and timed captions.

`storyboard.webp`, `three.webp`, and `broadcast.webp` are 2800 × 1576 captures of the app's own storyboard, 3D, and streaming windows, filled with the same sample film. In the 3D scene, the camera is at frame 40 of 96.

The movie shows `three.webp` over its own model. If you retake it, update `setWindow` and `windowSize` in [cues.ts](../website/app/movie/cues.ts) and `lens_at_end` in [set.py](../website/film/set.py). The other captures appear only when the page is shown without motion.
