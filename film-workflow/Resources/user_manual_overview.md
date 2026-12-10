# Overview

Film Workflow is a production toolkit for short-form video. It generates the pieces a video is
built from — music, narration, captions, still images — and assembles them into a rendered
composition, all in one app. An agent can drive any of it for you.

## The tabs

Each tab is a workspace for one kind of asset. They all follow the same shape: a sidebar of
projects on the left, a settings form and a results list on the right, and the action that does the
work in the toolbar.

- **Music** — generate a track from a description, with an optional song structure and lyrics.
- **Narrative** — turn a written script into multi-speaker narration using text-to-speech.
- **Caption** — transcribe audio into captions, edit and retime them, translate them, and export
  WebVTT, SubRip, plain text or JSON.
- **Image** — generate still images for storyboards, thumbnails and reference.
- **Remotion** — build and render a video composition. **macOS only.**
- **Agent** — describe what you want in plain language and let the agent operate the app.
  On macOS this is its own window (Command-Option-0); on iPhone and iPad it is a tab.
- **Settings** — on iPhone and iPad, settings are a tab. On macOS they are in the app menu
  (Command-Comma).

## Projects and groups

Every tab organises work into **projects**. A project holds its own settings and everything
generated from them, so a music project keeps every take you made from it and a caption project
keeps every transcript version.

Create one with the **+** button above the sidebar. Right-click a project to rename, duplicate,
move or delete it.

Projects can be collected into **groups** — use **New Group** next to the **+** button, then drag
projects into it, or use **Move to Group** from a project's context menu. Groups are per tab.

Deleting a project deletes the files it owns. The confirmation dialog always says exactly what will
go with it.

## How the pieces fit together

The tabs are designed to feed each other:

- A narration generated in the **Narrative** tab can be used directly as the source of a
  **Caption** project. Captions made this way keep your exact wording — the speech service supplies
  only the timings — and the speakers come from your narrative rather than from voice detection.
- Music, narration and generated images can all be added to a **Remotion** project as assets and
  referenced from the composition.
- The **Agent** can create and edit projects in any tab on your behalf.

## Where files live

Generated audio, imported audio, images, caption files, downloaded Whisper models and Remotion
projects are all stored inside the app's own Application Support folder. Nothing is written into
your Documents folder unless you export it there yourself.

Exports always go through a save panel, so you choose the destination.

## Before you start

Sign in with your RxLab account in **Settings › Account**. Image, video, music and narration generation use your Flowcy subscription. If you need a plan, Film Studio opens Flowcy billing. After subscribing, return to the app and generate again. You can also open **Manage Flowcy subscription** in **Settings › AI Provider**.

Flowcy meters hosted chat and transcription. In **Account**, see the percentage used for each 5-hour, 7-day and 30-day allowance. Windows without a cap show **Unlimited**. For chat, you can configure an OpenAI-compatible endpoint in **Settings › AI Provider**. Its key is stored in the system Keychain.

On-device Whisper, Apple Intelligence, Claude Code and Codex keep using their own local or CLI
runtime. See the Captions section for on-device Whisper.

## Getting help

- This guide is available at any time from the **Help** menu (Command-?) on macOS.
- **What's New** in the Help menu lists recently added features.
- Tips appear as small popovers next to controls the first time you reach them.
