"""Offline text/image video generation using the installed Diffusers API."""
import contextlib
import inspect
import json
import os
from pathlib import Path
import sys
import threading

# -I excludes the script directory. Only the app bundle supplies worker code.
sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from WanWorker import emit, listen, watch_parent, write_frames

os.environ["HF_HUB_OFFLINE"] = "1"
os.environ["PYTORCH_ENABLE_MPS_FALLBACK"] = "1"


def checked_pipeline(source, image):
    import diffusers

    index = json.loads((source / "model_index.json").read_text())
    name = index.get("_class_name")
    if not isinstance(name, str) or not name.isidentifier() or not name.endswith("Pipeline"):
        raise ValueError("A built-in Diffusers pipeline is required.")
    cls = getattr(diffusers, name, None)
    if not inspect.isclass(cls) or not issubclass(cls, diffusers.DiffusionPipeline):
        raise ValueError(f"{name} is unavailable in this version of Diffusers.")
    params = inspect.signature(cls.__call__).parameters
    inputs = {"prompt", "num_frames", "num_inference_steps", "generator", "height", "width", "output_type"}
    if image:
        inputs.add("image")
    required = {key for key, param in params.items() if key != "self" and param.default is inspect.Parameter.empty}
    if not inputs.issubset(params) or not required.issubset(inputs):
        raise ValueError(f"{name} does not support this combination of prompt, media and video settings.")

    # Don't let model metadata select arbitrary Python modules or local paths.
    for key, value in index.items():
        if key.startswith("_"):
            if key not in ("_class_name", "_diffusers_version", "_name_or_path"):
                raise ValueError(f"Unsupported pipeline metadata: {key}")
            continue
        if not key.isidentifier() or key not in inspect.signature(cls.__init__).parameters:
            raise ValueError(f"Unknown pipeline component: {key}")
        if not isinstance(value, list) or value == [None, None]:
            continue
        if (len(value) != 2 or value[0] not in ("transformers", "diffusers")
                or not isinstance(value[1], str) or not value[1].isidentifier() or not value[1][0].isupper()):
            raise ValueError(f"Custom component code is disabled for {key}.")
        folder = source / key
        if not folder.is_dir() or folder.is_symlink():
            raise ValueError(f"Missing local component: {key}")
        for file in folder.iterdir():
            if file.is_symlink() or not file.is_file() or file.suffix.lower() not in {
                ".json", ".safetensors", ".model", ".txt", ".vocab", ".jinja", ".tiktoken", ".bpe"
            }:
                raise ValueError(f"Unsupported file in component: {key}/{file.name}")
            if file.name.endswith(".index.json"):
                for shard in json.loads(file.read_text())["weight_map"].values():
                    if Path(shard).name != shard or not shard.endswith(".safetensors") or not (folder / shard).is_file():
                        raise ValueError(f"Missing or invalid safetensors shard in {key}.")
    return cls, params


def load(source, image):
    import torch

    cls, params = checked_pipeline(source, image)
    if not torch.backends.mps.is_available():
        raise RuntimeError("PyTorch could not access Metal on this Mac.")
    pipe = cls.from_pretrained(str(source), local_files_only=True, use_safetensors=True,
                               torch_dtype=torch.float16)
    pipe.to("mps")
    pipe.set_progress_bar_config(disable=True)
    if hasattr(pipe.vae, "enable_tiling"):
        pipe.vae.enable_tiling()
    return pipe, params


def render(job):
    import numpy as np
    import torch
    from PIL import Image

    emit("stage", stage="loading")
    image = job["modelName"] == "diffusers-image"
    pipe, params = load(Path(job["modelDirectory"]), image)
    steps = job["steps"]
    options = dict(prompt=job["prompt"], width=job["width"], height=job["height"],
                   num_frames=job["frames"], num_inference_steps=steps, output_type="np",
                   generator=torch.Generator(device="cpu").manual_seed(job["seed"]))
    if image:
        with Image.open(job["imagePath"]) as frame:
            options["image"] = frame.convert("RGB")
    if "callback_on_step_end" in params:
        def progress(pipeline, index, timestep, state):
            emit("step", index=index + 1, total=steps)
            if index + 1 == steps:
                emit("stage", stage="decoding")
            return state
        options["callback_on_step_end"] = progress
    emit("stage", stage="encodingPrompt")
    with torch.inference_mode():
        frames = np.asarray(pipe(**options).frames[0])
    if frames.shape != (job["frames"], job["height"], job["width"], 3) or not np.isfinite(frames).all():
        raise ValueError("The pipeline returned invalid frames or a different resolution or duration.")
    write_frames(np.rint(frames.clip(0, 1) * 255).astype(np.uint8), job, 16)


if __name__ == "__main__":
    if sys.argv[1] == "prepare":
        load(Path.cwd().parent, sys.argv[2] == "diffusers-image")
    else:
        with contextlib.redirect_stdout(sys.stderr):
            try:
                request = json.loads(Path(sys.argv[2]).read_text())
                threading.Thread(target=watch_parent, args=(request["parentPID"],), daemon=True).start()
                threading.Thread(target=listen, daemon=True).start()
                render(request)
            except Exception as exc:
                emit("failed", message=str(exc))
                raise
