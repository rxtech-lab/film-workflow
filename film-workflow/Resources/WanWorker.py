"""Film Studio's isolated Wan 2.2 adapter. Only 'prepare' downloads code."""
import contextlib
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import threading
import time
from unittest.mock import patch

MLX_VIDEO = ("Blaizzy/mlx-video", "87db56a51758fefb748a359b90a5283bb8ba4837",
             "174adddb7797125438adbf1996f5c344cfbc6187ac0b49d58615e302302a7a45")
SPIELBERG = ("dtellz/spielberg", "f692f93d73af996169244e9d8fa0178d6383f0d6",
             "495e65d9384f2c27cc31474f6bbdfd8ce3e47003af3a9ad42111a84d3beab225")


def install_source(root, spec, prefixes):
    repo, commit, digest = spec
    archive = root / (commit + ".tar.gz")
    subprocess.run(["/usr/bin/curl", "-fsS", "--retry", "2", "--max-time", "300",
                    f"https://codeload.github.com/{repo}/tar.gz/{commit}", "-o", archive], check=True)
    if hashlib.sha256(archive.read_bytes()).hexdigest() != digest:
        raise ValueError(f"Unexpected source archive for {repo}. Update Film Studio and retry.")
    # Extract only reviewed modules. Skip the package entry points that eagerly
    # import unrelated LTX audio, server, and vision-language dependencies.
    with tarfile.open(archive) as tar:
        for item in tar:
            path = item.name.partition("/")[2]
            if not item.isfile() or not path.startswith(prefixes):
                continue
            item.name = path if path not in ("LICENSE", "NOTICE") else commit + "-" + path
            tar.extract(item, root, filter="data")
    archive.unlink()


def load_engine(root, animate):
    sys.path.insert(0, str(root / "engines"))
    import mlx_video  # Must precede Spielberg's incomplete vendored mlx_video.
    from mlx_video.models.wan_2 import generate, convert
    import mlx.core as mx
    if not mx.metal.is_available():
        raise RuntimeError("MLX could not access Metal on this Mac.")
    mx.eval(mx.ones((2, 2)) @ mx.ones((2, 2)))
    if animate:
        from engine.animate.pipeline import AnimatePipeline
        from engine.preprocess import extract
        import pose2d, utils
        extract.DET_ONNX = root.parent / "process_checkpoint/det/yolov10m.onnx"
        extract.POSE_ONNX = root.parent / "process_checkpoint/pose2d/vitpose_h_wholebody.onnx"


def convert_animate(source, dest):
    import mlx.core as mx
    from engine.weights import convert
    # The upstream entry point reads a single GGUF. Feed the official shards
    # into its same strict key/shape checks and 4-bit quantization instead.
    def read_shards(_):
        merged = {}
        for shard in sorted(source.glob("diffusion_pytorch_model-*.safetensors")):
            merged.update(load(str(shard)))
        return merged

    load = mx.load
    with patch.object(mx, "load", read_shards):
        convert.convert(str(source), str(dest))
    mx.clear_cache()
    convert.convert_aux(str(source), str(dest))
    convert.convert_clip(str(source), str(dest))


def prepare(animate):
    root = Path.cwd()
    source = root.parent
    engines = root / "engines"
    engines.mkdir(exist_ok=True)
    install_source(engines, MLX_VIDEO, ("mlx_video/models/wan_2/", "mlx_video/lora/",
                   "mlx_video/models/ltx_2/config.py", "mlx_video/models/ltx_2/video_vae/tiling.py", "LICENSE"))
    (engines / "mlx_video/__init__.py").touch()
    if animate:
        install_source(engines, SPIELBERG, ("engine/", "LICENSE", "NOTICE"))
    load_engine(root, animate)
    from transformers import AutoTokenizer
    AutoTokenizer.from_pretrained(source / "google/umt5-xxl", local_files_only=True)
    dest = root / "converted"
    dest.mkdir(exist_ok=True)
    if animate:
        from engine.preprocess import extract
        extract._get_pose2d()
        convert_animate(source, dest)
    else:
        from mlx_video.models.wan_2.convert import convert_wan_checkpoint
        convert_wan_checkpoint(str(source), str(dest), quantize=True, bits=4)
    from safetensors import safe_open
    for path in dest.glob("*.safetensors"):
        with safe_open(path, framework="numpy") as model:
            if not model.keys():
                raise ValueError(f"Empty converted weights in {path.name}")


