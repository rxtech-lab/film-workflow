# Reference fixtures

The WanMLX tests compare the Swift port with the reference MLX Python
implementation, [mlx-examples `video/wan2.1` @ 796f5b5](https://github.com/ml-explore/mlx-examples/tree/796f5b53cab69a3d48a44233ce21aae889e94a08/video/wan2.1).

Set up a throwaway environment (outside the repo):

```sh
uv venv -p 3.12 /tmp/wan-ref
uv pip install -p /tmp/wan-ref/bin/python "mlx==0.33.0" torch numpy einops tqdm "tokenizers<1"
# Check out mlx-examples at 796f5b5 and expose video/wan2.1/wan as a package
# named `wan` inside some directory REF.
```

Small fixtures (committed in `Tests/WanMLXTests/Fixtures`):

| Script | Output |
| --- | --- |
| `make_tokenizer_fixture.py <tokenizer.json> <out.json>` | `tokenizer_cases.json` (Hugging Face `tokenizers` ids) |
| `make_scheduler_fixture.py <REF/wan> <out.json>` | `scheduler_cases.json` (reference UniPC) |
| `make_checkpoint_fixture.py <out.pth> <out.json>` | `small_checkpoint.pth/.json` (torch.save layouts) |

Real-weight parity (not committed; ~18 GB of weights):

```sh
python -I make_parity_fixtures.py REF <model-dir> <parity-dir>
TEST_RUNNER_WAN_MODEL_DIR=<model-dir> TEST_RUNNER_WAN_PARITY_DIR=<parity-dir> \
  xcodebuild test -scheme RxMLXVideo-Package -destination 'platform=macOS,arch=arm64' \
  -only-testing:WanMLXTests/ReferenceParityTests
```

`<model-dir>` holds the Wan-AI/Wan2.1-T2V-1.3B files at revision
37ec512624d61f7aa208f7ea8140a131f93afc9a. Run `swift build`/`swift test`
through Xcode (`xcodebuild`): plain SwiftPM cannot compile MLX's Metal shaders.
