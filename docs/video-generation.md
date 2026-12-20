# Video Generation

Film Studio uses the signed-in RxLab account to submit video jobs to Flowcy.
The video inspector and the MCP `video_generate` tool both call
`VideoGenerationService`. Available models come from the Flowcy catalog.
Accounts that need a Flowcy subscription are directed to Flowcy plans.

`BackendVideoClient` uploads optional frames and reference images to
presigned S3 URLs, then sends their object keys and the chosen model options
to `POST /api/v1/ai/videos` on github-pm. The app saves the returned job ID
and its source on the project before polling `GET /api/v1/jobs/{id}`.
On success it downloads the signed result into the project and creates a take.

Film Studio can resume jobs submitted by previous versions through the Film
website. That endpoint polls Flowcy jobs upstream and retrieves local results
for jobs previously submitted directly to Google. The Film video submission
endpoint forwards requests from older clients to Flowcy.
An operation created by an early build using a personal Google key must be
generated again.

## Local generation on this Mac

The Video inspector has a **Generate On** picker: **Cloud** (default, the
Flowcy flow described below) or **This Mac**. Local renders never fall
back to the cloud, never touch `pendingJob*`, and need no subscription. The
cloud path, `SubscriptionGate` and cloud authorization are unchanged.

### Model downloads

Open **Settings → Models** to manage Flowcy defaults, Whisper models, and local
downloads. **Add Model** browses public Hugging Face repositories by task or
accepts a repository URL or ID. Review the pinned file list and size before
downloading. Split GGUF weights stay together. **Verify** checks the
installed files against their published digests. Adding a repository does
not install or execute model code.

Use **Models on This Mac → Import** to reuse a download from RxCode,
Lyric Studio, or the local Hugging Face cache. **Choose Folder** accepts a
model directory from another app. Select the directory containing the
weights and configuration, keeping their original relative paths.
Import works offline. Film Studio clones files on supported APFS volumes
and copies them when cloning is unavailable.

The editor discovers compatible video checkpoints from their files. Other
imports are marked **Library only**.
Film Studio records their checksums at import so **Verify** can detect later
changes. Delete and reimport a damaged local copy to replace it.
**Delete** removes Film Studio’s copy and any partial download after
confirmation. It leaves originals and generated videos in place.

Film Studio, Lyric Studio, and RxCode store models under
`~/Library/Application Support/RxLab/Models`. Each app keeps its own index.
The apps migrate legacy directories on access and leave compatibility links.
On APFS, matching weights with a published SHA-256 can be cloned from an
existing library and verified locally. Removing a model in one app leaves
the other apps’ installations intact.

### Discovering video models on Hugging Face

**Add Model** reads task categories from the Hub. Select a task or **All tasks**,
search by name, and use **Load More** to browse further. Pasting an owner/model
ID opens that repository directly. Downloads keep the selected revision.
Compatible Wan fine-tunes can use the existing MLX engines when the configuration
and auxiliary weights match the trusted checkpoint.

For other publishers and architectures, Film Studio identifies candidate
text-to-video and image-to-video Diffusers pipelines from the task, model index,
scheduler, transformer or UNet, VAE and safetensors shards. A model can appear
as a candidate even when its pipeline needs extra inputs or a newer engine.
Choose **Set Up Diffusers** after download. Setup uses uv and Python 3.12,
checks the installed pipeline's input signature and loads the local weights
on Metal. It runs no code from the repository. Only successful setup enables rendering.
Isolated adapters, GGUF-only exports and pipelines requiring custom Python code
cannot run through this engine.

The experimental Diffusers presets use 832 × 480 at 16 fps. Memory figures are
estimates. Operator support, frame counts and resolution constraints vary by
pipeline. Setup does not run a full generation. The editor and the
`video_mlx_setup` tool share the discovered models, engine names and setup status.

### Local video renderer

The bundled renderer supports Wan 2.1 text-to-video 1.3B
(`Wan-AI/Wan2.1-T2V-1.3B`, Apache-2.0), pinned to revision
`37ec512624d61f7aa208f7ea8140a131f93afc9a`. `LocalVideoModelCatalog` lists
every file with its size and SHA-256 (about 17.6 GB in all). Presets are 480p
(832×480) at 17, 33 (default), 49 and 81 frames, 16 fps; steps 10–50, default 30.

