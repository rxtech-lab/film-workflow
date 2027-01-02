# Live inputs and iPad broadcasts

On iOS or iPadOS 26 and later, choose **New Film → Live broadcast**, or import a copy of a streaming project from Files. On Mac, open the broadcast desk. The project carries scenes and the last program cut. Preview, output and listening start off.

1. Add an input to the preview scene. For sound, add a microphone as another source.
2. Start preview. Confirm the WebRTC hosts if the project contains saved network inputs. Check the selected scene and use **Take** once its visible sources are ready.
3. Open **Outputs** on Mac or **Output** on mobile to record, stream over WebRTC or RTMP/RTMPS, or do both. On mobile the stream key lasts for one session. After stopping, use **Share recording** to export the movie. Keep the app in the foreground. Entering the background stops preview, listening and outputs.

## Low-latency streaming with WebRTC

1. Select **Stream** or **Both**, then **WebRTC (WHIP)** under **Destination** on Mac or **Service** on mobile.
2. Paste the direct HTTPS WHIP publishing URL from your streaming provider. Check the server name. If the provider supplies a separate bearer token, paste just the token. Otherwise leave it blank. Editing the URL clears the token.
3. Choose **Start** on Mac or **Go live** on mobile. **Live** appears once the WebRTC connection is established with both audio and video. The stream carries Program, including graphics, mix levels and mutes. WebRTC combines both audio channels into a 48 kHz mono mix. Local recordings remain stereo. The provider needs a low-latency playback option for viewers to see the benefit.

On Mac, **Save** and **Start** store the URL and token together in Keychain. On iPhone and iPad they last for the session. The project remembers the destination type and contains neither credential. Choose **Both** to keep a local recording even if the network connection drops.

The publisher sends a complete SDP offer after ICE gathering. Use a server that accepts this offer directly and returns an SDP answer with HTTP 201 or 200. Redirects are blocked. The desk closes the peer on stop and sends DELETE when the server supplies a same-origin session URL. The server must advertise reachable media candidates. There is no custom TURN configuration.

## Inputs

- **WebRTC (WHEP)** accepts a direct HTTPS WHEP endpoint. The URL is saved in the project. Do not put secrets in the path. Credentials, query strings, fragments and redirects are unsupported. The receiver offers video only, sends a complete SDP offer after ICE gathering and expects HTTP 201 with an SDP answer. A same-origin session URL in Location is used for DELETE on stop. The publisher must provide reachable media candidates. To send Program to a provider, use WHIP in the output sheet.
- **USB camera (UVC)** lists USB video devices on Mac and external video devices exposed by AVFoundation on iPad. If none appear, check the cable, power and device compatibility, then refresh the list. Use Webcam for a built-in camera or WebRTC for a network source. iPhone does not offer external USB camera discovery in this app.
- Mobile can also import a local image or looping silent video. Desktop windows, displays and application audio require a Mac. Replace unavailable sources on mobile. Camera and microphone IDs are device-specific. Simultaneous physical camera capture is hardware and session dependent.
- Capture errors block a new take of that scene. Reconnect and use **Retry**, or replace the source. Program video and audio are composed at 1280 × 720, 30 fps and 48 kHz stereo.

## Size and position

On Mac, click any picture in Preview to select it: a camera, window, display, image, video or graphic. Drag it to move it. Drag a corner to resize it and keep its proportions, or an edge to change one side freely. A camera is cropped to its new shape, other pictures stretch. The bar below Preview shows the size in pixels, with opacity, **Original Proportions**, **Fill Canvas** and **Edit Layer**. Changes reach Program with the next take. On iPhone and iPad, tap a source and choose **Edit Layer**.

## Sound

On Mac, the **Audio** panel has a strip for each microphone and application, and the level of the program mix. Drag a fader to adjust it from silence to +6 dB, or double-click it for 0 dB. Meters show each input after its fader. Keep speech between −12 and −6 dB. **CLIP** means the mix is too loud.

