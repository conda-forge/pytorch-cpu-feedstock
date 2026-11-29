// Runs oneDNN's eltwise_gelu_erf forward and backward on f32 and compares
// against double precision.
#include <dnnl.hpp>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <random>
#include <vector>

using namespace dnnl;

int main() {
  const memory::dim n = 4099;
  std::mt19937 gen(0);
  std::normal_distribution<float> normal(0.f, 3.f);
  std::vector<float> x(n), y(n), dy(n, 1.f), dx(n);
  for (auto& v : x) v = normal(gen);

  engine eng(engine::kind::cpu, 0);
  stream s(eng);
  memory::desc md({n}, memory::data_type::f32, memory::format_tag::a);
  memory xm(md, eng, x.data()), ym(md, eng, y.data());
  memory dym(md, eng, dy.data()), dxm(md, eng, dx.data());

  auto fwd_pd = eltwise_forward::primitive_desc(
      eng, prop_kind::forward_training, algorithm::eltwise_gelu_erf, md, md, 0.f, 0.f);
  std::printf("impl: %s\n", fwd_pd.impl_info_str());
  eltwise_forward(fwd_pd).execute(s, {{DNNL_ARG_SRC, xm}, {DNNL_ARG_DST, ym}});
  auto bwd_pd = eltwise_backward::primitive_desc(
      eng, algorithm::eltwise_gelu_erf, md, md, md, 0.f, 0.f, fwd_pd);
  eltwise_backward(bwd_pd).execute(
      s, {{DNNL_ARG_SRC, xm}, {DNNL_ARG_DIFF_DST, dym}, {DNNL_ARG_DIFF_SRC, dxm}});
  s.wait();

  double fwd = 0, bwd = 0;
  for (memory::dim i = 0; i < n; ++i) {
    const double xi = x[i];
    const double cdf = 0.5 * (1 + std::erf(xi / std::sqrt(2.0)));
    const double pdf = std::exp(-0.5 * xi * xi) / std::sqrt(2 * M_PI);
    fwd = std::max(fwd, std::abs(y[i] - xi * cdf) / std::max(std::abs(xi * cdf), 1e-2));
    const double g = cdf + xi * pdf;
    bwd = std::max(bwd, std::abs(dx[i] - g) / std::max(std::abs(g), 1e-2));
  }
  const int v[] = {-3, -1, 0, 1, 3};
  for (int k = 0; k < 5; ++k) {
    // nearest sample to each probe value, for a readable table
    memory::dim best = 0;
    for (memory::dim i = 0; i < n; ++i)
      if (std::abs(x[i] - v[k]) < std::abs(x[best] - v[k])) best = i;
    const double xi = x[best];
    std::printf("  x=%+.4f got=%+.6f ref=%+.6f\n", xi, y[best],
                xi * 0.5 * (1 + std::erf(xi / std::sqrt(2.0))));
  }
  std::printf("ONEDNN_GELU %s fwd_max_rel_err=%.3e bwd_max_rel_err=%.3e\n",
              (fwd > 1e-4 || bwd > 1e-4) ? "BAD" : "ok", fwd, bwd);
  return 0;
}
