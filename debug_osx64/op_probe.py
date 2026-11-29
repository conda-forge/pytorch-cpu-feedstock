import os

import torch
import torch.nn.functional as F

torch.manual_seed(0)
cap = torch.backends.cpu.get_cpu_capability()
print(f"ATEN_CPU_CAPABILITY={os.environ.get('ATEN_CPU_CAPABILITY', '<unset>')} -> {cap}, "
      f"threads={torch.get_num_threads()}")

# odd length so both the vector body and the scalar/masked tail are exercised
N = 4099
pos = torch.rand(N, dtype=torch.float64) * 8 + 0.05
sym = torch.randn(N, dtype=torch.float64) * 3

unary = {
    "exp": (torch.exp, sym),
    "expm1": (torch.expm1, sym),
    "log": (torch.log, pos),
    "log1p": (torch.log1p, pos),
    "sqrt": (torch.sqrt, pos),
    "rsqrt": (torch.rsqrt, pos),
    "reciprocal": (torch.reciprocal, pos),
    "erf": (torch.erf, sym),
    "erfc": (torch.erfc, sym),
    "tanh": (torch.tanh, sym),
    "sigmoid": (torch.sigmoid, sym),
    "cos": (torch.cos, sym),
    "sin": (torch.sin, sym),
    "gelu": (F.gelu, sym),
    "gelu_tanh": (lambda x: F.gelu(x, approximate="tanh"), sym),
    "celu_0.1": (lambda x: F.celu(x, 0.1), sym),
    "softplus": (F.softplus, sym),
    "pow6": (lambda x: x.pow(6), pos),
    "pow8": (lambda x: x.pow(8), pos),
    "pow_tensor": (lambda x: x.pow(torch.full_like(x, 2.5)), pos),
    "square": (lambda x: x ** 2, sym),
}

bad = []


def check(name, got, ref, atol=0.0):
    got = got.double()
    err = ((got - ref).abs() - atol).clamp_min(0) / ref.abs().clamp_min(1e-2)
    worst = err.max().item()
    flag = "BAD" if worst > 1e-4 else "ok"
    if flag == "BAD":
        bad.append(name)
    print(f"  {flag:3} {name:14} max_rel_err={worst:.3e}")


for name, (fn, x) in unary.items():
    xf = x.float()
    check(name, fn(xf), fn(xf.double()))

# reductions, scatter and BLAS paths
idx = torch.randint(0, 37, (N,))
src = torch.randn(N, dtype=torch.float64).float().double()
check("sum", src.float().sum().reshape(1), src.sum().reshape(1), atol=1e-4)
check("index_add", torch.zeros(37).index_add(0, idx, src.float()),
      torch.zeros(37, dtype=torch.float64).index_add(0, idx, src), atol=1e-4)
check("scatter_add", torch.zeros(37).scatter_add(0, idx, src.float()),
      torch.zeros(37, dtype=torch.float64).scatter_add(0, idx, src), atol=1e-4)
a = torch.randn(65, 257).double()
w = torch.randn(31, 257).double()
check("linear_nobias", F.linear(a.float(), w.float()), F.linear(a, w), atol=1e-3)
check("matmul", a.float() @ w.float().T, a @ w.T, atol=1e-3)

print(f"OP_PROBE[{cap}] BAD: {', '.join(bad) if bad else 'none'}")
