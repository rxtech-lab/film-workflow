# FlowcyCut landing page artwork

The landing page starts muted. [Three.js scenes](../website/app/movie/world/) render live as the visitor scrolls. MotionSwift draws the localized captions, labels, waveforms and wires over them. The website copies the renderer from the installed `@motionswift/wasm` distribution during development and production builds.

**Background music** loads [the instrumental loop](../website/public/film/northbound.mp3) on the first click. [FilmMusic](../website/app/film-music.ts) fades the music as the film leaves the viewport, pauses it offscreen, and brings it back when the visitor scrolls back. The film's pause button pauses the music too.

- [film-script.ts](../website/app/film-script.ts) holds the copy and when each title shows.
- [cues.ts](../website/app/movie/cues.ts) holds when each shot starts, and which frame belongs to a scroll position.
- [movie.ts](../website/app/movie/movie.ts) turns a scroll position and a clock into layers.
- [projector.ts](../website/app/projector.ts) plays the result on the page.

## Downloadable project

Choose **Download project**, unzip `Northbound.flowcycut.zip`, and open `Northbound.flowcycut` in FlowcyCut. All homepage languages and older download links use the same project extension.

**Homepage** contains 13 Remotion scenes and separate caption tracks for scene titles and dialogue. **Original shots** contains five compositions without captions. Select a composition in the library and choose **Edit** to work on its elements in MotionSwift or **Source** to change its TSX.

All 18 compositions use live MotionSwift `ThreeCanvas` scenes stored as editable TSX in the SwiftData library. In 11 room compositions, MotionSwift 1.6.0 or later renders the project’s shots onto the monitors. The browser and project share [the monitor shader, crop, timing and exposure](../website/app/movie/world/monitor.ts). Scene geometry, lighting and other materials can still differ. The project contains no SVG scenes or video files.

The [download route](../website/app/api/v1/film/northbound/route.ts) loads the versioned library from S3 and generates a ZIP containing only `Library.store` and fresh `Document.json` metadata. Keep the project and download outside Git.

To rebuild the monitor scenes from the original sample, run `bun --conditions=react-server scripts/northbound-monitors.mjs /path/to/original.flowcycut /path/to/new.flowcycut.zip` from `website/`. The script checks the original revision before copying the shared monitor code into the archive.

To update the download, unzip the reviewed archive and run `bun --conditions=react-server scripts/northbound.ts /path/to/Northbound.flowcycut --publish` from `website/` with the document closed. Set `revision` in the route to the printed digest. Verify that the downloaded `Library.store` matches the reviewed file byte for byte. Each request gets a fresh document ID and creation time, so the ZIP checksums will differ.

## Blender shots and stills

| Script | Shots | Moved by |
| --- | --- | --- |
| `coast.py` | `coast`, and `beacon` at night | the clock, as an 84-frame loop |
| `shore.py`, `road.py`, `rain.py` | `shore`, `road`, `rain` | the clock, as an 84-frame loop |
| `room.py` | `edit` (storyboard to timeline), `sound`, `live` | the scroll |
| `set.py` | `set`, which ends on the camera of the 3D editor screenshot | the scroll |

Each shot is rendered twice: 1440 × 810, and 720 × 1280 for portrait screens. The page fills the window with the picture and sets the scene titles over the bottom of it, so keep anything important away from the top and bottom.

## Rendering the Blender assets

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
