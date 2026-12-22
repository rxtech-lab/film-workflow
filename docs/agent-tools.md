# Agent and MCP tools

For a headless session, see [filmstudio-core](filmstudio-core.md).
Its stdio MCP server opens one film at launch and shares edits with the
desktop editor. The project selection and HTTP session instructions below
apply to the desktop server.

The app embeds an MCP server (Settings → MCP) and an agent window (⌘ toolbar
**Agent**) that talk to the same tool surface. The tools speak the editor's
language: a **film** is the open document, the **library** holds **footage
items** in **folders**, every generation is kept as a **take** (version), and
a **sequence** is a timeline of clips cut from those takes. There is no
separate "project" concept — the film is the project.

## Choosing a project

With **Settings → MCP Server → Enable MCP server** on, MCP starts at app launch
and stays available with all film windows closed.

- `film_list` returns open films, recent films and automatic session projects.
  Each entry includes `id`, `name`, `path`, `isOpen`, `isActive`, `isSelected` and
  `isSession`. The active editor can differ from the current client's selection.
- `film_create` accepts `{"name":"Trailer"}` to create a film in Movies or
  `{"path":"/absolute/path/Trailer.rxfilmstudio"}` for a specific location.
  It opens and selects the new film and refuses to overwrite an existing path.
- `film_select` accepts `{"film":"Trailer"}`, a film ID or an absolute package
  path. It opens the editor or brings the matching window forward. Use the path
  when two films share a name.
- Creating or importing footage without a selection or active film automatically
  opens a session project. Find it under **Settings → MCP Server → Session
  projects → Manage** to reopen it, reveal it in Finder or move it to Trash
  after closing the editor. Named projects remain outside this cleanup list.

Send the `Mcp-Session-Id` returned by `initialize` on subsequent HTTP requests.
Each client keeps its selection across window changes. Clients without a
session ID follow the active window. An explicit `film` argument on a footage
tool overrides the selection for one call. HTTP `DELETE /mcp` with the session
header releases the selection and keeps the project files.

## Ids

| Argument | What it names | Where it comes from |
|---|---|---|
| `film` | An open document (id, path or name). Defaults to the selected or active film. `footage_list` accepts `"*"`. | `film_list` |
| `footage_id` | A library item of any kind. Same id the inspector and the agent target use. | `footage_list`, `footage_get`, `footage_create` |
| `sequence_id` | A sequence (also a library item; `footage_get` works on it too). | `sequence_list`, `footage_list` |
| `folder_id` | A library folder. `null` means "no folder". | `folder_list` |
| `source_id` | One take, as `sequence_add_clip` places it: `music:<uuid>`, `narration:<uuid>`, `image:<uuid>`, `video:<uuid>`, `remotion:<uuid>`, `caption:<uuid>`, `imported:<uuid>`. | `sourceId` on `footage_list` rows and takes, and on generator results |
| `clip_id` | A clip on a sequence's timeline. | `sequence_get`, `sequence_add_clip` |
| `track` | A track name or UUID, used by `sequence_add_clip`. | Track `id` on `sequence_get`, or `track_id` on `sequence_add_track` |

Kinds are the library's own names: `music`, `narration`, `caption`, `image`,
`video`, `remotion`, `sequence`, `imported`.

## Tools

| Family | Tools |
|---|---|
| Account | `show_sign_in_dialog` |
| Film | `film_list`, `film_create`, `film_select` |
| Marketplace | `marketplace_list`, `marketplace_get`, `show_marketplace_item`, `marketplace_install` |
| Marketplace authoring (admin) | `marketplace_create`, `marketplace_update`, `marketplace_upload`, `marketplace_generate`, `marketplace_render_preview`, `marketplace_job_status`, `marketplace_retry`, `marketplace_publish`, `marketplace_workspace` |
| Templates | `project_template_from_film` (admin), `project_template_apply` |
| Library | `footage_list`, `footage_get`, `footage_create`, `footage_update`, `footage_duplicate`, `footage_move`, `footage_import`, `footage_delete` |
| Folders | `folder_list`, `folder_create`, `folder_rename`, `folder_delete` |
| Sequences | `sequence_list`, `sequence_create`, `sequence_get`, `sequence_set_timeline`, `sequence_add_track`, `sequence_reorder_tracks`, `sequence_add_clip`, `sequence_remove_clip`, `sequence_find_gaps`, `sequence_close_gap`, `sequence_render`, `sequence_renders` |
| Generators | `music_generate`, `narration_generate`, `image_generate`, `video_generate`, `video_job_status`, `video_resume` |
| Captions | `caption_create`, `caption_transcribe`, `caption_versions`, `caption_translate`, `caption_list_segments`, `caption_search_segments`, `caption_update_segment`, `caption_propose_edits`, `caption_set_speakers`, `caption_export` |
| Remotion | `remotion_list_files`, `remotion_read_file`, `remotion_write_file`, `remotion_edit_file`, `remotion_take_screenshot`, `remotion_take_screenshots`, `remotion_generate_image`, `remotion_add_image`, `remotion_remove_image`, `remotion_add_audio`, `remotion_remove_audio` |
| Podcast | `podcast_create`, `podcast_list_speakers`, `podcast_add_content`, `podcast_update_content`, `podcast_remove_content`, `podcast_update_settings` (a line-by-line view of a narration item) |
| Web | `web_read` |

