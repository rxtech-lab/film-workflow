import json, sys, collections, torch
torch.manual_seed(0)
base = torch.arange(60, dtype=torch.float32).reshape(6, 10) / 7.0
sd = collections.OrderedDict()
sd["plain.weight"] = base.clone()
sd["slice.offset"] = base[2:4]                 # shares storage, offset 20
sd["view.transposed"] = base.t()               # non-contiguous strides
sd["bf16.weight"] = (torch.randn(3, 5) * 3).to(torch.bfloat16)
sd["param.bias"] = torch.nn.Parameter(torch.linspace(-1, 1, 7))
sd["half.weight"] = torch.randn(2, 4).half()
sd["scalar"] = torch.tensor(3.5)
sd["embedding.weight"] = torch.randn(9, 4)
torch.save(sd, sys.argv[1])
expect = {k: {"shape": list(v.shape), "values": v.detach().float().flatten().tolist()} for k, v in sd.items()}
json.dump(expect, open(sys.argv[2], "w"))
print("ok", list(expect))
