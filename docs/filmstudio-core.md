# filmstudio-core

## Install on Linux

Choose the archive matching your Linux userspace. AMD64 is the 64-bit x86 build for both AMD and Intel processors. AArch64 uses the ARM64 archive. A machine running a 32-bit ARMv7 userspace uses the ARMv7 archive even if its CPU also supports AArch64.

| Linux target | Release archive |
| --- | --- |
| 32-bit x86 (`i386`/`i686`) | [filmstudio-core-linux-386.tar.gz](https://github.com/rxtech-lab/film-workflow/releases/latest/download/filmstudio-core-linux-386.tar.gz) |
| 64-bit x86 (`amd64`/`x86_64`) | [filmstudio-core-linux-amd64.tar.gz](https://github.com/rxtech-lab/film-workflow/releases/latest/download/filmstudio-core-linux-amd64.tar.gz) |
| 32-bit ARMv7 (`armv7l`/`armhf`) | [filmstudio-core-linux-armv7.tar.gz](https://github.com/rxtech-lab/film-workflow/releases/latest/download/filmstudio-core-linux-armv7.tar.gz) |
| 64-bit ARM (`arm64`/`aarch64`) | [filmstudio-core-linux-arm64.tar.gz](https://github.com/rxtech-lab/film-workflow/releases/latest/download/filmstudio-core-linux-arm64.tar.gz) |

```sh
tar -xzf filmstudio-core-linux-amd64.tar.gz
install -D -m 0755 filmstudio-core "$HOME/.local/bin/filmstudio-core"
"$HOME/.local/bin/filmstudio-core" --version
```

The executable is statically linked. Install `ffmpeg` and `ffprobe` from your distribution for import and export. H.264 export needs an FFmpeg build with `libx264` and AAC support. Add `~/.local/bin` to your PATH. Upgrade by installing the binary from a newer archive.

On Linux, `film create` creates a portable `.rxfilmstudio` package. The CLI supports local footage import, caption cue creation and SRT export, workspace layouts, timeline edits and gap closure, and MP4/MOV exports with audio and optional selectable subtitles. The [refinement example below](#a-refinement-pass) also works on Linux. Run `filmstudio-core schema` for the platform's supported methods. `serve --stdio` and `mcp --film` expose those operations over stdin/stdout. The Linux JSON-RPC server handles requests sequentially and uses a per-package file lock for each operation. For an interrupted one-shot render, SIGINT or SIGTERM cancels FFmpeg and removes the staged output.

Keep the entire portable package together when moving it between Linux machines. Linux exports support basic video and still-image layers, clip opacity and volume, timeline background color, audio mixing, and caption cues. ARMv6 and older processors are outside the release matrix.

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

Choose a sequence ID from the snapshot's `records` with kind `sequence`. The importer creates a new film ID, preserves sequence, track, clip and source IDs, and copies the media referenced by that sequence. It accepts Apple document formats 1 and 2 and timeline formats 2 and 3 with package-local imported video, audio, or images on video and audio lanes. It rejects missing and externally linked media, caption and composition sources, storyboard links, non-default transforms, retiming, installed effects, and transitions. The portable copy contains the selected sequence and its media. Apple projects retain other sequences, folders, render history, and source metadata. Apple apps cannot open the portable store.

You can also run the Apple CLI directly from Linux via OpenSSH. Use a Mac with the Apple CLI installed at `~/.local/bin/filmstudio-core`, or set `FILMSTUDIO_APPLE_CLI` to its absolute path on that Mac. The SSH alias must already support noninteractive authentication. Film, media, and output paths refer to the Mac.

```sh
filmstudio-core --apple-host edit-mac sequence render \
  --film '/Volumes/Films/Source.rxfilmstudio' --sequence-id "$sequence_id"
```

The Apple-host mode runs the existing CLI with its SwiftData writer, effect registry, render engine and Flowcy account. It streams the remote CLI's output and exit status, including for `serve --stdio` and `mcp`. The Mac owns authentication, including any browser sign-in. The Linux CLI removes its local `FLOWCY_ACCESS_TOKEN` from the SSH child environment. Use this mode for features such as generated takes, localized captions, legacy SwiftData edits, Blender, Apple capture, and Apple render effects.

### Render a composition on Linux

On Ubuntu 24.04 amd64 or ARM64, install `@motionswift/cli` in a trusted MotionSwift-compatible project and install the matching runtime libraries. The project must provide a Remotion entry point and a composition ID. The command runs the project's installed renderer and accepts optional inline JSON props. [MotionSwift Linux runtime requirements](https://github.com/rxtech-lab/MotionSwift/blob/main/docs/npm-release.md#linux-build-jobs)

```sh
filmstudio-core composition render --project "$PWD/motion" --entry src/index.tsx \
  --composition-id Main --props '{"title":"Trailer"}' --output "$PWD/Title.mp4"
filmstudio-core footage import --film "$PWD/Portable.rxfilmstudio" --path "$PWD/Title.mp4"
```

The export becomes ordinary media in your Linux timeline. Live composition layers and installed Apple effects or transitions still require the Apple renderer. The effects catalog calls Core Image to apply registered effect and transition definitions. The Linux FFmpeg renderer has no equivalent registry. MotionSwift does not ship a Linux renderer for 32-bit x86 or ARMv7.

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

For Flowcy generation, job resume, transcription and translation, use Apple-host mode with an Apple project.

## Install the standalone CLI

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

Both the native client and one-shot commands first look for a same-user socket recorded in the film's `.core.lock`. They start a helper if no live owner is reachable. A direct `serve --stdio --film "$film"` always tries to own the film and reports `film.locked` when there is already a writer. Add `--no-attach` to opt out of socket sharing. Leave the lock file in place after shutdown. Kernel ownership ends when the daemon releases its descriptor or exits. A stale PID in that file does not prevent recovery. Debug builds also accept `--resources-dir` or `FILMSTUDIO_RESOURCES_DIR` to locate MotionSwift resources. SwiftPM Release builds use the embedded bundles.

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

On Linux, verify the actual release archive. Pass `--emulator qemu-arm` or `--emulator qemu-i386` when a matching native userspace is unavailable. The test requires Python 3, FFmpeg and a free local port 53682. It uses a fake browser, a temporary configuration directory and local OAuth and Flowcy fixtures.

```sh
bash scripts/ci/package-linux-cli.sh amd64 0.0.0-local output/linux-cli
python3 scripts/test-filmstudio-linux.py output/linux-cli/filmstudio-core-linux-amd64.tar.gz \
  --arch amd64 --version 0.0.0-local
```

On macOS, run these checks from the repository root with `core` set to the standalone or embedded executable path. The scripts use disposable films. The Flowcy test supplies a local HTTP fixture and spends no credits.

```sh
python3 scripts/test-filmstudio-core.py "$core" --render
python3 scripts/test-filmstudio-render.py "$core"
python3 scripts/test-filmstudio-flowcy.py "$core"
python3 scripts/test-filmstudio-desktop-mcp.py "$core"
swift test --package-path Packages/RxFilmCore --no-parallel
```

The first script checks the CLI, RPC and MCP sessions, locking, cancellation and recovery. The second exercises rendering, localized captions and installed asset fixtures. The third exercises generation, authentication, billing errors and job recovery.
The fourth checks the desktop bridge against a loopback server. Package tests cover update timing, version ordering, signatures and replacement while a film is open.