def emit(kind, **fields):
    print(json.dumps(dict(type=kind, **fields)), file=sys.__stdout__, flush=True)


def watch_parent(parent):
    while os.getppid() == parent:
        time.sleep(1)
    os._exit(75)


def listen():
    # Avoid holding the buffered stdin lock while the interpreter shuts down.
    pending = b""
    while chunk := os.read(0, 1024):
        lines = (pending + chunk).split(b"\n")
        pending = lines.pop()
        if b"cancel" in lines:
            os._exit(75)
    os._exit(75)


def write_frames(video, job, fps):
    import numpy as np
    if video.ndim != 4 or video.shape[-1] != 3 or video.dtype != np.uint8 or len(video) != job["frames"]:
        raise ValueError("The MLX engine returned an unexpected number or format of frames.")
    emit("stage", stage="writing")
    path = Path(job["outputDirectory"]) / "frames.rgb"
    video.tofile(path)
    emit("frames", path=str(path), count=len(video), height=video.shape[1], width=video.shape[2], fps=fps)


def animation_pipeline(dest):
    from engine.animate.pipeline import AnimatePipeline

    class FilmPipeline(AnimatePipeline):
        def _load_dit(self, replace=False):
            model = super()._load_dit(replace=replace)

            def predict(x, t, clip, text, _padded_length, *conditioning):
                # The pinned runner pads to the voxel count. A single video
                # needs exactly one token per 1x2x2 patch, grouped by frame.
                # Padding here would mix face conditioning across frames.
                _, frames, height, width = x.shape
                length = frames * (height // 2) * (width // 2)
                return model(x, t, clip, text, length, *conditioning)

            return predict

    return FilmPipeline(dest)


def render(job):
    threading.Thread(target=watch_parent, args=(job["parentPID"],), daemon=True).start()
    threading.Thread(target=listen, daemon=True).start()
    emit("stage", stage="loading")
    source = Path(job["modelDirectory"])
    root = source / ".mlx"
    animate = job["modelName"] == "Wan2.2-Animate-14B"
    load_engine(root, animate)
    from transformers import AutoTokenizer
    tokenizer = AutoTokenizer.from_pretrained(source / "google/umt5-xxl", local_files_only=True)
    dest = root / "converted"
    steps = job["steps"]

    def progress(step, **_):
        emit("step", index=step, total=steps)
        if step == steps:
            emit("stage", stage="decoding")

    def diffusion(iterator, **_):
        for index, value in enumerate(iterator):
            yield value
            progress(index + 1)

    # Both pinned engines otherwise look up google/umt5-xxl on the Hub.
    with patch.object(AutoTokenizer, "from_pretrained", return_value=tokenizer):
        if animate:
            from engine.animate.pipeline import GenParams
            from engine.preprocess.extract import preprocess
            inputs = preprocess(job["motionPath"], job["imagePath"],
                                resolution_area=job["width"] * job["height"], max_frames=job["frames"])
            if len(inputs["pose_frames"]) < job["frames"]:
                raise ValueError("Driving video is too short for this preset. Choose fewer frames.")
            params = GenParams(clip_len=job["frames"], steps=steps, seed=job["seed"], prompt=job["prompt"])
            emit("stage", stage="encodingPrompt")
            video = animation_pipeline(dest).generate(inputs["pose_frames"], inputs["face_frames"],
                                                   inputs["ref_image"], params=params, progress=progress)
            write_frames(video, job, max(1, round(inputs["fps"])))
        else:
            from mlx_video.models.wan_2 import generate
            emit("stage", stage="encodingPrompt")
            # Hand uncompressed frames to the same AVFoundation encoder as Swift.
            generate.save_video = lambda video, path, fps: write_frames(video, job, fps)
            generate.tqdm = diffusion
            generate.generate_video(str(dest), job["prompt"], image=job.get("imagePath"),
                                    width=job["width"], height=job["height"], num_frames=job["frames"],
                                    steps=steps, seed=job["seed"])


if __name__ == "__main__":
    if sys.argv[1] == "prepare":
        prepare(sys.argv[2] == "Wan-AI/Wan2.2-Animate-14B")
    else:
        with contextlib.redirect_stdout(sys.stderr):
            try:
                render(json.loads(Path(sys.argv[2]).read_text()))
            except Exception as exc:
                emit("failed", message=str(exc))
                raise
