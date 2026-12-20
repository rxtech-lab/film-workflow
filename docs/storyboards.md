# Storyboards in Film Studio

Open **New → New Storyboard** or use the empty timeline’s **New Storyboard** button. Storyboards appear alongside footage in their library folders. Hover or swipe across a filmstrip to preview the scene at that point. Its length follows the total scene duration, including title cards for missing shots. Click to seek or double-click to open the storyboard editor. Use the board’s context menu for naming, brief changes, duplication, grouping and deletion.

## Directing a film

1. Start in **Designs**. Propose designs from the brief or add them individually. Save reference images with each version. Approve the version you want available to scenes. Use **Add Appearance** for another look belonging to the same character.
2. Use **Plan Scenes** after approving designs, or add scenes manually. Duration is measured in output frames. The design checkboxes pin specific approved versions. Replacing a design keeps existing footage intact.
3. Choose **Generate**, **Remotion**, **Video** or **Sequence**. Each method retains its source, versions and trim. For a composition or sequence, choose an existing render or request one. Approve candidates under **Compare Versions**.
4. Use **Preview** or press Space. Scrub the ruler above the clip strip. Double-click a scene for its local timeline. **Return to Storyboard** restores the previous position. Missing shots appear as timed slates.
5. Choose **Refine…** from a card or the strip. One request per scene is retained in the film. **Send to Agent** shows proposed work and available credit rates. Blocked and failed requests remain in the queue. Reopen the film to reconnect a provider video job. Verify an uncertain submission in provider history before marking it failed.
6. **Create Video** validates the approved sources and creates a new editable sequence. Render it from the regular sequence editor. Earlier sequences remain independent.

The image endpoint supports text prompts. When images are attached, the director interprets them into a description before requesting a still. Supported video models accept images directly through Film Studio’s uploader. Video generation requests use 720p and the board’s aspect ratio. Output dimensions apply at assembly. Model availability and reference limits are checked using the account catalog and Film Studio’s video family rules. A listed rate is a per-unit estimate. Provider cancellation and intermediate previews depend on the service. Cancelling a batch stops scheduling and does not reverse already submitted charges.

## Reproducing the acceptance checks

Use a scratch directory in `STORYBOARD_FIXTURES`. The integration test depends on FFmpeg for input creation and independent verification.

```sh
bash scripts/storyboard-fixtures.sh "$STORYBOARD_FIXTURES"
TEST_RUNNER_STORYBOARD_FIXTURES="$STORYBOARD_FIXTURES" xcodebuild -project film-workflow.xcodeproj -scheme film-workflow -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO -only-testing:film-workflowTests/StoryboardTests test
python3 scripts/check-storyboard-export.py "$STORYBOARD_FIXTURES"
```

The test uses a red still, a green Remotion render, a trimmed blue movie and an edited yellow sequence. It removes the source renders, changes the composition and reopens the film before rendering the assembled sequence. The frame reader checks all 540 presentation timestamps and marker colors.

| Output frames | Visual check |
| --- | --- |
| 0–119 | A single approved picture held for four seconds |
| 120–209 | A white bar moves two pixels on every frame. The edited sequence background shows through the transparent margin. |
| 210–359 | Nine squares encode the source frame number of the 59.94 fps movie after a half-second trim. |
| 360–539 | The counter of the 24 fps source follows its expected cadence at 30 fps, including the last frame. |

The independent FFmpeg check decodes the counters and measures the pulse edges after accounting for the 48 kHz AAC priming delay. Provider tests use controlled responses and do not charge an account.

For window screenshots set `TEST_RUNNER_STORYBOARD_SCREENSHOTS` to an existing destination folder. Supply `board1.jpg` through `board3.jpg` plus seven-second movies `board2.mp4` and `board3.mp4` in the fixtures folder. The test hosts the real SwiftUI views in AppKit windows. If ScreenCaptureKit is unavailable, the test captures the views with AppKit. The popover is a separate window. This also enables a lifecycle test that opens the registered editor and storyboard windows, requests the same board twice, closes and reopens it, and closes the film while production review is open.

For the library swipe check, set `TEST_RUNNER_STORYBOARD_LIBRARY_SAMPLE` to a scratch copy of a film with a populated storyboard visible in the first library row. Set `TEST_RUNNER_STORYBOARD_LIBRARY_SHOTS` to an existing screenshot folder. The `libraryReview` test sends a horizontal scroll event to the card, verifies the previewed board and time, and saves `Library.png` and `Skim.png`.
