#!/bin/bash
# Reproducer for conda-forge/pytorch-cpu-feedstock#569. Never fails the job;
# read the "REPRO SUMMARY" block in the log.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"

python -c "import torch, platform; print(torch.__version__, platform.machine()); print(torch.__config__.show())"
sysctl -n machdep.cpu.brand_string machdep.cpu.features machdep.cpu.leaf7_features || true
conda list -p "$PREFIX" 2>/dev/null | grep -E "^(libtorch|pytorch|llvm-openmp|libcxx|mkl|sleef|onednn) " || true

summary=()
for cap in "" avx2 default; do
  out="$(ATEN_CPU_CAPABILITY=$cap python "$here/op_probe.py" 2>&1)"
  echo "$out"
  summary+=("$(echo "$out" | grep '^OP_PROBE')")
done

cd "$work"
curl -sSfLO https://pypi.org/packages/source/t/torchani/torchani-2.15.1.tar.gz
echo "10de1cb5d5252781b17a6cd5d7dcf8c65bea9babeb3100b11527187b40577de4  torchani-2.15.1.tar.gz" | shasum -a 256 -c
tar xzf torchani-2.15.1.tar.gz
cd torchani-2.15.1
SETUPTOOLS_SCM_PRETEND_VERSION=2.15.1 python -m pip install . --no-deps --no-build-isolation -q

sel="TestANI2x_cpu or TestANI2dr_cpu or TestANImbisv_cpu"
run() {
  local label="$1"; shift
  if env "$@" python -m pytest -q -p no:cacheprovider tests/test_energies.py -k "$sel" 2>&1 | tee "$work/log" | tail -40; then :; fi
  summary+=("torchani[$label]: $(grep -E '[0-9]+ (passed|failed)' "$work/log" | tail -1)")
}
run "cap=auto"              ATEN_CPU_CAPABILITY=
run "cap=avx2"              ATEN_CPU_CAPABILITY=avx2
run "cap=default"           ATEN_CPU_CAPABILITY=default
run "cap=auto,omp=1"        ATEN_CPU_CAPABILITY= OMP_NUM_THREADS=1

echo "==================== REPRO SUMMARY ===================="
printf '%s\n' "${summary[@]}"
echo "======================================================="
cd /
rm -rf "$work"
exit 0
