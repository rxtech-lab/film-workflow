# filmstudio-core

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

Run these checks from the repository root with `core` set to the standalone or embedded executable path. The scripts use disposable films. The Flowcy test supplies a local HTTP fixture and spends no credits.

```sh
python3 scripts/test-filmstudio-core.py "$core" --render
python3 scripts/test-filmstudio-render.py "$core"
python3 scripts/test-filmstudio-flowcy.py "$core"
python3 scripts/test-filmstudio-desktop-mcp.py "$core"
swift test --package-path Packages/RxFilmCore --no-parallel
```

The first script checks the CLI, RPC and MCP sessions, locking, cancellation and recovery. The second exercises rendering, localized captions and installed asset fixtures. The third exercises generation, authentication, billing errors and job recovery.
The fourth checks the desktop bridge against a loopback server. Package tests cover update timing, version ordering, signatures and replacement while a film is open.