Sound is the one thing that doesn't wait for a take. Faders and mute change Program immediately, including a running stream or recording, and the saved scene follows. A muted input stays connected and its meter turns gray, so the microphone indicator of macOS stays on. Remove the input to release the device. A dot marks the inputs that are part of Program. On iPhone and iPad, **Hide** and **Show** mute and unmute a microphone the same way.

## AI Director output

The director can switch Preview to a ready scene and generate new graphics for Preview. Enable **Change scenes** and **Generate overlays** separately. Both switches start off. The project remembers these permissions, speech language, text position and agent settings. Listening starts paused. Older projects that allowed direct updates also use Preview only.

Choose **Take Scene** (**Take** on mobile) to send the full Preview to Program, including visible graphics in their current positions and layer order. This works even when both monitors show the same scene. Graphics hidden in Preview leave Program on the next take. Check Preview before each take.

## Graphics

Designed graphics, animated titles and designed scenes are MotionSwift compositions. The desk draws them live into Preview and Program, frame by frame, so nothing is rendered to a movie first and a change shows at once. Compositions are 1280 × 720 at 30 fps with transparency, last up to 60 seconds, and hold their last frame unless **Repeat** is on in **Edit Layer**. They have no audio, network access or external media. Shows that still contain a rendered movie of a graphic switch to its composition when they open.

In **Staged Graphics** (**Graphics** on mobile), use the eye beside each layer to show or hide it in Preview. Drag rows to reorder them. The top row is in front. The eye, layer order and edits affect Preview until you take the scene.

On Mac, select a layer to adjust opacity, drag the graphic in Preview to move it, drag a corner to resize it proportionally or drag an edge to stretch it. Drag the round arrow to rotate it. A layer can hang over the edge of the frame or leave it completely. Only the part inside the frame is broadcast, and edges snap to the frame when they get close. **Center on Canvas** below Preview brings back a layer you can no longer see. Double-click the row for **Edit Layer**. On iPhone and iPad, tap the layer name and choose **Edit Layer** for size, position, rotation and opacity. **Position** also offers presets.

**Edit Design** opens the MotionSwift editor on Mac, iPhone and iPad. Double-click text to change it, drag elements, and adjust colors and timing. **Combine Graphics** joins layers into one that can be moved and hidden as a unit. Its parts stay editable, and **Separate** splits them again. **Add to Scene** copies a graphic into the selected scene. On iPhone and iPad, choose **New title** to add one without the director.

### Drawing with an agent on Mac

Select an agent in **Director Settings**. In **Staged Graphics**, click **+ → Designed**, name the graphic and describe the motion, timing and placement. For example, try “Draw a five-second countdown with a gold ring in the top right. Leave the center clear.” **Prepare** stages it off air. **Change with Agent** rewrites a staged graphic from a description. **New Scene** accepts a description too and keeps the audio of the current scene. **Animated Title** and **Title** work without an agent.

The agent may make one correction if its file fails validation, compilation or playback. The project keeps the brief and the source. While the agent writes, the finished parts of the graphic play in Preview, and new elements join them. This draft can't be taken to Program. The desk also shows how much code has arrived. **Cancel** stops the current graphic. If it fails, choose **Retry off air** in the transcript to reuse the brief. The retry never publishes to Program. The agent can use the whole frame, so preview full-screen artwork before showing it.

## Who listens and who draws

On Mac, **Director Settings** has two choices:

- **Decides when to act.** With **Apple Intelligence**, the on-device model reads the transcript and picks an action. The coding agent runs only when something has to be drawn, and receives your words with the request. This uses far fewer tokens and reacts sooner. With **Drawing agent**, every cue goes to the coding agent.
- **Draws graphics.** The agent that writes graphics, scenes and audience pages.

If Apple Intelligence is selected but unavailable, the desk says why. It doesn't switch to the agent by itself. Shows saved before this choice existed keep the agent they were set up with.

The desk checks the requested action against its permissions and the available scenes. Creating a scene, editing an existing graphic and managing audience apps are manual actions.

