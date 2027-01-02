# Plan Video verification and release

The Marketplace source lives in `RxCodeExtension`. The workspace service test command is `plan-video`. Its reply is a smoke test only. It cannot authorize generation.

Pull requests check the manifest, Swift and shell syntax, the sample and the offline release scripts. Until the repository variable `RXCODE_SDK_REVISION` points to a published Plan Services commit, CI warns and skips PR packaging when the variable is empty. A malformed pin fails packaging. Releases always require the pin and all installation and promotion checks.

If **Verify source and pins** fails, check the `RXCODE_SDK_REVISION` repository variable and `RxCodeExtension/motion-revision`. Each must contain a full 40-character lowercase Git SHA. The workflow validates both before checking out either dependency. If **Verify SDK checkout and release trust** fails, check that the released RxCode commit uses Developer ID signing and its `production-trust.json` contains both the `flowcyCut` key ID and a matching entry in `keys`. After correcting configuration, retry failed jobs on the same run to reuse its signed artifact. For a failure before signing that needs updated CI scripts, run the FlowcyCut extension workflow from `main` with the existing published tag as `release_tag`. This uses the tagged extension and FilmCore sources and leaves the app release untouched.

## Local fixture

Use Apple Silicon with Xcode, Rust, the MotionSwift native build prerequisites, ffmpeg, ffprobe, jq and an offline macOS voice. The SDK and runtime can be sibling checkouts. Set `WORK` to a new scratch directory. Pin RxCode to a revision with the Plan Services API. Use the revision in `motion-revision` and apply `portable-renderer.patch` once to that checkout. It enables portable compilation for stills and disables fetch during sandboxed rendering. The package script checks both the revision and patch.

Run these commands from the Film Workflow root with no production secrets.

```bash
export RXCODE_ROOT="$PWD/../RxCode"
export MOTIONSWIFT_ROOT="$PWD/../MotionSwift"
export RXCODE_CLI="$RXCODE_ROOT/Packages/.build/debug/rxcode-extension"
export FLOWCYCUT_PACKAGE="${WORK:?Choose a scratch directory}/package"
TMPDIR="$WORK" python3 RxCodeExtension/Fixture/release_checks.py -v
swift build --package-path "$RXCODE_ROOT/Packages" --product rxcode-extension
make -C "$MOTIONSWIFT_ROOT" compiler native
scripts/rxcode-package.sh "$FLOWCYCUT_PACKAGE" 0.0.0
scripts/rxcode-fixture.sh "$FLOWCYCUT_PACKAGE"
swift test --package-path RxCodeExtension --scratch-path "$WORK/acceptance"
```

The installer test uses a new support directory, an offline catalog, fixture signing keys and the production archive verifier. The activation callback is empty. Test requests use the extension's Swift handlers with a simulated host. The test runs the packaged renderer in the host sandbox, uses offline narration, checks the MP4 with AVFoundation and checks that uninstall leaves the attachment intact. The app's system extension discovery, picker presentation, authentication and billing require separate integration checks. The review captures under `Fixture/Review` use fixture data. They are excluded from the archive.

For a recovery-only run with an existing package, use `swift test --package-path RxCodeExtension --scratch-path "$WORK/acceptance" --filter signedInstallRecovery`. Set `FLOWCYCUT_DEVELOPER_ID=1` for a Developer ID fixture with a test Marketplace key. Set `FLOWCYCUT_PRODUCTION=1` for a production candidate. The recovery test rejects invalid signatures and damaged archives, injects an activation failure, reinstalls the same bytes, and reopens the installer after disabling and revoking the release. It checks a saved attachment without rendering. Its revocation key and policy are local to the test.

The offline script tests simulate the host, system identity and HTTP requests. They never provide evidence to the production promotion job.

## Installed acceptance

The release job transfers the signed package unchanged. A separate artifact supplies the two offline speech files and scene document. On the clean runner, `scripts/rxcode-accept.sh` checks macOS, architecture, Developer ID, the host identifier and the acceptance protocol version. It starts the released app twice with a fresh temporary directory and run identifier. Neither process starts the normal workspace or needs a Flowcy login.

1. The first launch verifies the signature against RxCode's bundled production key, installs the candidate and activates the extension. If macOS requests extension enablement, the runner operator has two minutes to approve it. The host exercises the native model list after 31 seconds, simulates interrupted requests, saves the directing result and checks that a disconnected panel cannot accept work.
2. The second launch verifies the installation again, reads the same section from plan history and fails if the completed directing request would repeat. It uses fixture speech, the installed renderer and the inline player. The report requires a playable attachment after uninstall.

