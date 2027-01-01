# Local Plan Video verification

This run used Apple Silicon on macOS 27.2. The screenshots show the native SwiftUI controls in an offscreen fixture. [Setup](Setup.png), [provider list](ModelList.png), [progress](Progress.png) and [playback](Playback.png) use sample plan and model data. The model list was captured separately from the popover.

[Play the sample](PlanVideo.mp4). MotionSwift rendered two scenes with offline macOS speech. The sample contains 8.13 seconds of H.264 video at 1920 × 1080 and 30 fps with AAC narration. AVPlayer advanced across the scene boundary and returned 54 sampled frames in 5.58 seconds. The peak audio level was −5.4 dB. The sample came from the portable package test. The signed installation test made its own temporary MP4.

The local Developer ID build was 26,300,093 bytes. The archive SHA-256 was `cfd3a8478583312aa24f0a080260deac3ced603a898f009a814569bd8eb1d952`. Its detached signature used a disposable test key. The archive was checked with the RxCode verifier and installed through ExtensionCatalogService into empty local storage. Activation and account operations were simulated. The Swift provider handlers exercised selection, rejected invalid approvals and speech indices, and acknowledged authorized operations. Direction and speech each included a 13-second delay. The packaged renderer ran under the host sandbox for stills and export. Removing the installation preserved the attachment.

The selected RxCode package suites passed 32 tests covering manifests, distribution, catalog behavior, Markdown, scene validation, speech, recovery and cancellation. The Marketplace, extension and media suites passed 89 tests with simulated storage and providers. The withdrawal and higher-version replacement exercise ran against a test database.

The follow-up signed installation rehearsal used the same local archive. The installer rejected both an invalid signature and a truncated package, rolled back a failed activation, accepted a clean retry, and remembered the disabled state after reopening. A test-signed revocation blocked reactivation and reinstallation after reopening. Uninstall preserved the sample MP4 byte for byte and AVFoundation reported it playable.

Four offline script tests covered candidate upload and reuse, acceptance, promotion and withdrawal with a higher-version replacement. The 17 Marketplace service tests passed against a test database with simulated storage. The anonymous download route returned 404 for a hidden candidate, 410 for a withdrawn version and a redirect for the published fix. These checks did not publish or withdraw any production release.

The RxCode Debug build passed with the two-launch acceptance mode. A standalone macOS check using the shared SwiftUI model list selected `localAgent / offline-director` after 31 seconds with no account environment. Both acceptance phases rejected the missing production key and returned no success report. The shell checks also rejected an obsolete host, missing audio, an interrupted first launch, duplicate or stale reports and an archive changed during acceptance. The local archive retained its original digest.

## Release trigger evidence

For Film Workflow v1.18.0, [Create Release](https://github.com/rxtech-lab/film-workflow/actions/runs/52711418270) and [Build & Release](https://github.com/rxtech-lab/film-workflow/actions/runs/52711496440) both succeeded for commit `f26a206c1b2b0b96852a1ed66d147e6dd44dea76`. The desktop workflow listened for the same `release.created` event used by the extension workflow. The organization supplies the repository's `RELEASE_TOKEN`. The extension workflow still needs its own release run.

## Remaining acceptance work

- Production certificate issuance, trust pinning, notarization, protected environments and a published SDK revision.
- Run the built-in two-launch acceptance check in released RxCode on a clean macOS 26.2 runner. The local installer test does not exercise Launch Services registration, the live XPC picker, or a successful host restart with a production candidate.
- Live voice availability, remote status and cancellation behavior. Unknown outcomes require renewed approval. Flowcy and local text completions are the only directing paths enabled. Neither path currently exposes thinking or Fast mode in Plan Video.
- Production candidate installation, promotion, public digest verification and withdrawal rehearsal. See the [release guide](../../RELEASE.md).
