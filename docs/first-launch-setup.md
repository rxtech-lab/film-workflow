# First-launch setup

A new user's welcome window opens on setup instead of the project picker. Each
step has one clip, one sentence and one main button.

| Step | What it does | Can be skipped |
|---|---|---|
| Let's make a video | Explains the idea | Skip Setup ends setup |
| Sign in | Opens the normal sign-in sheet | Yes |
| Pick your agent | Sets the default engine (Flowcy, Claude Code or Codex) and its model | Yes |
| Three buttons to know | Names Agent, Play and Export | – |
| What's your first video? | Creates a film in Movies and sends the idea to the agent | Yes |

- `SetupStore` decides who sees it. Anyone with recent projects, or who has seen
  a What's New card, counts as an existing user. **File › Set Up FlowcyCut…**
  shows it again.
- Finishing the first run marks the current What's New cards as read.
- The model menu appears once the picked agent is ready, and saves to the same
  setting as Settings › AI Provider.
- Picking Flowcy always saves a chat model, its recommended one by default. Flowcy rejects a turn that names none,
  and a new account has none saved.
- The first request asks for a Remotion composition and no generated media, so it
  uses only the agent's own plan usage.

## Live clips

Both the first-launch window and the streaming desk welcome sheet use
`SetupClip`, a MotionSwift `MotionView` with a silent, looping `MotionPlayer`.
With Reduce Motion on, it shows a still frame until the user presses Play.

Edit the nine compositions in `film-workflow/Resources/SetupClips.tsx`.
The IDs match `SetupStep.rawValue` and `DeskWelcomeStep.clip`.
`SetupClipProject` supplies localized labels from `Localizable.xcstrings`
as input props and draws the SF Symbols in memory. MotionSwift compiles the
source once and renders frames as each step plays. No video export is needed.