`LocalVideoModelManager` (opened from **Manage Models**) downloads with
`HuggingFaceDownloader`:

- Downloads resume via `Range` requests into `.part` files and only follow
  redirects to `huggingface.co` / `hf.co` hosts.
- The manager checks free disk space first, retries failures, and supports
  pause, resume and cancel.
- Each file is checked by size and SHA-256 or Git blob ID. The result is recorded in
  `.film-studio-verified.json`.
- Installs live in `Application Support/RxLab/Models/Video/<model>/versions/<rev>`.
  `active.json` is switched only after verification succeeds, so a failed
  update leaves the previous version usable.
- **Repair** re-verifies and fetches only what is missing or damaged.
  **Delete** is refused while a render is using the model.

### Wan 2.2 on Apple silicon (experimental)

Download a listed checkpoint in **Settings → Models → Video Generation**.
After verification choose **Set Up MLX**, or ask the Film Studio agent to
set up that model. Setup uses `uv` from Homebrew or `~/.local/bin` to create
a private Python 3.12 environment under the installed revision's `.mlx/`
directory. It downloads the pinned dependencies and engine archives,
checks Metal, and converts the transformer to 4-bit weights. Keep the
original checkpoint for verification, repair and preprocessing. Setup can
take several minutes and requires additional space.

| Model | Input alongside prompt | Download | Estimated extra space |
| --- | --- | ---: | ---: |
| Wan 2.2 Animate 14B | Character image and driving video | 53.8 GB | 36 GB |
| Wan 2.2 TI2V 5B | Optional first frame | 34.2 GB | 35 GB |
| Wan 2.2 T2V A14B | None | 126.2 GB | 85 GB |
| Wan 2.2 I2V A14B | First frame | 126.2 GB | 85 GB |

In the Video inspector choose **This Mac** and select the model.
Animate transfers motion from the first 17, 33, 49 or 81 frames and uses
the driving video's rounded frame rate. It requires at least that many
frames. Character replacement and Animate 2 are outside this integration.
All four models produce silent clips with step progress. Intermediate
previews are available on the bundled Wan 2.1 worker only. Memory and
storage estimates for Wan 2.2 have not been benchmarked with full weights.

The agent can call `video_mlx_setup` without an open film. Omit arguments
to list the local catalog, or send
`{"action":"setup","model_id":"wan2.2-animate-14b"}` after download.
Poll with `{"action":"status","model_id":"wan2.2-animate-14b"}` until
`ready` is true. Check `setupStatus` if setup stops before readiness.
Use `footage_update` to set `generationLocation` to `local`, `localModelId`,
and any required `localImagePath` and `localMotionPath` under the film's
`Media/` directory. Run `video_generate` to create a take.

