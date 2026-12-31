# FlowcyCut landing page artwork

The landing page is one silent MotionSwift project, composed at 24 fps in [coast-reel.ts](../website/app/coast-reel.ts). Scrolling drives its transitions, and each shot loops on its own once it is in. [film-script.ts](../website/app/film-script.ts) holds the scroll positions, camera moves, and copy. The website copies the renderer from the installed `@motionswift/wasm` distribution during development and production builds.

## Diagrams

Between the filmed shots, [diagrams.ts](../website/app/diagrams.ts) draws the storyboard, 3D, and streaming diagrams. MotionSwift's `magic-move` transition carries any layer with the same `magicId` from one shot to the next.

Three diagrams line up with an app screenshot, which then fades in over them. If you retake a screenshot, update the matching coordinates:

| Diagram | Screenshot | Coordinates |
| --- | --- | --- |
| `cards` | `storyboard.webp` | card pictures |
| `model` | `three.webp` | `viewport`, the keyframe tracks, and the camera in [model.ts](../website/app/model.ts) |
| `desk` | `broadcast.webp` | `preview`, `program`, and the lower third |

Coordinates are in the reel's own 1280 × 720 pixels, so multiply screenshot pixels by 1280 / 2800. Diagrams that don't match a screenshot have a second layout for portrait screens.

## Original film stills

The two source images were generated with the built-in imagegen tool. Files live in [website/public/videos](../website/public/videos/).

- `coast.webp` is the first shot. `coast-share.jpg` is the social preview background.
- `shore.webp`, `rain.webp`, `road.webp`, and `lighthouse.webp` are the four contact sheet crops in reading order.
- `traveler.webp`, `coastline.webp`, and `sedan.webp` in [website/public/images](../website/public/images/) are square crops of the coast, shore, and road stills.

### Opening frame prompt

> Cinematic still photography. A single stunning full-bleed wide 16:9 analog 35mm frame from an original atmospheric indie film set on the wild Icelandic coast. A close, intimate, left-facing side profile of a female traveler in her late 20s with short tousled black hair, strands flying back in the wind, wearing a deep burnt vermilion red high-collared windbreaker. She looks towards the horizon. She is ONLY on the right third, eye at x=72%, y=39%, head and shoulders filling the right 40 percent, top of her head fully inside the frame, a clear beautifully defined dark profile with a little delicate luminous copper light grazing her eye, cheekbone and nose. Strands of backlit hair. Silhouette against a blazing apricot and orange break of late sunset under a dark storm cloud. Far below, black volcanic coastline, sea mist, luminous breakers, receding craggy sea stacks, glassy reflections. The left 45 percent is open negative space with low-key smoky blue-black mountainous cliffs fading into shadow and textured clouds, dark enough to set type over later. Most intense warm light concentrated directly behind her face, upper edge dark. Sweeping, quiet, melancholic, natural, tactile film grain, deep rich black shadows, warm halation. Real live-action anamorphic cinematography with a beautiful restrained color grade, very photographic. No text, no letters, no logo, no graphics or UI, no borders, no bars, no collage.

### Contact sheet prompt

> A contact sheet of exactly FOUR different full-bleed wide cinematic still photographs, arranged in a precise 2x2 grid with NO spacing or borders between the pictures and each image the exact same size. Overall image 16:9. A visually cohesive original indie film following an isolated woman on the volcanic coast of Iceland. Exceptionally beautiful naturalistic widescreen 35mm analog cinematography with moody rich blacks, grain, amber halation, muted petrol blue shadows and orange light. Upper left quarter: a distant tiny woman in a red windbreaker on the far right third on black volcanic beach, mist, rough ocean and towering Icelandic basalt cliffs, steel blue overcast sky. Upper right quarter: a close-up low tracking shot looking out a rain streaked side car window towards glowing orange headlights and winding coastal road at dusk, dramatic shallow focus, amber bokeh. Lower left quarter: wide aerial of a lone vintage pale ivory car driving on a dark winding empty road between misty dark mountains, with a sliver of apricot twilight sky. Lower right quarter: a lighthouse on the right third shining through mist above the rocky coast at deep blue hour, waves breaking below. Each scene looks like an actual frame from the same live action art film. In each shot the focal point is right of center. Exactly 2 rows and 2 columns. No lettering, text, typography, overlays, borders, gutters or black padding.

## Mac screenshots

The [website/public/images](../website/public/images/) files `timeline.webp`, `sound.webp`, `subtitles.webp`, and `render.webp` are 2800 × 1800 captures from the native Mac editor. The Northbound sample project uses the five stills above, a sound bed and timed captions.

`storyboard.webp`, `three.webp`, and `broadcast.webp` are 2800 × 1576 captures of the app's own storyboard, 3D, and streaming windows, filled with the same sample film. In the 3D scene, the camera is at frame 40 of 96.

`animatic.webp` is a frame of the reel's `strip` diagram. It stands in for the diagram when the page is shown without motion.
