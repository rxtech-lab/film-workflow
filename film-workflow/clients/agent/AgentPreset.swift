/// Creative directions for a single chat turn. Keep IDs stable across copy and ordering changes.
nonisolated struct AgentPreset: Identifiable, Hashable, Sendable {
    enum Category: String, CaseIterable, Sendable {
        case music = "Music"
        case remotion = "Remotion"
        case style = "Style"
        case threeD = "3D"
    }

    let id: String
    let name: String
    let category: Category
    let prompt: String

    static let all: [AgentPreset] = [
        // Music
        .init(id: "music-01", name: "Neon Drive", category: .music,
              prompt: "Score the drive with 108 BPM synthwave. Pulse an octave bass under a bright arpeggio, "
                + "then open the synth filter and bring in a gated snare at the reveal."),
        .init(id: "music-02", name: "Vinyl Rain", category: .music,
              prompt: "Build a 74 BPM lo-fi beat from soft electric piano, loose drums and faint vinyl crackle. "
                + "Let a few rain taps fill the spaces between chords."),
        .init(id: "music-03", name: "Velvet Jazz", category: .music,
              prompt: "Play a relaxed 86 BPM jazz swing with upright bass and brushed snare. "
                + "Let a breathy tenor sax answer the piano in the gaps between spoken lines."),
        .init(id: "music-04", name: "First Light", category: .music,
              prompt: "Open with a simple three-note figure on felt piano at 68 BPM. "
                + "Repeat it an octave higher as warm cello enters, then let the last chord ring."),
        .init(id: "music-05", name: "Tidal Drift", category: .music,
              prompt: "Create a beatless ambient score with long, overlapping synth swells. "
                + "Bring a distant guitar harmonic into focus on each crest and fade into sea air."),
        .init(id: "music-06", name: "Brass Parade", category: .music,
              prompt: "Set a joyful 112 BPM street parade groove with snare rolls and bouncing tuba. "
                + "Trade punchy trumpet calls with trombone replies, landing together on the final cut."),
        .init(id: "music-07", name: "Dust Trails", category: .music,
              prompt: "Use a rolling acoustic guitar pattern in 6/8, a soft foot stomp and low upright bass. "
                + "Bring in a lone slide guitar as the view opens up."),
        .init(id: "music-08", name: "Disco Orbit", category: .music,
              prompt: "Lock a syncopated bass line and muted rhythm guitar to a 120 BPM four-on-the-floor kick. "
                + "Introduce sweeping disco strings at the hook and clap on beats two and four."),
        .init(id: "music-09", name: "String Tide", category: .music,
              prompt: "Start a chamber score with a repeating viola pulse. Layer rising violin lines over "
                + "sustained cello, swell with the scene and fall back to a single bowed note."),
        .init(id: "music-10", name: "Night Pulse", category: .music,
              prompt: "Drive the edit with a 132 BPM techno kick, rolling low end and metallic offbeat hats. "
                + "Cut the kick for one bar, then return on the strongest visual beat."),
        .init(id: "music-11", name: "Bossa Breeze", category: .music,
              prompt: "Set a light bossa nova groove at 96 BPM. Pair syncopated nylon guitar chords with "
                + "soft bass, shaker and rim clicks, leaving room for a gentle flute response."),
        .init(id: "music-12", name: "Tape Bloom", category: .music,
              prompt: "Give the score a sunlit bedroom pop sound at 92 BPM. Double a chiming guitar with a "
                + "slightly wavering cassette synth and widen the harmonies for the chorus."),
        .init(id: "music-13", name: "Steel Storm", category: .music,
              prompt: "Build tension with palm-muted electric guitar and tight double kicks at 154 BPM. "
                + "Break into wide power chords and a cymbal crash on the action peak."),
        .init(id: "music-14", name: "Glass Bells", category: .music,
              prompt: "Write a delicate celesta motif over a soft sustained pad. "
                + "Answer each phrase with a single glass chime and leave space for its long decay."),
        .init(id: "music-15", name: "Drum Circle", category: .music,
              prompt: "Interlock low hand drums, high rim taps and claps in a steady 12/8 groove. "
                + "Add one player each phrase and finish with a short unison break."),
        .init(id: "music-16", name: "Lunar Choir", category: .music,
              prompt: "Float a wordless choir over a low organ drone in a vaulted acoustic. "
                + "Start in unison, spread into suspended harmonies and resolve on a quiet open fifth."),
        .init(id: "music-17", name: "Pixel Rush", category: .music,
              prompt: "Compose an upbeat 150 BPM chiptune with a square-wave lead, triangle bass and noise snare. "
                + "Use a fast ascending arpeggio to mark each milestone and loop cleanly."),
        .init(id: "music-18", name: "Bluegrass", category: .music,
              prompt: "Set a brisk acoustic two-beat with rolling banjo and clipped mandolin chords. "
                + "Let fiddle take the second pass at the melody and end on a tight ensemble accent."),
        .init(id: "music-19", name: "Deep Bass", category: .music,
              prompt: "Build a spacious half-time trap beat at 140 BPM with a sliding 808 bass and dry snare. "
                + "Use quick hi-hat rolls to lead into the cuts and keep the low end clear under speech."),
        .init(id: "music-20", name: "Finale", category: .music,
              prompt: "Build an orchestral ending from a low string rhythm to a broad horn melody. "
                + "Time a timpani roll to the last reveal, then hold the final chord under the closing title."),

        // Remotion
        .init(id: "remotion-01", name: "Kinetic Type", category: .remotion,
              prompt: "Animate the key phrase in bold, slanted type. Snap each word into place on its spoken "
                + "beat, give the strongest word a quick scale overshoot and hold the full phrase for reading."),
        .init(id: "remotion-02", name: "Split Screen", category: .remotion,
              prompt: "Wipe between two synchronized views with a moving diagonal mask. "
                + "Pause halfway for comparison and keep both focal points clear of the dividing line."),
        .init(id: "remotion-03", name: "Route Map", category: .remotion,
              prompt: "Draw a dashed route between the supplied locations. Follow its tip with a gentle map pan, "
                + "drop a pin at each stop and pull back to show the full journey."),
        .init(id: "remotion-04", name: "Count Up", category: .remotion,
              prompt: "Animate the featured number from its starting value to the exact target. "
                + "Use tabular digits, slow the last few steps and hold the result with its units and label."),
        .init(id: "remotion-05", name: "Lower Third", category: .remotion,
              prompt: "Slide a slim accent bar into the lower title-safe area. Reveal the speaker’s name and role "
                + "through a mask, hold for reading and retract before the speaker changes. Leave captions clear."),
        .init(id: "remotion-06", name: "Lyric Pop", category: .remotion,
              prompt: "Set the lyrics in short, stable lines using the supplied timings. "
                + "Move a bright rounded highlight to each sung word and give stressed syllables a small bounce."),
        .init(id: "remotion-07", name: "Photo Stack", category: .remotion,
              prompt: "Drop white-bordered photos onto a textured surface one beat apart. "
                + "Vary the tilt slightly, soften the landing with a spring and keep each new subject visible."),
        .init(id: "remotion-08", name: "Chart Race", category: .remotion,
              prompt: "Animate horizontal bars on a common scale using the supplied data. "
                + "Keep each series color fixed, ease rows past one another as ranks change and show exact end values."),
        .init(id: "remotion-09", name: "Logo Trace", category: .remotion,
              prompt: "Trace the supplied mark with a bright stroke along its contours. "
                + "Fade in the original fill as the line closes, let the glow recede and hold the undistorted logo."),
        .init(id: "remotion-10", name: "News Ticker", category: .remotion,
              prompt: "Frame the headline with a slowly turning globe and a narrow ticker beneath. "
                + "Scroll the supplied updates at a constant reading speed with a clear separator between items."),
        .init(id: "remotion-11", name: "Paper Cut", category: .remotion,
              prompt: "Build the scene from cut-paper silhouettes with fine grain and offset shadows. "
                + "Slide the near layers faster than the distant ones and reveal the title between two layers."),
        .init(id: "remotion-12", name: "Grid Reveal", category: .remotion,
              prompt: "Divide the shot into a grid and reveal tiles in a diagonal wave. "
                + "Use a shared source crop so the tiles join into one continuous image as the gutters close."),
        .init(id: "remotion-13", name: "Spotlight", category: .remotion,
              prompt: "Dim the surrounding interface and open a circular spotlight over the active control. "
                + "Ease it to the next action in sync with the narration and restore full brightness at the end."),
        .init(id: "remotion-14", name: "Timeline", category: .remotion,
              prompt: "Extend a thin line from milestone to milestone in chronological order. "
                + "Pulse each new dot, reveal its date and short label, then settle on the complete timeline."),
        .init(id: "remotion-15", name: "Code Build", category: .remotion,
              prompt: "Reveal syntax-colored code one logical block at a time in a monospace editor. "
                + "Keep indentation intact and move a subtle line highlight with the explanation."),
        .init(id: "remotion-16", name: "Waveform", category: .remotion,
              prompt: "Derive a mirrored waveform from the supplied audio samples. "
                + "Scroll it under a fixed playhead, tint the played portion and align visible peaks with the sound."),
        .init(id: "remotion-17", name: "Flip Clock", category: .remotion,
              prompt: "Display the changing digits on split-flap cards. Rotate the upper half away, "
                + "land the new lower half with a moving shadow and leave unchanged digits still."),
        .init(id: "remotion-18", name: "Callout", category: .remotion,
              prompt: "Anchor a small dot to the featured detail, draw an elbow leader to open space and reveal "
                + "a short label. Track the detail as it moves and keep the label inside the frame."),
        .init(id: "remotion-19", name: "Typewriter", category: .remotion,
              prompt: "Type the supplied copy in a bookish serif with a blinking caret. "
                + "Precompute line breaks, pause at punctuation and hold the finished text with a steady baseline."),
        .init(id: "remotion-20", name: "Credits", category: .remotion,
              prompt: "Roll the supplied credits in white on black at a constant readable speed. "
                + "Align roles and names in two columns, separate departments with space and fade the final card."),

        // Style
        .init(id: "style-01", name: "Golden Hour", category: .style,
              prompt: "Backlight the subject with low amber sun. Keep skin tones natural, lift the shadows "
                + "with warm bounce and let foreground grasses catch the light during a slow push in."),
        .init(id: "style-02", name: "Noir", category: .style,
              prompt: "Grade in high-contrast black and white. Slice hard side light through blinds, "
                + "use deep pools of shadow and hold on off-center silhouettes to build suspense."),
        .init(id: "style-03", name: "Pastel Pop", category: .style,
              prompt: "Use mint, blush pink and cream in clean blocks of color. "
                + "Pair soft frontal light with centered compositions and crisp cuts between matching shapes."),
        .init(id: "style-04", name: "Cyberpunk", category: .style,
              prompt: "Set cyan edge light against magenta signs and near-black shadows. "
                + "Skim past reflections on rain-slick surfaces and use drifting steam to separate depth planes."),
        .init(id: "style-05", name: "Watercolor", category: .style,
              prompt: "Layer transparent washes over visible cold-press paper grain. "
                + "Let pigment bloom along damp edges and reserve fine ink lines for the point of focus."),
        .init(id: "style-06", name: "Super 8", category: .style,
              prompt: "Give the footage a home-movie feel with warm faded color, lively film grain and slight "
                + "gate weave. Use candid handheld framing and a brief light leak at a scene change."),
        .init(id: "style-07", name: "Nordic", category: .style,
              prompt: "Pair pale timber and soft whites with muted pine greens. "
                + "Use diffuse window light, negative space and quiet locked shots to emphasize natural textures."),
        .init(id: "style-08", name: "Ukiyo-e", category: .style,
              prompt: "Compose a woodblock print with flowing ink contours, flat indigo and vermilion shapes "
                + "and a graded sky. Layer bold foreground curves against a small distant landmark."),
        .init(id: "style-09", name: "Brutalist", category: .style,
              prompt: "Emphasize raw concrete, severe angles and repeating structural forms. "
                + "Frame from low down in hard sunlight and cut along the geometry of the shadows."),
        .init(id: "style-10", name: "Dream Haze", category: .style,
              prompt: "Diffuse bright highlights into a soft halo over lilac and peach tones. "
                + "Float past out-of-focus flowers and shift focus slowly until the subject comes into view."),
        .init(id: "style-11", name: "Western", category: .style,
              prompt: "Stage the action against a wide ochre horizon under hard afternoon light. "
                + "Alternate patient landscapes with tight detail shots and let dust linger after movement."),
        .init(id: "style-12", name: "Pop Art", category: .style,
              prompt: "Reduce the image to saturated primary colors, thick black contours and halftone shadows. "
                + "Freeze the strongest pose and punch in on an expressive detail at the beat."),
        .init(id: "style-13", name: "Blueprint", category: .style,
              prompt: "Render the subject in precise white drafting lines over a deep blue grid. "
                + "Reveal the outer profile first, then add internal details and any supplied measurements."),
        .init(id: "style-14", name: "Claymation", category: .style,
              prompt: "Shape the subject from tactile clay with softened edges and visible fingerprints. "
                + "Use miniature sets, soft contact shadows and small pose changes held for two frames at 24 fps."),
        .init(id: "style-15", name: "Gothic", category: .style,
              prompt: "Frame tall pointed arches and dark silhouettes in cool rolling mist. "
                + "Guide the eye with a single warm light and tilt slowly upward to emphasize scale."),
        .init(id: "style-16", name: "Solar Flare", category: .style,
              prompt: "Place a bright orange sun just behind the subject for a graphic silhouette. "
                + "Track sideways so a brief flare crosses the lens as the light clears the subject’s edge."),
        .init(id: "style-17", name: "Street Flash", category: .style,
              prompt: "Shoot close and wide with a direct flash look, hard shadows and gritty urban texture. "
                + "Freeze the peak of the action against a streak of ambient background light."),
        .init(id: "style-18", name: "Botanical", category: .style,
              prompt: "Use a vintage field-guide palette of moss, sage and parchment. "
                + "Pick out veins and edges with fine hatching and move from the full specimen to a macro detail."),
        .init(id: "style-19", name: "Vaporwave", category: .style,
              prompt: "Set classical marble forms against a pink-to-violet sky and a receding cyan grid. "
                + "Use a slow drifting zoom, faint scan lines and a touch of color fringing at the edges."),
        .init(id: "style-20", name: "Arctic Blue", category: .style,
              prompt: "Balance glacial blues and deep navy shadows with clean white highlights. "
                + "Glide across crystalline surfaces, preserving fine texture in the brightest areas."),

        // 3D
        .init(id: "3d-01", name: "Product Orbit", category: .threeD,
              prompt: "Place the product on a matte plinth in a dark studio. Keyframe a low camera arc "
                + "at a constant radius, keeping the product centered as a rim light picks out its edges."),
        .init(id: "3d-02", name: "Glass Prism", category: .threeD,
              prompt: "Suspend a beveled triangular glass prism above a pale floor. "
                + "Turn it slowly through a narrow beam so a band of spectral color sweeps across the floor."),
        .init(id: "3d-03", name: "Liquid Chrome", category: .threeD,
              prompt: "Shape a continuous silver surface that bulges, stretches and settles like liquid metal. "
                + "Use broad studio reflections against charcoal to make each change of curvature visible."),
        .init(id: "3d-04", name: "Toy Town", category: .threeD,
              prompt: "Arrange miniature houses, trees and streets on a colorful square base. "
                + "Frame from a high isometric angle and follow a tiny car through the scene in one slow pan."),
        .init(id: "3d-05", name: "Exploded View", category: .threeD,
              prompt: "Separate the model into editable components along its assembly axis. "
                + "Stagger the outward motion, pause at even spacing and glide back into an exact fit."),
        .init(id: "3d-06", name: "Marble Run", category: .threeD,
              prompt: "Track a red marble down a banked winding track. "
                + "Match its rotation to distance traveled, accelerate downhill and keep it in contact through turns."),
        .init(id: "3d-07", name: "Wireframe", category: .threeD,
              prompt: "Reveal the model as fine cyan mesh lines on a dark stage. "
                + "Arc the camera across its contours while a scanning plane changes the mesh into a solid surface."),
        .init(id: "3d-08", name: "Cloth Drop", category: .threeD,
              prompt: "Let a square of red silk fall over the subject under gravity. "
                + "Show folds gathering at the corners and settling against the floor in soft side light."),
        .init(id: "3d-09", name: "Flythrough", category: .threeD,
              prompt: "Space gold rings along a gently curving tunnel. "
                + "Keyframe a forward flight through their centers with a level horizon and a clear exit reveal."),
        .init(id: "3d-10", name: "Particle Drift", category: .threeD,
              prompt: "Arrange glowing specks along a loose spiral in deep space. "
                + "Let the inner strands turn faster and move the camera between foreground sparks and distant dust."),
        .init(id: "3d-11", name: "Soft Forms", category: .threeD,
              prompt: "Intertwine rounded pastel tubes like inflated balloons. "
                + "Give them a gentle compression and rebound at contact points under broad, diffuse lighting."),
        .init(id: "3d-12", name: "Planet Rise", category: .threeD,
              prompt: "Set a huge rim-lit planet beyond a rocky lunar ridge. "
                + "Crane the camera above the ridge so the planet emerges slowly while foreground rocks slide past."),
        .init(id: "3d-13", name: "Studio Spin", category: .threeD,
              prompt: "Keep the camera and studio lights fixed on a seamless backdrop. "
                + "Rotate the object one full turn around its vertical axis at constant speed for a continuous loop."),
        .init(id: "3d-14", name: "Voxel Woods", category: .threeD,
              prompt: "Build stepped terrain, trunks and leafy crowns from grid-aligned colored cubes. "
                + "Dolly low between trees into a clearing crossed by long, blocky shadows."),
        .init(id: "3d-15", name: "Neon Loop", category: .threeD,
              prompt: "Bend a luminous tube into a three-dimensional infinity knot above a dark reflective floor. "
                + "Send a brighter pulse around the path and match the motion at the loop boundary."),
        .init(id: "3d-16", name: "Ice Melt", category: .threeD,
              prompt: "Frame a translucent ice cube in a locked macro shot. "
                + "Round its edges and lower its height as a reflective puddle spreads from the base in time-lapse."),
        .init(id: "3d-17", name: "Paper City", category: .threeD,
              prompt: "Fold a white paper skyline up from a flat street plan, hinging each facade at its base. "
                + "Use raking light to define the creases and finish at street level."),
        .init(id: "3d-18", name: "Crystal Cave", category: .threeD,
              prompt: "Cluster faceted violet crystals at varied angles along a dark cavern wall. "
                + "Move a small light ahead of the camera so individual facets catch the light in sequence."),
        .init(id: "3d-19", name: "Sand Sculpt", category: .threeD,
              prompt: "Shape fine sand into rippling dunes with windward slopes and steep leeward faces. "
                + "Skim the camera along a crest as low side light reveals the smaller ripples."),
        .init(id: "3d-20", name: "Gear Train", category: .threeD,
              prompt: "Mesh brass gears on fixed axles and rotate neighbors in opposite directions at speeds "
                + "inversely proportional to their tooth counts. Track from the drive gear to the last cog."),
    ]
}