`show_sign_in_dialog` takes no arguments and works without an open film. It
requests the native RxLab sign-in sheet when the user is signed out, returning
`status: "sign_in_requested"` and `isAuthenticated: false`. The user completes
sign-in in the sheet; the agent waits for their confirmation before retrying
an operation that requires an account. If already signed in, it returns
`status: "already_signed_in"` and `isAuthenticated: true` without opening a sheet.

`footage_list` rows carry `id`, `kind`, `name`, `folderId`, `versionCount` and
`sourceId` (the newest take, `null` until something has been generated);
`include_versions: true` adds every take. `footage_get` adds the item's
parameters — the fields `footage_update` accepts, listed in that tool's
description — and its takes. `footage_update` never touches existing takes;
the kind's generator adds a new one.

A typical build: `footage_list` → `footage_create`/`footage_update` →
`<kind>_generate` → `sequence_create` → `sequence_add_clip` (one call per
take) → `sequence_find_gaps` → `sequence_close_gap` (per faulty gap) →
`sequence_render`.

`sequence_add_track` takes `sequence_id` and `kind` (`video`, `audio`,
`caption` or `overlay`), and returns `sequence_id`, `track_id`, `track` (name)
and `kind`. A sequence may hold as many caption lanes (`C1`, `C2`, …) as the
film needs; `overlay` lanes take captions too, and stills as well.
It adds an empty track using the editor's naming and ordering, preserving the
existing timeline. Reuse a suitable track when possible; add one when another
picture layer or simultaneous audio needs its own track. Pass the returned
`track_id` as `sequence_add_clip.track` and set `start` to align clips across
tracks.

`sequence_reorder_tracks` takes `sequence_id` and `track_ids`: every track UUID
from `sequence_get`, exactly once, in the desired top-to-bottom order. It
returns the updated sequence and timeline. Clips, track names, mute settings
and transitions stay with their tracks. Higher video, caption and overlay
tracks draw over lower picture tracks in preview and export; audio track order affects
layout only.

`sequence_find_gaps` takes `sequence_id`, plus optional `min_duration`
(seconds) and `issues_only`. For each enabled track holding clips it lists the
empty stretches — `leading` (before the first clip), `between` and `trailing`
(up to the sequence end) — with `start`, `end`, `duration`, `frames`, the clip
on either side, `covered_by` (other lanes of the same role playing in the gap)
and `uncovered` (where nothing of that role plays). Disabled clips count as
empty. `issues` judges each gap:

| Issue | Meaning |
|---|---|
| `blank_screen` | A video-lane gap no other video lane covers: the background shows. |
| `flash` | A video or audio gap of three frames or fewer between clips. |
| `breaks_transition` | The gap separates two clips a `between` transition joins, so the transition is dropped. |
| `silence` | An audio gap between clips with nothing else audible. |

Caption, overlay and zoom lanes report gaps with no issues. The result also
carries `blank_picture`, every stretch of the sequence with no picture at all.
The analysis lives in `TimelineGapAnalyzer` (VideoEditorCore).

`sequence_close_gap` takes `sequence_id`, `track`, `at` (a time inside the gap)
and `fill`: `ripple` moves every later clip on the track left (linked clips
follow, other tracks do not), `extend_previous` lengthens the clip before the
gap and `extend_next` starts the clip after it earlier, each within its
media. It returns the closed gap and the track's remaining gaps. The agent runs both tools before
rendering or finishing a cut and fixes `blank_screen`, `flash` and
`breaks_transition` gaps.

In the timeline UI, drag a track's grip or name in the left header column.
The row follows the pointer with a raised shadow, neighboring rows slide aside,
and an insertion line marks its destination. Motion respects Reduce Motion.
Releasing applies one undoable edit;
releasing outside the header column cancels the move. The mute button remains
independent of dragging.

`web_read` fetches a public page and returns its title, meta description,
visible text and advertised images. It works without an open film. http and
https only; loopback, private and link-local addresses are refused on every hop
including redirects, the body is capped, and `max_chars` bounds the text.

## The agent window

`AgentPrompts` builds one `AgentContext` for every engine: what a film is,
which film is open, which item is selected (`AgentTarget`), the tool names
as that engine spells them, and a `Skill` for each job — assembling a
sequence, generating footage, Remotion compositions, captions
(`AgentSkills.swift`). A skill is added only when the tools it talks about are
offered.