If a detail is missing, the director can ask you. The question appears beside the transcript on Mac and as a sheet on iPhone and iPad. It is never shown on air. Tap an answer, type one, or choose **Skip**. A dismissed question stays available until you answer or skip it.

## Audience apps

An audience app is a small page on `cut.flowcy.dev` that viewers open from a link or QR code. Creating one needs a FlowcyCut account. Viewers don't need one.

- Choose **Audience → New Audience App** on Mac or **Audience → New Vote** on mobile and enter a question and 2 to 12 choices.
- The app opens with its link, **Copy Link** and QR code. Use **Preview QR code** or **Preview results** to check the staged graphics before taking them live.
- On Mac, choose a drawing agent in **Director Settings**, then choose **Designed Page** in **New Audience App**. Describe the page you want and select **Create**. The operator starts each app manually.
- Results refresh about once a second while the preview runs. If the connection drops, the last numbers stay on screen. A designed graphic can use the same numbers through its `live` prop, and the agent receives the newest open app when it draws.
- **Close Voting** stops submissions and row changes. **Clear Answers** clears all answers and table rows. **Delete App** removes the page and its data.
- Messages are never public and never go on air by themselves. Open the message count in **Audience** to read the latest hundred.

Each browser has one answer per question and can change it. A random cookie recognizes the browser, so someone using two browsers can vote twice. Don't use this for a decision that needs verified voters. An app and its answers are deleted 30 days after it was created, or when you delete it. An account can have 50 apps, and an app accepts up to 200,000 answers.

A page written by an agent runs in a sandboxed frame without an origin, network access, cookies or navigation. The host validates submissions and provides public results. Every page asks viewers not to enter passwords or payment details.

The website needs migrations `0011_live_apps` and `0012_live_app_rows`. Debug builds of the app use the local website at `localhost:3000`, so phones can't open those links.

### Data tables

Try “Build a quiz with a Scores table. Let each player choose Red or Blue, save their points and show the five highest scores.” Each designed page can have one table with up to 12 columns. Each browser can replace or withdraw its own row. Scores come from viewers' browsers, so treat them as self-reported.

Open the app in **Audience → View Table** on Mac, iPhone or iPad. The sheet shows 50 rows at a time. **Refresh** returns to the first page. Only the owner can read free-text cells, marked with a lock. Numbers, yes/no values and predefined choices are public. The project saves the table definition. Entries stay on the server.

The page uses `await live.table.save({team: "Red", points: 7})` with a value for every column. It can read back the public cells with `await live.table.mine()` or withdraw the entry with `await live.table.remove()`. A table can coexist with standard questions submitted through `live.submit`. The host counts each browser once across both.

The page receives `results.table` through `live.onResults`. A designed graphic can read the same data through `live.table`. Both contain the total row count and up to 50 rows of public cells. Set `rankBy` to a numeric column for highest first. Otherwise the newest update comes first. Text-only tables expose just the count and an empty row list.

## AI Director on mobile

Choose **AI Director** with preview running. Enable Apple Foundation Models for on-device natural-language requests, or leave it off for fixed commands. Changing modes pauses listening. Enable only the required actions and turn on **Listen to program**. Speech recognition uses local language assets installed on request. You can also type a cue while the director is active.

Try “Switch to Studio” for a ready scene named Studio or “Generate overlay Welcome” for a local title. Review the result in Preview and tap **Take** when ready. The title is a live MotionSwift graphic that you can open with **Edit Design**. Model access depends on Apple Intelligence eligibility, settings and model readiness. If unavailable, use fixed commands or manual controls. No audio or text is automatically sent to a cloud model. Custom drawings and designed audience pages need the Mac desk.

## Hardware checks before a show

- Verify the selected UVC device in preview, rotate the iPad, then unplug and reconnect the device off air. Check the issue and retry UI.
- Use the actual WHIP or WHEP service and venue network to confirm connection, media, loss handling and teardown. Local loopback does not cover NAT or production signaling.
- With a test recording, check microphone levels, permission revocation during a cue, speech in the intended language and file playback. Use a private destination for any publication test.
