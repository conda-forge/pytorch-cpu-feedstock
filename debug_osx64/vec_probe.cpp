// Runs PyTorch's header-only Vectorized<float> math the way CPU kernels do
// (full vectors + a partial tail via loadu/store with count) and compares the
// results against double precision. Also prints a hash of the output bits so
// builds from different compilers can be diffed exactly.
#include <ATen/cpu/vec/functional.h>
#include <ATen/cpu/vec/vec.h>

#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <functional>
#include <random>
#include <string>
#include <vector>

using at::vec::Vectorized;
using V = Vectorized<float>;

static constexpr int N = 4099;

struct Result {
  double max_rel = 0;
  uint64_t hash = 1469598103934665603ull;
};

static Result compare(const std::vector<float>& got, const std::vector<double>& ref) {
  Result r;
  for (size_t i = 0; i < got.size(); ++i) {
    double d = std::abs((double)got[i] - ref[i]) / std::max(std::abs(ref[i]), 1e-2);
    if (std::isnan(got[i]) != std::isnan(ref[i])) d = INFINITY;
    if (!std::isnan(d) && d > r.max_rel) r.max_rel = d;
    uint32_t bits;
    std::memcpy(&bits, &got[i], 4);
    r.hash = (r.hash ^ bits) * 1099511628211ull;
  }
  return r;
}

static int bad = 0;

static void report(const char* name, const Result& r) {
  const bool is_bad = r.max_rel > 1e-4;
  bad += is_bad;
  std::printf("  %-3s %-14s max_rel_err=%.3e hash=%016llx\n", is_bad ? "BAD" : "ok", name,
              r.max_rel, (unsigned long long)r.hash);
}

template <typename VF, typename SF>
static void unary(const char* name, const std::vector<float>& x, VF vf, SF sf) {
  std::vector<float> out(x.size());
  const int64_t n = x.size();
  for (int64_t i = 0; i < n; i += V::size()) {
    const int64_t c = std::min<int64_t>(V::size(), n - i);
    vf(V::loadu(x.data() + i, c)).store(out.data() + i, c);
  }
  std::vector<double> ref(n);
  for (int64_t i = 0; i < n; ++i) ref[i] = sf((double)x[i]);
  report(name, compare(out, ref));
}

int main() {
  std::mt19937 gen(0);
  std::normal_distribution<float> normal(0.f, 3.f);
  std::uniform_real_distribution<float> uni(0.05f, 8.f);
  std::vector<float> sym(N), pos(N);
  for (int i = 0; i < N; ++i) {
    sym[i] = normal(gen);
    pos[i] = uni(gen);
  }
  std::printf("vec_probe: %s, V::size()=%d\n", __VERSION__, (int)V::size());

  unary("exp", sym, [](V v) { return v.exp(); }, [](double x) { return std::exp(x); });
  unary("exp_u20", sym, [](V v) { return v.exp_u20(); }, [](double x) { return std::exp(x); });
  unary("exp2", sym, [](V v) { return v.exp2(); }, [](double x) { return std::exp2(x); });
  unary("expm1", sym, [](V v) { return v.expm1(); }, [](double x) { return std::expm1(x); });
  unary("log", pos, [](V v) { return v.log(); }, [](double x) { return std::log(x); });
  unary("log1p", pos, [](V v) { return v.log1p(); }, [](double x) { return std::log1p(x); });
  unary("log2", pos, [](V v) { return v.log2(); }, [](double x) { return std::log2(x); });
  unary("sqrt", pos, [](V v) { return v.sqrt(); }, [](double x) { return std::sqrt(x); });
  unary("rsqrt", pos, [](V v) { return v.rsqrt(); }, [](double x) { return 1 / std::sqrt(x); });
  unary("reciprocal", pos, [](V v) { return v.reciprocal(); }, [](double x) { return 1 / x; });
  unary("erf", sym, [](V v) { return v.erf(); }, [](double x) { return std::erf(x); });
  unary("erfc", sym, [](V v) { return v.erfc(); }, [](double x) { return std::erfc(x); });
  unary("tanh", sym, [](V v) { return v.tanh(); }, [](double x) { return std::tanh(x); });
  unary("sin", sym, [](V v) { return v.sin(); }, [](double x) { return std::sin(x); });
  unary("cos", sym, [](V v) { return v.cos(); }, [](double x) { return std::cos(x); });
  unary("pow6", pos, [](V v) { return v.pow(V(6.f)); }, [](double x) { return std::pow(x, 6); });
  unary("pow2.5", pos, [](V v) { return v.pow(V(2.5f)); }, [](double x) { return std::pow(x, 2.5); });
  // GeluKernel's erf path: x * 0.5 * (1 + erf(x / sqrt(2)))
  unary("gelu", sym,
        [](V v) { return v * V(0.5f) * (V(1.f) + (v * V((float)M_SQRT1_2)).erf()); },
        [](double x) { return x * 0.5 * (1 + std::erf(x * M_SQRT1_2)); });
  // softplus (beta=1, threshold=20) and celu(alpha=0.1) as in the CPU kernels
  unary("softplus", sym,
        [](V v) { return V::blendv((V(1.f) + v.exp()).log(), v, v > V(20.f)); },
        [](double x) { return x > 20 ? x : std::log1p(std::exp(x)); });
  unary("celu", sym,
        [](V v) {
          return V::blendv(V(0.1f) * (v / V(0.1f)).expm1(), v, v > V(0.f));
        },
        [](double x) { return x > 0 ? x : 0.1 * std::expm1(x / 0.1); });
  unary("fmadd", sym, [](V v) { return at::vec::fmadd(v, V(1.5f), V(-0.25f)); },
        [](double x) { return x * 1.5 - 0.25; });

  // reduction over the whole array with a partial tail
  {
    float s = at::vec::reduce_all<float>([](V& a, V& b) { return a + b; }, sym.data(), N);
    double ref = 0;
    for (float v : sym) ref += v;
    report("reduce_sum", compare({s}, {ref}));
  }

  std::printf("VEC_PROBE BAD: %d\n", bad);
  return 0;
}