The host uses a single local fixture model and a restricted broker with simulated account and provider events. Live provider access, billing and remote cancellation are separate checks. The script requires one new report matching the archive digest and rehashes the archive before forwarding that digest to promotion. If either process fails, the candidate stays hidden.

## Withdrawal and replacement rehearsal

After the upload, CI checks that the anonymous download route returns 404 for the candidate and that its version is absent from the public catalog. Earlier public versions can remain listed. Promotion downloads the acceptance report from the successful host job and checks all of its results against the archive digest again.

1. Withdraw the designated test release in the publisher dashboard. Record its version without the leading `v`.
2. Set `FLOWCYCUT_WITHDRAWN_VERSION` in the `flowcycut-promotion` environment for the replacement release. CI requires a higher version and checks that the old download returns HTTP 410 with status `yanked`. It repeats the withdrawal check after verifying the new public download. A missing release or a revoked key cannot pass this rehearsal.
3. If the post-promotion check fails, the replacement may already be public. Suspend further promotion and investigate before retrying. Clear the variable once the rehearsal passes and retain the successful workflow run and acceptance report.

To repeat just the public checks, put the replacement's signed package files and its matching `acceptance.json` in one directory. This command performs anonymous reads and requires no publisher credentials. The versions below are examples.

```bash
RELEASE_TAG=v1.2.1 scripts/rxcode-publish.sh "$WORK/package" verify-recovery 1.2.0
```

## Data and retries

RxCode stores each approval, request receipts, checked scenes, narration and final video under its application support directory in `PlanVideos/<plan>/<account hash>/<job>`. Successful attachment removes the render staging directory. Failed and interrupted job folders stay available for recovery. There is no automatic expiration of the source or completed versions. Clearing app data removes these files. Save MP4 exports an independent copy.

An interrupted submission without a definitive receipt must be treated as possibly billed. No automatic paid retry is allowed. Review the usage warning before approving the missing speech or starting another direction. A local render retry uses the saved frames and audio. Keep generated scripts disabled. Only the signed template can run.

## Production prerequisites

1. Deploy the Marketplace scope and set `FLOWCYCUT_PUBLISHER_USER_ID` to the owning account. Issue its dedicated certificate with automatic publication disabled. Pin its key ID in `flowcyCut` and its public key in `keys` in RxCode's production trust resource. An empty role deliberately rejects every production signer for FlowcyCut.
2. Ship RxCode with the trust update and plugin API 2.1. Configure the repository variable `RXCODE_SDK_REVISION` with that exact 40-character commit. The release creation workflow needs a `RELEASE_TOKEN` able to trigger release events. Confirm this on a rehearsal tag reachable from main.
3. Leave `flowcycut-pr` unprivileged. The `flowcycut-sign` environment needs `BUILD_CERTIFICATE_BASE64`, `P12_PASSWORD`, `SIGNING_CERTIFICATE_NAME`, `APPLE_ID`, `APPLE_ID_PWD`, `APPLE_TEAM_ID` and the dedicated JSON `FLOWCY_EXTENSION_CERTIFICATE`. Configure `FLOWCY_EXTENSION_TOKEN` separately in `flowcycut-upload` and `flowcycut-promotion`. Use the certificate upload token for staging. The promotion endpoint requires an authorized publisher's extension-write personal token for the same owner.
4. Use a clean, unlocked self-hosted Apple Silicon Mac labeled `ui-tests` with macOS 26.2 or newer, jq and a graphical login session. CI locates the stable release tag at the pinned SDK commit and copies Flowcy.app from its DMG into the job’s temporary directory. A runner with the matching released app already installed can set `RXCODE_RELEASE_APP`. The host must pass Developer ID verification and declare `FlowcyCutAcceptanceVersion` 1.
5. CI automatically promotes the exact accepted digest when installed-app checks pass. No deployment reviewer is required. Re-run failed downstream jobs using the original signed artifact. If the artifact is lost after upload, release a higher version. If public verification fails, suspend promotion, withdraw the affected version and verify catalog removal. Revoke unsafe versions or compromised keys through the signed revocation process. Use the withdrawal rehearsal above to test a higher-version replacement.
