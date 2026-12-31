# Live inputs and iPad broadcasts

On iOS or iPadOS 26 and later, choose **New Film → Live broadcast**, or import a copy of a streaming project from Files. On Mac, open the broadcast desk. The project carries scenes and the last program cut. Preview, output, director permissions and listening start off.

1. Add an input to the preview scene. For sound, add a microphone as another source.
2. Start preview. Confirm the WebRTC hosts if the project contains saved network inputs. Check the selected scene and use **Take** once its visible sources are ready.
3. Open **Output** to record, publish over RTMP/RTMPS or do both. On mobile the stream key lasts for one session. After stopping, use **Share recording** to export the movie. Keep the app in the foreground. Entering the background stops preview, listening and outputs.

## Inputs

- **WebRTC (WHEP)** accepts a direct HTTPS WHEP endpoint. The URL is saved in the project. Do not put secrets in the path. Credentials, query strings, fragments and redirects are unsupported. The receiver offers video only, sends a complete SDP offer after ICE gathering and expects HTTP 201 with an SDP answer. A same-origin session URL in Location is used for DELETE on stop. The publisher must provide reachable media candidates. There is no TURN configuration, WHIP ingest or browser-room integration.
- **USB camera (UVC)** lists USB video devices on Mac and external video devices exposed by AVFoundation on iPad. If none appear, check the cable, power and device compatibility, then refresh the list. Use Webcam for a built-in camera or WebRTC for a network source. iPhone does not offer external USB camera discovery in this app.
- Mobile can also import a local image or looping silent video. Desktop windows, displays and application audio require a Mac. Replace unavailable sources on mobile. Camera and microphone IDs are device-specific. Simultaneous physical camera capture is hardware and session dependent.
- Capture errors block a new take of that scene. Reconnect and use **Retry**, or replace the source. Program video and audio are composed at 1280 × 720, 30 fps and 48 kHz stereo.

## Custom Remotion overlays on Mac

Select an agent in **Director Settings**. In **Staged Graphics**, click **+ → Remotion**, name the graphic and describe the motion, timing and placement. For example, try “Draw a five-second countdown with a gold ring in the top right. Leave the center clear.” **Prepare** stages it off air. Use **Preview**, adjust the placement if needed, then choose **Show on air** or **Dismiss**. **Animated Title** and **Transparent PNG** are local shortcuts that work without an agent.

For voice control, enable **Generate overlays** and start the Director. Say “Generate Remotion” followed by the description, or ask for a visual in your own words. Enable **Show overlays** only if the Director may put a finished graphic on air automatically. The two permissions are independent. Use “Hide overlay” to clear it.

The selected agent writes a self-contained TSX composition and may make one correction if the file fails validation, compilation or playback in MotionSwift. The project retains the brief, source and render. MotionSwift renders locally at 1280 × 720 and 30 fps with transparency. Clips can run up to 60 seconds and hold their last frame. The overlay has no audio, live data or external media. The agent can use the whole frame, so preview full-screen artwork before showing it.

## AI Director on mobile

Choose **AI Director** with preview running. Enable Apple Foundation Models for on-device natural-language requests, or leave it off for fixed commands. Changing modes pauses listening. Enable only the required actions and turn on **Listen to program**. Speech recognition uses local language assets installed on request. You can also type a cue while the director is active.

Try “Take Studio” for a ready scene named Studio or “Generate overlay Welcome” for a local title. Only a separate display grant can put that title on air. Mobile introductions use the compositor's slide animation. Model access depends on Apple Intelligence eligibility, settings and model readiness. If unavailable, use fixed commands or manual controls. No audio or text is automatically sent to a cloud model.

## Hardware checks before a show

- Verify the selected UVC device in preview, rotate the iPad, then unplug and reconnect the device off air. Check the issue and retry UI.
- Use the actual WHEP service and venue network to confirm connection, media, loss handling and teardown. Local loopback does not cover NAT or production signaling.
- With a test recording, check microphone levels, permission revocation during a cue, speech in the intended language and file playback. Use a private destination for any publication test.
