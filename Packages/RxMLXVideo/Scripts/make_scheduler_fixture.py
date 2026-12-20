import json, sys, math
sys.path.insert(0, sys.argv[1])
import mlx.core as mx
from sampler import FlowUniPCMultistepScheduler
cases = []
for steps, shift, dtype in [(8, 5.0, "bfloat16"), (30, 5.0, "float32"), (50, 5.0, "bfloat16"), (12, 3.0, "float32")]:
    s = FlowUniPCMultistepScheduler()
    s.set_timesteps(steps, shift=shift)
    dt = getattr(mx, dtype)
    x = (mx.arange(24, dtype=mx.float32).reshape(2, 3, 4) / 12.0 - 1.0).astype(dt)
    for i, t in enumerate(s.timesteps.tolist()):
        out = (0.3 * x.astype(mx.float32) + 0.1 * math.cos(i) - 0.2).astype(dt)
        x = s.step(out, mx.array(t), x)
        mx.eval(x)
    cases.append({"steps": steps, "shift": shift, "dtype": dtype,
                  "timesteps": s.timesteps.tolist(),
                  "sigmas": s.sigmas.tolist(),
                  "final": x.astype(mx.float32).flatten().tolist()})
json.dump(cases, open(sys.argv[2], "w"))
print(cases[0]["timesteps"], cases[0]["final"][:4])
