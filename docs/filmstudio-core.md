# filmstudio-core

## Install on Linux

Choose the archive matching your Linux userspace. AMD64 is the 64-bit x86 build for both AMD and Intel processors. AArch64 uses the ARM64 archive. A machine running a 32-bit ARMv7 userspace uses the ARMv7 archive even if its CPU also supports AArch64.

| Linux target | Release archive |
| --- | --- |
| 32-bit x86 (`i386`/`i686`) | [filmstudio-core-linux-386.tar.gz](https://github.com/rxtech-lab/film-workflow/releases/latest/download/filmstudio-core-linux-386.tar.gz) |
| 64-bit x86 (`amd64`/`x86_64`) | [filmstudio-core-linux-amd64.tar.gz](https://github.com/rxtech-lab/film-workflow/releases/latest/download/filmstudio-core-linux-amd64.tar.gz) |
| 32-bit ARMv7 (`armv7l`/`armhf`) | [filmstudio-core-linux-armv7.tar.gz](https://github.com/rxtech-lab/film-workflow/releases/latest/download/filmstudio-core-linux-armv7.tar.gz) |
| 64-bit ARM (`arm64`/`aarch64`) | [filmstudio-core-linux-arm64.tar.gz](https://github.com/rxtech-lab/film-workflow/releases/latest/download/filmstudio-core-linux-arm64.tar.gz) |

For Ubuntu 24.04 amd64 or ARM64, install the shared libraries below. The archive includes the native MotionSwift renderer, Swift libraries, TypeScript, esbuild, FFmpeg helpers and third-party notices. No Node or npm installation is required. Keep the `MotionSwift` directory beside the real executable. The example installs into a new directory so an upgrade cannot leave files from a previous renderer.

```sh
sudo apt-get install -y ca-certificates libjavascriptcoregtk-4.1-0 libfontconfig1 \
  libavdevice60 libcurl4t64 libxml2 fonts-dejavu-core
mkdir -p "$HOME/.local/bin" "$HOME/.local/lib"
install_dir=$(mktemp -d "$HOME/.local/lib/filmstudio-core.XXXXXXXX")
tar -xzf filmstudio-core-linux-amd64.tar.gz -C "$install_dir"
ln -sfn "$install_dir/filmstudio-core" "$HOME/.local/bin/filmstudio-core"
"$HOME/.local/bin/filmstudio-core" --version
```

Change the archive name for ARM64. Add `~/.local/bin` to your PATH. Linux uses the system FFmpeg and FFprobe when available and can use the bundled helpers when they are missing. The renderer requires glibc 2.38 or newer and the matching library versions above.

For 386 or ARMv7, use the same extraction and symlink steps with your architecture's archive. These packages contain only the static executable. Install FFmpeg and FFprobe with H.264 (libx264), AAC and the libass filter for burned-in captions. Install fonts covering the scripts used in your film. MotionSwift has no Linux renderer for those CPUs.

### Edit and render entirely on Linux

After installation, you can create, edit, reopen and export a portable film offline. You do not need a Mac, an Apple project, an account or a running server. This example reads a local video named `input.mp4` and uses Python 3 to extract the two IDs.

```sh
film="$PWD/Local.rxfilmstudio"
filmstudio-core film create --film "$film"
source_id=$(filmstudio-core footage import --film "$film" --path "$PWD/input.mp4" |
  python3 -c 'import json,sys; print(json.load(sys.stdin)["sourceID"])')
sequence_id=$(filmstudio-core sequence create --film "$film" --name Cut --width 1280 --height 720 --fps 24 |
  python3 -c 'import json,sys; print(json.load(sys.stdin)["sequenceID"])')
filmstudio-core sequence add-clip --film "$film" --sequence-id "$sequence_id" --source-id "$source_id" --start 1
filmstudio-core sequence close-gap --film "$film" --sequence-id "$sequence_id" --start 0
filmstudio-core sequence render --film "$film" --sequence-id "$sequence_id" --output-dir "$PWD/exports"
```

Each command opens the film again. `footage import` copies the media into the film. To move it between Linux machines, close any shared session and copy the entire `Local.rxfilmstudio` directory. Use `document snapshot --film "$film"` to recover the sequence ID later. Omit `--output-dir` to save a version inside the film.

The portable writer stores a format 3 `Document.json`, the project in `Portable.json` and media in the package. The renderer uses FFmpeg and, for editable compositions, MotionSwift. Fonts, color, blur, transition sampling and encoded frames can differ from Apple output. Use a rendered movie for custom Apple effects or a reviewed 3D film. Native SwiftData stores, Apple capture and local MLX generation remain specific to the Mac.

### Signed updates on Linux

After installing through the symlink above, use `filmstudio-core check-update` or `filmstudio-core update --check`. Close persistent sessions and run `filmstudio-core update` to install. Use `update --auto on` to allow one background update attempt per day after a successful one-shot command. Use `update --auto off` to disable it. Automatic updates default to off.

The release job signs a separate manifest for each architecture with the project's Sparkle key. The Linux CLI checks the Ed25519 signature, archive name and version before downloading. It checks the SHA-256 digest before extracting, validates the staged executable and bundled tools, and atomically switches the launcher symlink. The previous directory remains available for rollback. Launch through the user-owned symlink to update. For a directly copied executable, install a complete archive manually.

Older releases without a signed Linux manifest cannot be installed through the updater. Install the first release that includes the updater manually. Never use a missing or invalid manifest as permission to accept an unsigned update.

### Linux command compatibility

The portable CLI shares the 42 method definitions and 36 film MCP tool definitions with the Mac CLI. Linux also offers `film import-apple-sequence`, `composition render` and `auth logout`. Inspect `filmstudio-core schema` for the current command inputs. The Linux schema hash includes those additional methods.

| Area | Native Linux behavior |
| --- | --- |
| Documents | `film create` writes a portable video package. `document apply-changes` checks the revision and can commit records and staged media together. |
| Editing | Recording and media import, workspace layouts, sequences, ripple inserts, linked gap edits, localized captions, preview deltas and caption export to SRT, WebVTT, plain text or JSON. Exports require a new file path. |
| Rendering | FFmpeg H.264 or HEVC in MP4 or MOV, AAC audio in M4A, video and overlay layers, fit, fill, stretch, scale, position, opacity, reverse playback, speed changes, built-in effects and transitions, audio mixing and captions. Both CLIs burn captions into video by default. |
| Compositions | Multi-file editing on all four targets. On amd64 and ARM64 the bundled renderer handles stills, versioned movies, ProRes 4444 alpha and composition layers. CPU rendering can differ from Apple Metal output. |
| Sessions | `serve --stdio --film` owns a portable package. Other same-user CLI and MCP calls attach through a private Unix socket. RPC peers receive `document.changed` events with the originating client ID. Requests execute serially with separate credentials, limits and cancellation per connection. |
| Desktop | `mcp --desktop` connects to the local loopback port. For a remote Mac, first forward that port to the running editor with SSH and configure `FILMSTUDIO_MCP_TOKEN`. |

A Linux MCP client starts a shared session if none is active. One-shot commands can operate directly on a closed portable film. `--no-attach` requests exclusive operation and reports `film.locked` for an active session. Leave `.core.lock` and `.portable.lock` in place. The OS releases ownership when the final client disconnects or the owner dies. A direct socket client must supply its own host token for Flowcy. The owner’s environment and saved credentials stay private. Use `serve --stdio --parent-pid PID` to stop the server when its parent exits.

### Edit a portable timeline

Read `sequence get` and pass the edited `timeline` object to `sequence apply-edit` with `--expected-sequence-revision` from the response and a new `--mutation-id`. A ripple insert inside a clip splits its source range and moves any trailing transition to the new tail. Ripple insertion fails if it would separate linked clips. Closing a gap moves linked clips together.

Add effects to a picture clip's `effects` array and transitions to the timeline's `transitions` array. Give each instance a unique UUID as `id`, a `definitionID`, a `parameters` object and an `isEnabled` flag.

| Definition | Parameters |
| --- | --- |
| `rx.brightness-contrast` | `brightness` from −1 to 1, `contrast` from 0 to 4 |
| `rx.saturation` | `amount` from 0 to 2 |
| `rx.gaussian-blur` | `radius` from 0 to 10 as a percentage of the shorter canvas edge |
| `rx.cross-dissolve` | `curve` of `Linear` or `Ease In Out` |
| `rx.fade-color` | `color` as `#RRGGBB` |
| `rx.directional-wipe` | `direction` of `Left`, `Right`, `Up` or `Down` |

Transitions also need a `duration` in seconds and an `attachment`. Use `{"start":{"_0":"CLIP_UUID"}}` or `{"end":{"_0":"CLIP_UUID"}}` for an edge. Use `{"between":{"outgoing":"LEFT_UUID","incoming":"RIGHT_UUID"}}` at a cut between touching clips on the same picture track. Replace the placeholders with actual clip IDs. Transitions must fit the clips and cannot overlap on a clip. A joined dissolve or wipe uses available source frames beyond the cut, holding the nearest frame where needed. Audio timing and the length of the cut stay unchanged.

### Commit media and records together

Use `footage import` for a single asset. For a batch, send `document apply-changes` with the current `expectedRevision`, a unique `mutationID`, `changes` containing `updated` and `deleted`, and a `files` array. Each staged file has a package-relative `path` and an absolute local `file:///` URL as `source`. Use `previous` for replacements and deletions, `staged` for the incoming file stamp and `removed: true` for a deletion. Each stamp contains `bytes` and `modified` in seconds since 2001-01-01 UTC. A stale stamp returns `media.conflict`. If validation or saving fails, the writer rolls back the file changes.

For a new `imported` record, key `updated` by uppercase UUID and supply `fields` with `name`, `kind` (`video`, `audio` or `image`) and `relativePath` matching the staged `Media/Imported/<UUID>.<extension>`. A new `sequence` record takes `name` and `timeline` in `fields`. Existing records use the fields from `document snapshot`. Remove a footage record and its clip references before or in the same change as its file. Use `remotion write-files` or `remotion edit-files` for editable composition sources stored in `Portable.json`.

### Work with an existing Apple project

For a native Linux edit, export a snapshot with the Apple CLI. Close the Apple project and keep it closed while copying the package and its snapshot. Use an unfiltered snapshot to include the sequence and its footage records.

```sh
# On the Mac
filmstudio-core document snapshot --film "$PWD/Source.rxfilmstudio" > Source.snapshot.json

# On Linux after copying the package and snapshot
filmstudio-core film import-apple-sequence --film "$PWD/Portable.rxfilmstudio" \
  --source "$PWD/Source.rxfilmstudio" --snapshot "$PWD/Source.snapshot.json" \
  --sequence-id "$sequence_id"
```

Choose a sequence ID from the snapshot's `records` with kind `sequence`. The importer creates a new film ID, preserves sequence, track, clip and source IDs, and copies the media referenced by that sequence. It accepts Apple document formats 1 and 2 and timeline formats 2 and 3. It copies package-local imported video, audio and images, the active caption version with segment IDs and translations, and editable MotionSwift composition source trees under `Remotion/<id>/src` and `translations/<language>/src`. Keep those directories with the source film. Only render source code from trusted projects.

Position, scale, fit, playback rate, reverse flags, linked groups, track aliases, pinned tracks, caption styles, per-clip languages and the six built-in modifiers above carry over. The importer rejects incomplete caption snapshots, missing or externally linked media, compositions with external assets, storyboard links and enabled custom effects or transitions. Preserve the Apple original for other sequences, folders, version history, source metadata and Apple-only features.

### Return a Linux edit to the Mac

The Linux CLI writes a format 3 portable package. After editing, close the session and copy the **whole** package back to the Mac. Use the Mac CLI to convert one sequence into a new native format 2 project before opening it in the editor.

```sh
# On the Mac, use the sequence ID from the portable film.
filmstudio-core film import-portable-sequence \
  --source "$PWD/Portable.rxfilmstudio" --sequence-id "$sequence_id" \
  --film "$PWD/Edited.rxfilmstudio"
```

The command uses the native writer. It copies referenced media, including generated takes as imported assets, and recreates editable compositions, caption segments and translations. It keeps track and clip IDs. The result includes the new `filmID`, `sequenceID` and a `sourceIDs` mapping from portable to native media IDs. Use the **new** sequence ID for subsequent commands. This creates a separate project without merging unrelated assets, job history or previous renders. Existing destinations and symlinked media are rejected.

### Run the Apple implementation from Linux

SwiftData, AVFoundation, Metal and Core Image are unavailable in the Linux Swift toolchain. Linux never writes a SwiftData library.

You can also run the Apple CLI directly from Linux via OpenSSH. Use a Mac with the Apple CLI installed at `~/.local/bin/filmstudio-core`, or set `FILMSTUDIO_APPLE_CLI` to its absolute path on that Mac. The SSH alias must already support noninteractive authentication. Film, media, and output paths refer to the Mac.

```sh
filmstudio-core --apple-host edit-mac sequence render \
  --film '/Volumes/Films/Source.rxfilmstudio' --sequence-id "$sequence_id"
```

The Apple-host mode runs the existing CLI with its SwiftData writer, effect registry, render engine and Flowcy account. It streams the remote CLI's output and exit status, including for `serve --stdio` and `mcp`. The Mac owns authentication, including any browser sign-in. The Linux CLI removes its local `FLOWCY_ACCESS_TOKEN` from the SSH child environment. Use this mode when the operation needs the exact Apple implementation, including SwiftData editing, Apple capture and installed effects.

### Export a portable timeline

Both CLIs save a version inside the film when you omit `--output-dir`. The result includes `renderID` and `version`. Use `document snapshot` to find the corresponding `sequenceRender` record. New portable records include package-relative movie and caption paths, language, timing, dimensions, and a JPEG thumbnail when available. Older Linux records retain their existing names and version numbers.

Pass `--output-dir` to export outside the film without changing its revision or history. The file uses the sequence name. If that movie exists, the CLI appends a number, for example `Preview 2.mov`. An existing subtitle file at the chosen destination stops the export and stays intact.

Without `--options`, video export uses H.264, AAC and burned-in captions. The explicit options object selects each stream independently. Include `"audio":"aac"` when you want sound with video. The resolution choices are `source`, `p480`, `p720`, `p1080`, `p1440` and `p2160`. They preserve aspect ratio and round the dimensions to even pixels.

```sh
# Burn the transcript above its French translation and write both WebVTT files.
filmstudio-core sequence render --film "$film" --sequence-id "$sequence_id" \
  --captions '{"burnInLanguage":"fr","burnInBilingual":true,"savesFiles":true,"fileLanguages":["","fr"],"sidecarFormat":"vtt"}'

# Deliver separate subtitle tracks in a 720p movie.
filmstudio-core sequence render --film "$film" --sequence-id "$sequence_id" \
  --options '{"video":"h264","audio":"aac","resolution":"p720","captions":"embedded"}' \
  --captions '{"trackLanguages":["","fr"]}'

# Export just the mixed audio as an M4A file.
filmstudio-core sequence render --film "$film" --sequence-id "$sequence_id" --options '{"audio":"aac"}'
```

Caption delivery accepts `burnIn`, `embedded`, `sidecar` or `none`. For `sidecar`, choose `trackLanguages` and `sidecarFormat` (`srt` or `vtt`). The empty language code selects the transcript. Linux burn-in uses FFmpeg’s libass filter and installed fonts. Font substitution, layout, background and stroke drawing can differ from the Mac. Embedded subtitles and sidecars retain text and timings. Portable transcript JSON has segment timings and translations, without speaker or word-level timing data.

### Render a composition on Linux

Use a trusted MotionSwift-compatible project with an entry point and a composition ID. `composition render` uses the renderer beside the executable. A standalone binary copied without its runtime can still use an explicitly supplied project's `node_modules/.bin/motionswift`. See the [MotionSwift Linux runtime requirements](https://github.com/rxtech-lab/MotionSwift/blob/main/docs/npm-release.md#linux-build-jobs).

```sh
filmstudio-core composition render --project "$PWD/motion" --entry src/index.tsx \
  --composition-id Main --props '{"title":"Trailer"}' --output "$PWD/Title.mp4"
filmstudio-core footage import --film "$PWD/Portable.rxfilmstudio" --path "$PWD/Title.mp4"
```

The imported export is a fixed movie. For an editable layer, create Remotion footage in a portable film and use the same [source editing commands](#compositions-with-several-files) as on Mac. The film stores its source files in the portable document. Timeline export renders temporary layers. Only `remotion render` adds a standalone version.

```sh
id=$(filmstudio-core footage create --film "$film" --kind remotion --name Title | jq -r .id)
filmstudio-core remotion screenshot --film "$film" --footage-id "$id" --frame 0
filmstudio-core remotion render --film "$film" --footage-id "$id"
filmstudio-core sequence add-clip --film "$film" --sequence-id "$sequence_id" --source-id "remotion:$id"
```

### Sign in and discover Flowcy models on Linux

Browser sign-in requires a public OAuth client that allows `http://127.0.0.1:53682/callback`. The production FlowcyCut client currently rejects that URI with `invalid_redirect_uri`. Use a client with the callback already registered, or continue to use `FLOWCY_ACCESS_TOKEN` for the production catalog.

```sh
filmstudio-core auth login
filmstudio-core models list --auth standalone --capability video
```

Sign-in uses OAuth with PKCE. The CLI prints the link to stderr, tries `xdg-open`, and waits up to three minutes for a callback on `http://127.0.0.1:53682/callback`. Use `auth login --no-browser` to open the link yourself. For remote Linux sessions, connect with `ssh -L 53682:127.0.0.1:53682 your-linux-host`, run `filmstudio-core auth login --no-browser` there, and open the printed link in your local browser.

Linux saves access and refresh tokens in an unencrypted, owner-only file (0600) under `${XDG_CONFIG_HOME:-$HOME/.config}/filmstudio-core/` (0700). Keep this directory private. Run `filmstudio-core auth logout` to delete the local credentials for the current configuration. This leaves your browser session and any environment token intact.

Use `--auth standalone` to reuse the saved login. The CLI refreshes tokens within 30 seconds of expiry and retries a rejected catalog request once after refreshing. If the refresh grant expires, sign in again. For JSON-RPC, set `"auth":{"mode":"standalone"}` in `initialize`. For MCP, launch with `--auth standalone` after signing in separately. Sign-in and sign-out are excluded from MCP tools.

By default, `models list` uses `FLOWCY_ACCESS_TOKEN` (`--auth env`). Scripts manage that token's refresh. The catalog defaults to `https://flowcy.dev` and reads models without submitting a job. A `FLOWCY_BASE_URL` override uses separate saved credentials. The Linux CLI defaults to the FlowcyCut public OAuth client with the `openid` scope and `https://auth.rxlab.app`. Set `AppAuthClientID`, `AppAuthIssuer`, or `AppAuthScopes` consistently for login and later commands when using a different registration.

Portable films support Flowcy prompt-based image, video, music and Gemini narration takes, asynchronous video and music resume, caption translation and single-upload transcription. Supply an audio or video file with `footage create --kind caption --path …` for transcription. The CLI extracts audio and sends it directly to the presigned storage URL. Oversized audio, timing fallbacks, advanced narration and local MLX generation still need the Mac. Generation and caption jobs can spend plan credits. Use `--estimate` before generation, provide a unique `--idempotency-key` per take and reuse that key after an interruption. Generation limits do not cover caption jobs.

A JSON-RPC host can initialize in `host` mode and pass its own token with `auth.setToken`. Environment and standalone sessions cannot change the credential destination through RPC.

## Install the standalone CLI on macOS

On Apple silicon with macOS 26.2 or newer, download [filmstudio-core-macos-arm64.zip](https://github.com/rxtech-lab/film-workflow/releases/latest/download/filmstudio-core-macos-arm64.zip) from GitHub Releases. Extract it and keep the entire `FilmStudioCore.app` bundle together. It includes the renderer and worker. No editor installation is needed for headless commands.

For a first install, run these commands in the folder containing the extracted bundle. Use a writable location so the CLI can install updates. The commands stop if either destination already exists.

```sh
mkdir -p "$HOME/Applications" "$HOME/.local/bin" &&
  test ! -e "$HOME/Applications/FilmStudioCore.app" &&
  mv FilmStudioCore.app "$HOME/Applications/" &&
  ln -s "$HOME/Applications/FilmStudioCore.app/Contents/MacOS/filmstudio-core" "$HOME/.local/bin/filmstudio-core" &&
  "$HOME/.local/bin/filmstudio-core" --version
```

Add `~/.local/bin` to your PATH. The version response includes the release's `coreVersion`, the independent `protocolVersion` and the `distribution` (`standalone` or `embedded`).

| Command | Behavior |
| --- | --- |
| `filmstudio-core check-update` or `filmstudio-core update --check` | Report the latest release and whether an update is available without installing it. |
| `filmstudio-core update` | Verify the standalone ZIP signature, code signature, bundle identity and version, then swap the bundle atomically. |
| `filmstudio-core update --auto on` | Opt in to a background update after a successful one-shot command, at most once per day. |
| `filmstudio-core update --auto off` | Disable automatic updates (the default). |

Close active film sessions before installing. If an update is blocked, finish the active session and run `update` again. The embedded CLI updates with the desktop app through Sparkle.

## Use the embedded CLI

In RxFilmStudio, choose **Install Command-Line Tool…** from the application menu. The launcher lives at `~/.local/bin/filmstudio-core`. Add `~/.local/bin` to your PATH and run `filmstudio-core --version` to verify the installation. The installer only replaces launchers it recognizes. Reinstall the launcher after moving the app. Keep the helper at `Contents/MacOS/filmstudio-core` so it can find the app's bundled resources.

RxCode can resolve the current install using AppKit.

```swift
import AppKit

guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "rxlab.film-workflow")
else { throw CocoaError(.fileNoSuchFile) }
let coreURL = app.appendingPathComponent("Contents/MacOS/filmstudio-core")
```

The CLI returns one JSON value per command on stdout. Diagnostics go to stderr. Run `filmstudio-core schema` for method names, parameter schemas, mutation flags and the protocol version. Use `--help` for commands. Method names map to kebab-case commands and flags. For example, `sequence.closeGap` with `sequenceID` maps to `sequence close-gap --sequence-id …`. Pass nested objects or arrays as quoted JSON, or use `--params '{"sequenceID":"…"}'`. Paths in direct protocol requests should be absolute.

## A refinement pass

Run this example from a directory containing `input.mov`. It creates a new film, imports the movie, closes a one-second gap at the start of the timeline and exports the cut. The example uses `jq` for reading IDs. To add a cut to an existing film, set `film` to its path and skip the create command.

```sh
film="$PWD/Example.rxfilmstudio"
filmstudio-core film create --film "$film" --json
source_id=$(filmstudio-core footage import --film "$film" --path "$PWD/input.mov" | jq -r .sourceID)
sequence=$(filmstudio-core sequence create --film "$film" --name Cut | jq -r .sequenceID)
filmstudio-core sequence add-clip --film "$film" --sequence-id "$sequence" --source-id "$source_id" --start 1
filmstudio-core sequence find-gaps --film "$film" --sequence-id "$sequence" | jq .gaps
filmstudio-core sequence close-gap --film "$film" --sequence-id "$sequence" --start 0
filmstudio-core sequence render --film "$film" --sequence-id "$sequence" --output-dir "$PWD/exports" --container mp4
```

For targeted caption edits, find the caption ID in `footage list`, then use `caption list-segments --caption-id …` and `caption update-segment --caption-id … --segment-id … --text …`. Include `--film "$film"` with each command. Set `--language` on the relevant commands for localized cuts. Export captions using `caption export --path output.srt --caption-id …`.

### Compositions with several files

A composition's source is a small project below `src/`. `src/Composition.tsx` exports `MyComposition` and can import other files, such as `./theme` or `./scenes/City`. Three methods work on these files:

| Method | Behavior |
| --- | --- |
| `remotion.readFiles` | Returns every source file, or only the given `paths`. |
| `remotion.writeFiles` | Creates or replaces `files` (`[{path, source}]`) and removes `deletePaths`. |
| `remotion.editFiles` | Applies `edits` (`[{path, oldString, newString}]`) in order. Each `oldString` must match exactly one place in its file. |

Every call is applied completely or not at all. Files are saved without compiling them, so a file with a mistake stays in the project and can be repaired with a small edit. Use `remotion.screenshot` to compile the project and see its errors. These methods need `coreVersion` 1.16.0 or later.

### Auth, budgets and retries

By default scripts read `FLOWCY_ACCESS_TOKEN`. The caller owns token refresh. Run `filmstudio-core auth login` for browser sign-in and specify `--auth standalone` on subsequent commands to use the CLI's own credentials. Model defaults can be set via `--models '{"image":"…","video":"…"}'`. Host clients send credentials only in the JSON-RPC connection, using `initialize` and `auth.setToken`.

Set `item` to the ID of a prepared video footage item and request an estimate. Inspect the credit count and model before submitting a paid job. Retain the key printed below if the command is interrupted.

```sh
filmstudio-core generate video --film "$film" --footage-id "$item" --estimate
key=$(uuidgen)
echo "$key"
```

After approving the cost, submit the request. This command rejects estimates above 20 credits.

```sh
filmstudio-core generate video --film "$film" --footage-id "$item" --idempotency-key "$key" --max-credits 20
```

After an interruption, check for an accepted job and resume with the original key.

```sh
filmstudio-core generate status --film "$film" --footage-id "$item"
filmstudio-core generate resume --film "$film" --footage-id "$item" --idempotency-key "$key"
```

Choose a fresh key per intended take and retain it across retries. Each one-shot invocation has its own session budget. For multiple generation requests against a shared cap, use a persistent connection with `initialize.params.maxCredits`.

| Exit | Meaning |
| --- | --- |
| 0 | Success |
| 1 | Other failure |
| 2 | Bad parameters, command or JSON |
| 3 | Film locked. Inspect error.data for the owner's PID, host and version |
| 4 | Flowcy sign-in required |
| 5 | Billing or credit limit |
| 6 | Cancelled |

## Persistent hosts and MCP

Use `filmstudio-core mcp --film "$film"` as an MCP stdio server. The caller selects the film at launch. Use `tools/list` to discover the available operations. For example, `sequence.closeGap` becomes `sequence_close_gap` and its arguments keep their JSON names, such as `sequenceID`. The [desktop HTTP server](agent-tools.md) also accepts legacy arguments and handles project selection.

For the full desktop tool list, including project selection, storyboard and 3D tools, enable **Settings → MCP Server** in the running editor. Set `FILMSTUDIO_MCP_TOKEN` in the MCP client's environment to the server token. Launch `filmstudio-core mcp --desktop` over stdio. If Settings shows a different port, add `--port` with that number (default 7711). Each connection has its own selected film. Closing stdin releases the desktop session. The desktop token is separate from `FLOWCY_ACCESS_TOKEN`.

For a persistent native session, link the `FilmCoreProtocol` product from `Packages/RxFilmCore`. Pass the resolved executable URL, film URL and access token to the client.

```swift
import FilmCoreProtocol

let client = FilmRPCClient()
let handshake = try await client.connect(
    film: filmURL, executable: coreURL,
    initialize: ["auth": .object(["mode": .string("host"), "accessToken": .string(token)])]
)
let snapshot = try await client.call("document.snapshot")
try await client.disconnect()
```

On macOS, both the native client and one-shot commands first look for a same-user socket recorded in the film's `.core.lock`. They start a helper if no live owner is reachable. A direct `serve --stdio --film "$film"` always tries to own the film and reports `film.locked` when there is already a writer. Add `--no-attach` to opt out of socket sharing. Leave the lock file in place after shutdown. Kernel ownership ends when the daemon releases its descriptor or exits. A stale PID in that file does not prevent recovery. Debug builds also accept `--resources-dir` or `FILMSTUDIO_RESOURCES_DIR` to locate MotionSwift resources. SwiftPM Release builds use the embedded bundles.

The native wire format is newline-delimited JSON-RPC 2.0. Initialize first and wait for each reply before sending a dependent request. Omit `--film` for a deferred `film.open` or `film.create` request with a `path` parameter.

```jsonl
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"1.0.0","auth":{"mode":"env"}}}
{"jsonrpc":"2.0","id":2,"method":"document.snapshot"}
{"jsonrpc":"2.0","id":3,"method":"sequence.render","params":{"sequenceID":"…"}}
{"jsonrpc":"2.0","method":"$/cancelRequest","params":{"id":3}}
{"jsonrpc":"2.0","id":4,"method":"session.disconnect"}
```

Hosts should correlate responses by ID and consume `document.changed`, `job.progress`, `render.progress` and `session.closing` separately. On a changed session ID or missed revision, fetch a fresh snapshot. Use `sequence.applyEdit` with the canonical timeline's ID, `expectedSequenceRevision` and a unique `mutationID` for a completed edit. Refresh and reconcile conflicts before retrying. Revision numbers are valid only within the daemon session. A final `session.disconnect` response acknowledges the save and WAL checkpoint. Daemons stay alive while another client is connected.

## Updating Film Studio

Close open films and disconnect persistent clients before updating. If a helper is still running when installation begins, Film Studio waits or asks you to finish active sessions. A helper started during installation can report error `-32005`. After the update, resolve the executable again, create a fresh client, repeat the handshake and fetch a new snapshot. Check the saved state before replaying interrupted edits.

## Local verification

The Linux release test creates a portable cut from local files, removes the original inputs and checks decoded frames, effects, transitions, linked edits and rollback. It also exercises concurrent MCP startup, RPC notifications, stale owner recovery, token isolation, translated Apple imports, transforms and reversed media. Run `go -C filmstudio-core/linux test -race ./...` for cancellation, media transactions, signature rejection, archive validation and atomic replacement checks.

To verify a signed package on its native Linux architecture, set `FILMSTUDIO_TEST_RELEASE_DIR` to the directory containing the archive and signed JSON manifest and `FILMSTUDIO_TEST_RELEASE_PUBLIC_KEY` to the corresponding base64 public key. For a cross-compiled test running under QEMU, set `FILMSTUDIO_TEST_EMULATOR` to the same emulator so the test can launch the staged executable. These variables are only read by the Go test binary.

The archive test uses the existing macOS Flowcy fixture and renders actual compositions on both 64-bit targets. Packaging verifies the pinned MotionSwift npm tarball against its SHA-512 digest. To build offline with cached modules, set `MOTIONSWIFT_ARCHIVES` to the directory containing `cli-linux-x64-1.5.0.tgz` or `cli-linux-arm64-1.5.0.tgz`. After changing `FilmMethod.all`, regenerate the Linux command table with `python3 scripts/sync-linux-methods.py "$core"` using the rebuilt Mac binary, then implement and test the affected behavior on Linux. Mac CI uses `--check` to detect drift.

Use Ubuntu 24.04 with the libraries above for native rendering tests. Pass `--emulator qemu-arm` or `--emulator qemu-i386` when a matching native userspace is unavailable. The test requires Python 3, FFmpeg and a free local port 53682. It uses a fake browser, a temporary configuration directory and local OAuth and Flowcy fixtures.

```sh
bash scripts/ci/package-linux-cli.sh amd64 0.0.0-local output/linux-cli
python3 scripts/test-filmstudio-linux.py output/linux-cli/filmstudio-core-linux-amd64.tar.gz \
  --arch amd64 --version 0.0.0-local
```

On macOS, run these checks from the repository root with `core` set to the standalone or embedded executable path. The scripts use disposable films. The Flowcy test supplies a local HTTP fixture and spends no credits.

```sh
python3 scripts/test-filmstudio-core.py "$core" --render
python3 scripts/test-filmstudio-render.py "$core"
python3 scripts/test-filmstudio-portable-import.py "$core"
python3 scripts/test-filmstudio-flowcy.py "$core"
python3 scripts/test-filmstudio-desktop-mcp.py "$core"
swift test --package-path Packages/RxFilmCore --no-parallel
```

The first script checks the CLI, RPC and MCP sessions, locking, cancellation and recovery. The second exercises rendering, localized captions and installed asset fixtures. The portable import test checks native reopening, media independence, rendering and failure cleanup. The Flowcy test covers generation, authentication, billing errors and job recovery. The desktop bridge test uses a loopback server. Package tests cover update timing, version ordering, signatures and replacement while a film is open.