`WanWorker.py` loads [mlx-video](https://github.com/Blaizzy/mlx-video/tree/87db56a51758fefb748a359b90a5283bb8ba4837)
and, for Animate, [Spielberg](https://github.com/dtellz/spielberg/tree/f692f93d73af996169244e9d8fa0178d6383f0d6).
The adapter uses the official Animate safetensors shards, the local UMT5
tokenizer and ONNX pose files. Setup logs are in `.mlx/setup.log`.
The worker emits RGB frames for Film Studio's existing encoder.

### Rendering

- `LocalVideoGenerationQueue.shared` runs one render at a time for the whole
  app. Closing a film, deleting the video item or quitting cancels the render.
  Under memory pressure, previews are switched off.
- For Wan 2.1, `MLXVideoRenderer` starts the bundled `MLXVideoWorker` helper in
  `Contents/MacOS` with a clean environment and a JSON request.
  - The worker reports stage, step, preview, memory and frames events as JSON
    lines on stdout, and accepts `cancel` / `disablePreviews` on stdin.
  - It exits with code 75 when cancelled.
  - It exits by itself if Film Studio goes away: on parent exit, on stdin
    closing, or 5 s after SIGTERM.
  - The worker has no network code; it reads only the verified model folder.
- `LocalVideoEncoder` writes an H.264 MP4 (BT.709) with AVFoundation and
  validates the file before import: track, size, fps, duration, and frames
  decoding at the start, middle and end. The take is saved through
  `ProjectStorage` with the corresponding MLX or Diffusers provider and gallery badge.
- Before a render starts, `localRenderRecord` is written to the project. If
  the app quits mid-render, the inspector offers **Restart** (local renders
  can't be resumed) or **Discard**. Cloud **Resume** is cloud-only.

### WanMLX (Packages/RxMLXVideo)

`WanMLX` is a Swift port of the reference MLX implementation,
[mlx-examples `video/wan2.1` @ 796f5b5](https://github.com/ml-explore/mlx-examples/tree/796f5b53cab69a3d48a44233ce21aae889e94a08/video/wan2.1),
on mlx-swift 0.33.1. It loads the original Hugging Face files directly:

- a restricted `.pth` unpickler that reads only tensors, memory-mapped;
- safetensors for the DiT;
- the UMT5 Unigram `tokenizer.json`.

Unlike the reference, the pipeline:
- releases each stage's weights before loading the next, and streams the T5
  encoder one layer at a time;
- runs the VAE layer by layer, with each causal conv as per-tap `conv2d`;
- after the last temporal upsample, decodes the high-resolution tail one
  output frame at a time with the causal cache. The output is byte-identical
  to decoding the chunk whole.

Previews decode the first frame of the current x₀ prediction without
building the causal cache.

Measured on an M-series Mac with 128 GB (Debug build, 832×480, CFG 5):

| | Swift worker | Reference Python |
| --- | --- | --- |
| Peak MLX memory | 11.2 GB (17 frames, previews on) | 55.7 GB (33 frames) |
| Per step at 33 frames (2 DiT passes) | ~29 s (27 s with MLX cache on) | 20–49 s |
| Full 17-frame, 30-step render | 349–383 s | — |
| VAE decode, 33 frames | 15–22 s | 88 s |

Parity against the reference on the real weights (`ReferenceParityTests`):
- Initial noise: bit-identical.
- Relative error: T5 3e-6, DiT 5e-7, VAE 2e-6.
- A full 6-step generation differs by a mean of 0.13/255 per pixel.

Presets are marked unbenchmarked in the UI until they have been timed on
16 GB and 32 GB Macs. See `Packages/RxMLXVideo/Scripts/README.md` to
regenerate the fixtures.

## Historical Google integration (November 15, 2026)

The following notes describe provider and billing behavior before the migration
to Flowcy. For new jobs, github-pm owns provider calls and metering.

Google shut down the Veo 3.1 Gemini API previews on October 22, 2026.
Film Studio now supports `gemini-omni-1.2-flash` and `gemini-omni-1.1-flash`
through `POST /v1beta/interactions` with background execution and URI delivery.
The existing app API still returns a durable job ID and polls `/api/v1/jobs/:id`.
Completed interactions wait for the generated Google Files resource to become
`ACTIVE` before download, S3 storage and settlement. Existing Veo operations
remain resumable, and Veo models still listed by Google retain their original
request format. Retired previews are excluded from discovery.

REST responses carry generated video in `steps` entries with
`type: "model_output"`, inside `content` items with `type: "video"` and a `uri`.
The `output_video` convenience field is SDK-only and must not be used by the
backend's direct REST integration. Input video content is never treated as output.

At 90%, generation has finished and the backend is transferring the result.
Google downloads use 64 KiB ranges with four concurrent requests, a 30-second
timeout per request, and at most three attempts for an interrupted range.
The transfer has a 180-second overall budget. Transient failures release the
finalization lock for another poll of the same job. Locks left by terminated
functions can be reclaimed after 330 seconds using the row's update timestamp;
active finalizers are left alone. Retry logs include the download, storage or
billing stage to identify where a failure occurred.

| Model | Resolution | Duration | Reference images |
| --- | --- | --- | --- |
| Omni Flash 1.2 | 360p, 720p, 1080p, 4K | 3–15 seconds | Up to 6 |
| Omni Flash 1.1 | 360p, 720p, 1080p, 4K | 3–10 seconds | Up to 6 |

First/last frame interpolation is limited to 10 seconds. Frames and reference
images use separate generation modes. Native audio is automatic; describe audio
and people in the prompt instead of sending Veo's audio, seed or person controls.
Resolution no longer forces an 8-second duration for Omni.

Input images upload directly to presigned S3 URLs from `/api/v1/uploads`.
The video request contains `object_key` and `mime_type` for each image; the server
verifies ownership and content type, loads the bytes and sends them to Google.
Legacy inline images remain accepted for older app versions. No new binary
upload passes through the serverless application request body. Upload progress
is displayed in the existing generation sheet with percentage and byte counts.

Per-second output estimates use Google's published tokens per second at each
resolution and the applicable model's output token rate. At 720p this is
$0.069504/s for 1.2 and $0.10136/s for 1.1. Google also charges for input tokens;
these output estimates follow the existing video-seconds billing convention.

Deployment: run `bun run db:migrate` to apply `0009_google_omni_video`, which adds
both models without changing existing admin choices. The live model list and
admin allowlist still determine which entries users can select. No production
migration or paid provider generation is performed by local tests.

Sources: [Google video migration](https://aistudio.google.com/docs/video),
[Omni guide](https://aistudio.google.com/docs/omni),
[model limits](https://aistudio.google.com/docs/models/gemini-omni-flash),
[pricing](https://aistudio.google.com/docs/pricing#gemini-omni-1.2-flash).

## Legacy Veo integration

The following sections document the earlier Veo implementation. The Omni
models above use the Interactions API instead.

## Provider: Google Veo (Gemini API)

Early desktop builds used the Google AI key from
Settings → AI Provider.

### Submit

```
POST https://generativelanguage.googleapis.com/v1beta/models/{model}:predictLongRunning
x-goog-api-key: <key>
Content-Type: application/json
```

```json
{
  "instances": [{
    "prompt": "A paper plane looping over a city at dusk",
    "image":     { "inlineData": { "mimeType": "image/png", "data": "<base64>" } },
    "lastFrame": { "inlineData": { "mimeType": "image/png", "data": "<base64>" } },
    "referenceImages": [
      { "image": { "inlineData": { "mimeType": "image/png", "data": "<base64>" } },
        "referenceType": "asset" }
    ]
  }],
  "parameters": {
    "aspectRatio": "16:9",
    "resolution": "720p",
    "durationSeconds": "8",
    "personGeneration": "allow_all",
    "numberOfVideos": 1,
    "generateAudio": true,
    "seed": 12345,
    "negativePrompt": "text overlays, watermarks"
  }
}
```

Response: `{ "name": "models/…/operations/…" }`. That name is the job handle —
`VideoGenerationService` writes it to `VideoGenProject.pendingJobID` and saves
the context before anything blocks.

### Poll

```
GET https://generativelanguage.googleapis.com/v1beta/{operation_name}
x-goog-api-key: <key>
```

Returns `{"done": false}` until it finishes, then:

```json
{
  "done": true,
  "response": {
    "generateVideoResponse": {
      "generatedSamples": [
        { "video": { "uri": "…", "mimeType": "video/mp4" } }
      ]
    }
  }
}
```

A failure surfaces as `error.message`, which the client raises as
`VideoGenError.jobFailed` — the one case (with `noVideoInResponse`) that clears
the pending job, since retrying it can never help.

`VideoGenClient.awaitGoogleCompletion` polls with 3s → 10s backoff and a
20-minute deadline, checking `Task.checkCancellation()` first each iteration.
This mirrors `GeminiTranscriptionClient.waitUntilActive`.

### Download

`GET <video.uri>` with the same `x-goog-api-key` header. **The URI redirects to
a signed storage host and URLSession strips custom headers across that hop**, so
`AuthPreservingRedirectDelegate` re-applies the key in
`willPerformHTTPRedirection`. Without it the download returns 403.

### Capability matrix

Model ids are never hardcoded — the picker is fed from
`GoogleModelsClient.veoModels`, which filters on
`supportedGenerationMethods` containing `predictLongRunning`. Google renames
these between previews (`veo-3.1-generate-preview` → `veo-3.1-generate-001` → …),
so `VeoModelFamily.from(_:)` only *classifies* whatever the API returned.

| Family | resolution | durationSeconds | numberOfVideos | seed | audio | referenceImages |
|---|---|---|---|---|---|---|
| `veo-3.1`, `veo-3.1-fast` | 720p, 1080p, 4k | 4, 6, 8 | 1 | ✓ | ✓ | ✓ |
| `veo-3.1-lite` | 720p, 1080p | 4, 6, 8 | 1 | ✓ | ✓ | ✗ |
| `veo-3`, `veo-3-fast` | 720p, 1080p | 4, 6, 8 | 1 | ✓ | ✓ | ✗ |
| `veo-2` | 720p | 5, 6, 8 | 1–2 | ✗ | ✗ | ✗ |
| unrecognised | 720p, 1080p | 4, 6, 8 | 1 | ✓ | ✓ | ✗ |

Cross-constraints:

- 1080p and 4k render **8-second clips only**.
- Reference images require an **8-second** clip.
- `aspectRatio` is `16:9` or `9:16`.
- Video extension (not implemented) is limited to 720p.

`VeoModelFamily.clamp(_:)` enforces all of this. The parameters form calls it on
every model and resolution change, and `applyVideoFields` calls it after an MCP
`footage_update` has applied every key — an agent can set fields in any order, so
the combination is only legal once they have all landed.

## Option vocabulary

The app's option model deliberately follows Vercel AI Gateway's provider-agnostic
vocabulary, so a second provider maps onto the same fields.

| App / AI Gateway | Google Veo | OpenAI-compatible `/v1/videos` |
|---|---|---|
| `prompt` | `instances[].prompt` | `prompt` |
| `duration` (seconds) | `parameters.durationSeconds` (string) | `seconds` |
| `aspectRatio` (`"{w}:{h}"`) | `parameters.aspectRatio` | — (implied by `size`) |
| `resolution` | `parameters.resolution` (`720p`/`1080p`/`4k`) | `size` (`"{w}x{h}"`) |
| `generateAudio` | `parameters.generateAudio` | — |
| `seed` | `parameters.seed` | — |
| `n` | `parameters.numberOfVideos` | — |
| `frameImages[first_frame]` | `instances[].image` | `input_reference` |
| `frameImages[last_frame]` | `instances[].lastFrame` | — |
| `inputReferences` | `instances[].referenceImages` | — |
| — | `parameters.negativePrompt` | — |
| — | `parameters.personGeneration` | — |

## Why not Vercel AI Gateway

AI Gateway serves Veo, Kling, Wan, Grok Imagine and Seedance behind one API — but
**video generation there is only reachable through the TypeScript AI SDK v6**
(`experimental_generateVideo`, plus its `poll` / `doStart` / `doStatus` /
`webhookUrl` job flow). Its documented REST surface at
`https://ai-gateway.vercel.sh/v1` is limited to:

- `GET /v1/models`
- `GET /v1/models/{creator}/{model}/endpoints`
- `GET /v1/credits`
- `GET /v1/generation`
- `GET /v1/report`

There is no raw-HTTP video generation path, so a native Swift client cannot use
it for generation. `GET /v1/models` *does* tag video models with `type: "video"`
and capability tags (`t2v`, `i2v`, `r2v`, `motion-control`), which would make it
a usable discovery source if a gateway-backed provider is ever added behind a
Node-side proxy.

## Deferred: OpenAI-compatible `/v1/videos`

The Sora-shaped job API is the only OpenAI-flavoured video REST API, and is also
implemented by LiteLLM, New API and Azure Foundry. It is **not** wired up
because OpenAI has announced the shutdown of the Videos API and the `sora-2*`
models for **2026-09-24**. Documented here so the second provider is a drop-in:

| Step | Call |
|---|---|
| Submit | `POST {endpoint}/v1/videos` — `model`, `prompt`, `seconds`, `size`, optional `input_reference` (multipart file, or JSON `file_id` / `image_url`) |
| Poll | `GET {endpoint}/v1/videos/{id}` → job object with `progress` 0–100 |
| Download | `GET {endpoint}/v1/videos/{id}/content?variant=video\|thumbnail\|spritesheet` — URLs valid ~1 hour |

Job object: `{ id, object: "video", created_at, status, model, progress, seconds,
size }`, `status ∈ queued | in_progress | completed | failed`, plus `error` when
failed. Also available: `POST /v1/videos/extensions`, `POST /v1/videos/edits`,
`GET /v1/videos`, `DELETE /v1/videos/{id}`.

Adding it means: a `VideoProvider.openai` case, an `openAI*` column set on
`VideoGenProject` (the `google*` prefixes exist precisely so this needs no
migration), `startOpenAIVideo` / `pollOpenAIVideo` / `downloadOpenAIVideo` in
`VideoGenClient`, an `awaitOpenAICompletion` reusing the same loop, and an
`OpenAIModelsClient.videoModels` filter (`type == "video"`, or the `t2v`/`i2v`
tags, falling back to id heuristics). Note that `chatModels` currently filters
only on `!isImageModel`, so it would need `&& !isVideoModel` too.

## Job lifecycle and resumability

A Veo run costs money on submission and takes minutes, so the app never
re-submits work it has already paid for.

- `VideoGenerationService.start` persists `pendingJobID`, `pendingJobProvider`,
  `pendingJobModel`, `pendingJobPrompt` and `pendingJobStartedAt`, then saves.
- Cancelling, quitting, or a timeout **leaves those fields in place**. Only
  success and a hard provider failure clear them.
- The sidebar shows a spinner on any project with a pending job, and selecting
  one shows a banner offering **Resume** or **Discard**.
- Past 24 hours (`pendingJobIsStale`) only Discard is offered.
- Pressing Generate while a job is pending asks whether to resume it or abandon
  it and start a new one — it never silently drops a billed job.

For agents, `project_get` exposes `pendingJobId` / `pendingJobStartedAt`, and
there are `video_job_status` and `video_resume` tools for the case where
`video_generate` exceeded the caller's timeout.

## Storage

Clips land in `~/Library/Application Support/com.rxlab.film-workflow/videos/` as
`<uuid>.mp4`; `GeneratedVideo.videoFilePath` stores the relative path
(`videos/<uuid>.mp4`), resolved through `FileStorage.absoluteURL(for:)` like
every other asset. `VideoThumbnailer` extracts a poster frame at t≈0.5s into
`images/` and probes width/height/duration — both are best-effort and never fail
a render. Downloads are **moved** from the temp file rather than read into
memory. Deleting a project or a clip removes the mp4 and its thumbnail.

## MCP surface

- `footage_list` / `footage_get` / `footage_create` / `footage_update` /
  `footage_delete` / `footage_duplicate` / `footage_move` handle video items
  (`kind: "video"`).
- `footage_update` fields: `name`, `prompt`, `negativePrompt`, `googleModel`,
  `googleAspectRatio`, `googleResolution`, `googleDuration`,
  `googlePersonGeneration`, `googleNumberOfVideos`, `googleGenerateAudio`,
  `useSeed`, `seed`, and for local renders `generationLocation`
  (`cloud`/`local`), `localModelId`, `localPresetId`, `localSampleSteps`,
  `localUseSeed`, `localSeed`. Unrecognised enum values are ignored, not raised.
- `footage_get` also returns `localModels` (install state) and `local` (the
  active or interrupted local render).
- `video_generate` follows the item's `generationLocation`. `video_job_status`
  keeps its legacy top-level cloud keys and adds `generationLocation`, `cloud`
  and `local`. `video_resume` is cloud-only; a local render is restarted by
  calling `video_generate` again.
- `duplicate_project` copies parameters and duplicates the frame/reference image
  files, but carries over neither the pending job nor the render history.
- `video_generate`, `video_job_status`, `video_resume` under
  `MCPGenerateHandlers`.

## Server and billing

Flowcy owns billing for new generations and uses the model and price selected
from its registry.
