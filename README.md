# FlowcyCut

FlowcyCut runs on macOS, iPhone, iPhone Duo and iPad. The Mac app
generates music, narration, captions, images, video
clips and Remotion compositions, and assembles them on a timeline that renders
to mp4 — laid out like Final Cut Pro: a footage library on the left, a viewer
in the centre, an inspector with each workflow's parameters, Generate button
and versions on the right, and the sequence timeline along the bottom.

Each film is a `.rxfilmstudio` package holding its own SwiftData store and all
generated media. See `docs/document-package.md`.

## iPhone and iPad

Open `film-workflow.xcodeproj` and choose the **FlowcyCutMobile** scheme to see
iPhone and iPad destinations. The **FlowcyCut** scheme is the Mac app.
The app targets iOS and iPadOS 26 or later. Xcode 27.2 includes the Duo
simulator and hinge APIs. The project is generated with
`xcodegen generate --spec iOS/project.yml`.

Create a film or use **Import Film** to edit a local copy from Files.
Copy referenced media into the package on Mac before transferring it.
In the library, import from Photos or Files and tap a take to append it.
Select a clip to trim it, adjust framing or change volume. Pinch the
timeline to zoom, tap the ruler to seek and use Export to share a movie.
Use **Share Film** from My Films to send the editable package back.

**3D Film** uses RealityKit on mobile. On Mac, choose **New → 3D** and
select Blender or RealityKit. A RealityKit take includes its scene settings
and a rendered movie. To change it, long-press the take on mobile or open
its inspector on Mac and choose **Edit as New Take**.

**Assistant** in the editor changes the open sequence by chat: it adds
library media and captions, moves, trims, splits and removes clips, and
every edit can be undone. It runs on Apple Intelligence (on device) or a
Flowcy model (signed in); no other provider is available on mobile.
Debug and Release builds both call Flowcy at `flowcy.dev`.

Streaming, media generation, Blender authoring and live Remotion compositions
require the Mac app. For mobile editing, use rendered movies in place of
live compositions.

## Mac features

- One document per film: New/Open/Recent, Finder double-click, several films open at once
- Footage kinds: Music (Lyria), Narration (Gemini/Azure TTS), Captions
  (Whisper/Azure/OpenAI), Images, Video (Veo), Remotion compositions, imported files
- Every generation is kept as a version; Remotion compositions render natively with MotionSwift and are cached by source hash
- Edit a Remotion composition's elements on a native canvas (select, drag, text and style inspector)
- Timeline: drag footage from the library, trim, move, split; captions burn in
- Sequences preview and export natively with MotionSwift: video, image, audio and Remotion
  clips (nested live, no pre-render), transitions, effects and captions; Remotion clips are
  editable from the inspector's Elements tab. Renders land as a new version in the film or in a
  folder, with codec, audio, resolution and format options. See `docs/motionswift-sequences.md`.
- An embedded MCP server and agent window that can build and render films
  (`footage_list`, `sequence_add_clip`, `sequence_render`, …). See
  `docs/agent-tools.md`.
- A Marketplace window (⌘⌥M) for installing footage, music, sound effects,
  fonts, transitions, effects and Remotion compositions published from the
  website's admin page; paid items are bought with credits. See `docs/marketplace.md`.

## Project Structure

