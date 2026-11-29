import math
import os
import subprocess
import sys

import torch
import torch.nn.functional as F

xs = torch.tensor([-3.0, -1.0, -0.5, -0.1, 0.1, 0.5, 1.0, 2.0, 3.0])


def ref_erf(x):
    return x * 0.5 * (1 + torch.erf(x.double() / math.sqrt(2)))


def ref_tanh(x):
    x = x.double()
    return 0.5 * x * (1 + torch.tanh(math.sqrt(2 / math.pi) * (x + 0.044715 * x**3)))


def err(got, ref):
    return ((got.double() - ref).abs() / ref.abs().clamp_min(1e-2)).max().item()


def table(label, fn):
    got = fn(xs)
    print(f"  {label}")
    for x, g, r in zip(xs.tolist(), got.tolist(), ref_erf(xs).tolist()):
        print(f"    x={x:+.2f} got={g:+.6f} ref={r:+.6f} got/ref={g / r:.6f} got/x={g / x:.6f}")


big = torch.randn(4099) * 3
one = torch.tensor([1.3])
print("mkldnn available:", torch.backends.mkldnn.is_available(),
      "enabled:", torch.backends.mkldnn.enabled)
rows = []
for enabled in (True, False):
    with torch.backends.mkldnn.flags(enabled=enabled):
        tag = f"mkldnn={'on ' if enabled else 'off'}"
        rows.append((tag, "gelu erf  n=4099", err(F.gelu(big), ref_erf(big))))
        rows.append((tag, "gelu erf  n=1", err(F.gelu(one), ref_erf(one))))
        rows.append((tag, "gelu erf  noncontig", err(F.gelu(big[::2]), ref_erf(big[::2]))))
        rows.append((tag, "gelu tanh n=4099",
                     err(F.gelu(big, approximate="tanh"), ref_tanh(big))))
        x = big.clone().requires_grad_()
        F.gelu(x).sum().backward()
        xd = big.double().requires_grad_()
        F.gelu(xd).sum().backward()
        rows.append((tag, "gelu erf  backward", err(x.grad, xd.grad)))
        rows.append((tag, "gelu erf  float64", err(F.gelu(big.double()), ref_erf(big))))
        table(tag + " values", F.gelu)

print("GELU_PROBE")
for tag, name, e in rows:
    print(f"  {'BAD' if e > 1e-4 else 'ok ':3} {tag} {name:20} max_rel_err={e:.3e}")

if "--no-verbose" not in sys.argv:
    out = subprocess.run(
        [sys.executable, __file__, "--no-verbose"],
        env={**os.environ, "ONEDNN_VERBOSE": "all"},
        capture_output=True, text=True,
    ).stdout
    print("ONEDNN_VERBOSE (eltwise and info lines):")
    seen = set()
    for line in out.splitlines():
        if line.startswith("onednn_verbose") and ("eltwise" in line or ",info," in line):
            key = line.rsplit(",", 1)[0]
            if key not in seen:
                seen.add(key)
                print("   ", line[:400])
