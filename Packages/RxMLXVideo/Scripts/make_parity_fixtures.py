import os, sys, time
sys.path.insert(0, sys.argv[1])          # parent of the reference `wan` package
MODEL, OUT = sys.argv[2], sys.argv[3]
import mlx.core as mx
import numpy as np
import wan.utils as U
U._hf_download = lambda repo, f: os.path.join(MODEL, f)   # local files only
from wan.pipeline import WanPipeline

PROMPT = "A red fox trotting through fresh snow in a pine forest, cinematic lighting"
NEG = "Text, watermarks, blurry image, JPEG artifacts"
t0 = time.time()
p = WanPipeline("t2v-1.3B")
print("loaded", time.time() - t0, flush=True)
out = {}
out["context_p"] = p._encode_text(PROMPT)
out["context_n"] = p._encode_text(NEG)
mx.eval(out)
mx.random.seed(42)
out["x_T"] = mx.random.normal((2, 30, 52, 16)).astype(mx.bfloat16)
flow_out, _ = p.flow(out["x_T"], t=mx.array([999.0]), context=out["context_p"])
out["flow_out"] = flow_out.astype(mx.float32)
mx.eval(out)
mx.random.seed(7)
out["vae_latents"] = mx.random.normal((2, 30, 52, 16))
out["vae_video"] = p.decode(out["vae_latents"]).astype(mx.float32)
mx.eval(out)
print("components", time.time() - t0, flush=True)
gen = p.generate_latents(PROMPT, negative_prompt=NEG, size=(416, 240), frame_num=5, num_steps=6, seed=42)
x = None
for i, item in enumerate(gen):
    if i == 0:
        mx.eval(item)
        continue
    x = item
    mx.eval(x)
out["gen_latents"] = x.astype(mx.float32)
video = p.decode(x)
mx.eval(video)
if video.min().item() < 0:
    video = (video + 1.0) / 2.0
out["gen_video_u8"] = mx.clip(video * 255, 0, 255).astype(mx.uint8)
mx.eval(out)
mx.save_safetensors(os.path.join(OUT, "parity.safetensors"), out)
print("done", time.time() - t0, {k: (v.shape, str(v.dtype)) for k, v in out.items()})