- `film-workflow/` – app source (SwiftUI views, models, clients, document layer)
- [MotionSwift v1.2.0](https://github.com/rxtech-lab/MotionSwift/releases/tag/v1.2.0) –
  native Remotion compiler, renderer and element editor, linked as a pinned Swift package
- [RxVideoEditor](https://github.com/rxtech-lab/RxVideoEditor) – the video editor, a Swift package shared with other apps: `VideoEditorCore`
  (timeline model, the MotionSwift sequence composer and processor, and the AVFoundation
  compositor kept as a fallback) and `VideoEditorUI`
  (timeline, viewer, inspectors)
- `film-workflowTests/` – app unit tests; `Packages/RxFilmCore/Tests` – package tests
- `film-workflow.xcodeproj/` – Xcode project
- `scripts/ci/` – release scripts (signing, notarization, Sparkle appcast)
- `Info.plist` – extra keys merged into the generated Info.plist (Sparkle feed, document types)

## Requirements

- Apple Silicon Mac (ARM64); Debug builds and Release archives target ARM64.
- macOS 26.2 or later with Xcode 26
- An RxLab account with an active Flowcy subscription for image, video, music and narration generation. FlowcyCut opens Flowcy billing when a plan is needed. Flowcy meters hosted chat and transcription, and Settings › Account shows the percentage of each rolling allowance used.

## Getting Started

1. Open `film-workflow.xcodeproj` in Xcode and run the macOS target. Xcode resolves
   the pinned Swift packages and downloads MotionSwift’s versioned native XCFramework.
2. Choose **Video** in the Welcome window or via **File → New Film…** (⌘N) and save the project.
3. Add footage with the **New** menu, set parameters in the inspector and click **Generate**.
4. Create a **Sequence**, drag footage onto its timeline, and click **Render**.

Choose **Streaming** in the same window to save a broadcast project. **Open Existing…** and **Recent Projects** return you to the workspace stored in the project. Older films open in the video editor with their saved library and sequences, including projects that stopped after importing footage.

Launch argument `-skipStartupAuth` skips the keychain read at startup, which
is useful for unattended debug launches.

## Data & Storage

- Film data and media live inside each `.rxfilmstudio` package.
- The Remotion runtime, Whisper models, scratch files and the agent store live
  under `~/Library/Application Support/com.rxlab.film-workflow`.

## Testing

```bash
xcodebuild test -project film-workflow.xcodeproj -scheme FlowcyCut -destination 'platform=macOS' -only-testing:FlowcyCutTests
swift test --package-path Packages/RxFilmCore
```

## Releases & Auto-Update

The [filmstudio-core guide](docs/filmstudio-core.md) covers standalone installation,
editing and rendering, both MCP stdio servers and opt-in signed CLI updates on macOS and Linux.
You can [edit and render entirely on Linux](docs/filmstudio-core.md#edit-and-render-entirely-on-linux)
with local media, portable film packages and FFmpeg. The AMD64 and ARM64 archives
bundle MotionSwift. Keep its runtime directory beside the CLI when installing or
upgrading. To continue a Linux edit in the Mac
editor, [convert the portable sequence into a new native film](docs/filmstudio-core.md#return-a-linux-edit-to-the-mac).

The macOS app updates itself with [Sparkle](https://sparkle-project.org). The
feed lives at `https://update.filmstudio.rxlab.app/appcast.xml`, published to GitHub
Pages, and every update is verified against the EdDSA public key baked into
`Info.plist`.

Cutting a release:

1. Run the **Create Release** workflow (`workflow_dispatch`). semantic-release
   reads the commit history, tags, and publishes a GitHub release.
2. Creating that release triggers **Build & Release**
   (`.github/workflows/build.yaml`), which on the self-hosted macOS runner:
   - sets `MARKETING_VERSION` from the tag and archives the app;
   - signs the Sparkle framework's helpers and re-seals the app with the
     Hardened Runtime (`scripts/ci/sign-sparkle.sh`);
   - builds `RxFilmStudio.dmg`, notarizes and staples it
     (`scripts/ci/notary.sh`);
   - generates and signs `appcast.xml` (`scripts/ci/generate-appcast.sh`);
   - packages, tests and notarizes the standalone CLI, then signs the stapled ZIP
     and verifies the signature against the bundled public key
   - uploads the DMG, `filmstudio-core-macos-arm64.zip` and `filmstudio-core.json`
     to the release and deploys the appcast to GitHub Pages.

The Linux jobs build and test four archives. A macOS runner signs a manifest
for each Linux architecture and verifies it before uploading the archives
and manifests to the same release.

Mac app users get the update on next launch, or via **FlowcyCut → Check for
Updates...**.

Dispatch with `gh workflow run create-release.yaml --ref main`. Check both runs
with `gh run list --limit 5` and `gh run watch RUN_ID --exit-status`. Check the
tag and assets with `gh release view --json tagName,assets`, then run
`filmstudio-core check-update` from the downloaded bundle. If a transient
build or Pages failure occurs after tagging, use `gh run rerun RUN_ID --failed`
on **Build & Release**. For a source fix, publish a new version.

Required secrets (org- or repo-level):

| Secret | Purpose |
| --- | --- |
| `SPARKLE_KEY` | EdDSA private key signing the appcast; its public half is `SUPublicEDKey` in `Info.plist` |
| `BUILD_CERTIFICATE_BASE64` / `P12_PASSWORD` | Developer ID certificate imported into the runner keychain |
| `SIGNING_CERTIFICATE_NAME` | Developer ID identity used by Xcode and `codesign` |
| `MACOS_PROVISIONING_PROFILE_BASE64` | Matching Developer ID provisioning profile for `rxlab.film-workflow`. CI reads the signing team and profile UUID from this file. |
| `APPLE_ID` / `APPLE_ID_PWD` / `APPLE_TEAM_ID` | Notarization credentials (`APPLE_ID_PWD` is an app-specific password) |
| `RELEASE_TOKEN` | PAT used by semantic-release, so the created release triggers the build workflow |

Rotating the Sparkle key means updating `SPARKLE_KEY` **and** `SUPublicEDKey`
together — apps already in the wild trust the old public key, so a mismatched
pair silently stops updates from installing.

## License

Except where noted otherwise, the original source code in this repository is
licensed under the [Mozilla Public License 2.0](LICENSE).

MPL-2.0 uses file-level copyleft. If you distribute a modified MPL-covered
file, you must make the source for that file available under MPL-2.0. You can
still combine the covered code with new proprietary files and commercial
services. That balance is intentional: film-workflow is both a complete app
and a foundation for effects, templates, integrations and other extensions.
Commercial work around it is welcome, while improvements to the existing open
source files stay open.

The license does not grant rights to RxLab names, logos or other trademarks.
Third-party code and assets keep their own license terms, and access to RxLab
hosted services or marketplace content is governed separately.

## Notes

- The **Narrative** tab is currently a placeholder (`Coming soon`).