`AgentToolPolicy` decides what is offered. Every thread sees every tool
except `footage_delete` and `folder_delete`; under the **review** write policy
`caption_update_segment` and `caption_transcribe` are withheld too, so caption
changes go through `caption_propose_edits` and the review sheet.

A CLI engine also gets its own built-in tools — `Bash`, `Read`, `Write`,
`Edit`, `Glob`, `Grep`, `WebFetch`, `WebSearch`, `Task` and the rest — on top
of that surface (`AgentToolPolicy.builtInTools`). They are pre-approved
outright: the app has no approval UI, so `AgentPolicyPermissions` answers the
`PreToolUse` hook with "allow" and Codex runs on `danger-full-access`. A turn
on Claude Code or Codex can therefore run shell commands and write files as the
user, unsandboxed — the working directory is where it starts, not a boundary.
The film package itself stays off limits by instruction rather than by
enforcement: SwiftData is the document's source of truth, so the prompt tells
the agent to change the film through the app's tools and never by writing into
the bundle.

In-process engines (Apple Intelligence, OpenAI-compatible, subscription)
use only the MCP tools exposed by the app.

## Code map

| Type | Role |
|---|---|
| `MCPToolRegistry` (`clients/mcp/`) | Descriptor list, the `film` argument, dispatch |
| `MCPLibraryHandlers` | `footage_*` and `folder_*`; the one place an id resolves to a model |
| `MCPSequenceHandlers` | `sequence_*` |
| `MCPGenerateHandlers` | The four generators and the video job tools |
| `MCPCaptionHandlers`, `RemotionMCPHandlers`, `MCPPodcastHandlers` | Their families |
| `MCPWebHandlers` | `web_read` |
| `AgentPrompts`, `AgentSkills` (`clients/agent/`) | The system prompt and its skills |
| `AgentTarget`, `AgentTargetResolver` (`models/`) | What a thread is pointed at, and how the prompt describes it |

Conversation history saves the SDK's message and block order in a versioned
snapshot at tool/block boundaries and turn completion. Text, thinking and tool
calls reload in that order; tool blocks reference their existing result rows
instead of appending another copy. Message IDs remain stable for compaction.
Older histories without a snapshot retain their saved content and timestamp
order; their original text/tool interleaving was not recorded.


## Marketplace workflow

Browse without an open film; set `marketplace_list.drafts=true` as an admin to
list manageable items. Only `show_marketplace_item` displays a native card.
Reads, creates, updates, uploads, installs, publishing and template application
remain normal tool results, even when they contain marketplace item data.
Finish the requested authoring/revision work and preview jobs, then call
`show_marketplace_item` once per item; do not show cards for intermediate saves
or polling. A new user request or meaningful completed revision can show the
item again. The renderer checks the tool name for both live and saved transcripts.
Create uses camelCase listing
fields in `item`, optional structured `content`, and a reusable UUID `draftId`.
Create never publishes. Publish requires an explicit user request or the
card/editor Publish button. Admin tool handlers recheck backend access even
when invoked directly over MCP.

Set `show_marketplace_item.show_publish_button=false` to hide Edit and
Publish/Unpublish on that card. The parameter defaults to `true`; purchase,
install and template-use actions remain available. The choice is saved with
the card and preserved when reopening the conversation.

Use `marketplace_generate` for supported content or covers, and
`marketplace_render_preview` for a short rendered demonstration. These return
persisted jobs; poll status, retry existing jobs/files after failure, and show
the updated card on completion. For templates and Remotion, `demo_path` is
required. Use the separate film ID returned by `marketplace_workspace` with
the composition and sequence tools to build the actual template/prompt using
fictional mock elements and replaceable placeholders. Preserve timing, layout
and animation, inspect representative frames, then render the full sequence.
Pass its workspace movie to the preview tool; `start`/`duration` select an
excerpt of at most 15 seconds without speeding up the plan. No still-image
slideshow is generated for templates.

Extraction requires a film and selected/explicit sequence. The portable
result needs the agent's generalized prompt and directions before publication.
`marketplace_bindings` maps known source IDs, or `modifier:<definitionId>`, to
explicit marketplace item IDs when provenance is missing. Template previews
use mock images, never copied source footage.

Application requires an existing film and an entitled template. Inspect
footage first, propose bindings, and show the needed shots and dependency
prices. Use the returned `application.id` in subsequent `application_id` calls;
`footage_bindings` maps requirement IDs to source IDs. Missing paid items need
the user's purchase through the card. Build, adapt and render only the new
sequence identified by `application.sequenceId`. When a Remotion dependency
needs preparation, author its composition from the imported prompt, render the
new sequence, then resume the same application.
