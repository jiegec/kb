// probe_gb300_tcgen05_all.cu — 直接打 tcgen05.mma 指令，测 GB300 上每种 kind 的每周期吞吐。
//
// 覆盖 cuBLAS 测不到的：FP6(E2M3/E3M2)、FP4(E2M1)、MXFP8、MXFP6、MXFP4、NVFP4，
// 以及作为交叉验证的 TF32 / FP16 / BF16。
//
// 依赖 MMA-Sim 的 tcgen05 描述符/打包代码（已验证过的实现）：
//   git clone --depth 1 https://github.com/microsoft/MMA-Sim ~/MMA-Sim
//   nvcc -O3 -arch=sm_103a -I ~/MMA-Sim/src/mmasim_kernels/mmasim_kernels/nv_ptx/kernels \
//        -o probe_tc scripts/probe_gb300_tcgen05_all.cu
//   sudo nvidia-smi -lgc 2000,2000
//   ./probe_tc 2000 10000        # 参数：锁定频率 MHz，每条 MMA 的重复次数
//
// 输出：每条 kind 的 TFLOPS 以及折算的每 TC 每周期 FLOP。

#include "tcgen05mma.h"

#include <cuda_runtime.h>
#include <cstdio>
#include <cstdlib>
#include <vector>

#define CK(x)                                                                \
  do {                                                                       \
    cudaError_t e_ = (x);                                                    \
    if (e_ != cudaSuccess) {                                                 \
      printf("CUDA error %s (line %d)\n", cudaGetErrorString(e_), __LINE__); \
      exit(1);                                                               \
    }                                                                        \
  } while (0)

static int g_sm = 0, g_tc = 0;
static double g_clk = 2.0e9;
static int g_iters = 10000;

constexpr int kind_K(TCGen05Kind k) {
  switch (k) {
    case TCGen05Kind::tf32: return 8;
    case TCGen05Kind::f16: return 16;
    case TCGen05Kind::f8f6f4: return 32;
    case TCGen05Kind::mxf8f6f4: return 32;
    case TCGen05Kind::mxf4: return 64;
    case TCGen05Kind::mxf4nvf4: return 64;
  }
  return 0;
}

// ---------------- 非 block-scale ----------------
template <TCGen05Kind Kind, TCGen05Type AType, TCGen05Type BType, typename D>
__global__ void bench_ns(D *d, const void *a, const void *b, uint32_t M, uint32_t N,
                         int iters) {
  const uint32_t tid = threadIdx.x;
  const uint32_t cols = tcgen05_tmem_columns(N);
  __shared__ __align__(16) uint8_t a_smem[128 * 32], b_smem[256 * 32];
  __shared__ uint32_t d_tmem_addr;
  __shared__ uint64_t mma_barrier;

  tcgen05_init_barrier(mma_barrier);
  tcgen05_pack_operand<Kind, AType>(a_smem, a, M, tid);
  tcgen05_pack_operand<Kind, BType>(b_smem, b, N, tid);
  const uint64_t a_desc = tcgen05_smem_desc(a_smem);
  const uint64_t b_desc = tcgen05_smem_desc(b_smem);
  tcgen05_alloc_tmem(d_tmem_addr, cols);
  asm volatile("fence.proxy.async.shared::cta;" ::: "memory");
  __syncthreads();

  tcgen05_transfer_d<D, false>(d, d_tmem_addr, M, N, tid);  // 清零 C 初始值
  asm volatile("tcgen05.fence::before_thread_sync;" ::: "memory");
  __syncthreads();
  asm volatile("tcgen05.fence::after_thread_sync;" ::: "memory");

  constexpr uint32_t d_code = (sizeof(D) == 2) ? 0 : 1;
  const uint32_t i_desc = (N >> 3 << 17) | (M >> 4 << 24) | (d_code << 4) |
                          (tcgen05_type_code<Kind, AType>() << 7) |
                          (tcgen05_type_code<Kind, BType>() << 10);

  for (int i = 0; i < iters; ++i)
    tcgen05_mma<Kind>(d_tmem_addr, a_desc, b_desc, i_desc);

  tcgen05_commit_and_wait(mma_barrier);
  asm volatile("tcgen05.fence::after_thread_sync;" ::: "memory");
  tcgen05_transfer_d<D, true>(d, d_tmem_addr, M, N, tid);  // 写回，防止被优化掉
  asm volatile("tcgen05.fence::before_thread_sync;" ::: "memory");
  __syncthreads();
  tcgen05_dealloc_tmem(d_tmem_addr, cols);
  tcgen05_relinquish_tmem();
}

template <TCGen05Kind Kind, TCGen05Type AType, TCGen05Type BType, typename D>
static void run_ns(const char *name, uint32_t M, uint32_t N,
                   const char *daname) {
  const int grid = g_sm;
  void *a, *b;
  D *d;
  CK(cudaMalloc(&a, 32768));
  CK(cudaMalloc(&b, 65536));
  CK(cudaMalloc(&d, (size_t)M * N * sizeof(D)));
  CK(cudaMemset(a, 0, 32768));
  CK(cudaMemset(b, 0, 65536));
  CK(cudaMemset(d, 0, (size_t)M * N * sizeof(D)));

  // 用动态 smem 占位，强制每 SM 只跑 1 个 CTA：避免多个 CTA 争 TMEM 和 alloc permit
  const int dyn = 131072;
  cudaFuncSetAttribute((const void *)bench_ns<Kind, AType, BType, D>,
                       cudaFuncAttributeMaxDynamicSharedMemorySize, dyn);
  bench_ns<Kind, AType, BType, D><<<grid, 128, dyn>>>(d, a, b, M, N, g_iters);  // warmup
  cudaEvent_t s, e;
  CK(cudaEventCreate(&s));
  CK(cudaEventCreate(&e));
  CK(cudaEventRecord(s));
  bench_ns<Kind, AType, BType, D><<<grid, 128, dyn>>>(d, a, b, M, N, g_iters);
  CK(cudaEventRecord(e));
  CK(cudaEventSynchronize(e));
  float ms = 0;
  CK(cudaEventElapsedTime(&ms, s, e));
  cudaError_t err = cudaGetLastError();
  if (err != cudaSuccess) {
    printf("%-34s : 启动失败 %s\n", name, cudaGetErrorString(err));
  } else {
    double flops = 2.0 * grid * (double)g_iters * M * N * kind_K(Kind);
    double tf = flops / (ms * 1e-3) / 1e12;
    printf("%-34s : %8.1f TFLOPS → %7.1f /TC/cycle  (D=%s, %.2f ms)\n", name, tf,
           tf * 1e12 / (g_tc * g_clk), daname, ms);
  }
  cudaFree(a);
  cudaFree(b);
  cudaFree(d);
  cudaDeviceSynchronize();
}

// ---------------- block-scale ----------------
template <TCGen05Kind Kind, int BlockSize, TCGen05ScaleType SType,
          TCGen05Type AType, TCGen05Type BType>
__global__ void bench_bs(uint32_t *d, const void *a, const void *b, const uint8_t *sfa,
                         const uint8_t *sfb, uint32_t M, uint32_t N, int iters) {
  constexpr int scale_vectors = (Kind == TCGen05Kind::mxf8f6f4) ? 1 : 64 / BlockSize;
  constexpr uint32_t scale_code = (SType == TCGen05ScaleType::ue8m0) ? 1 : 0;
  const uint32_t tid = threadIdx.x;
  const uint32_t cols = tcgen05_tmem_columns(N);
  __shared__ __align__(16) uint8_t a_smem[128 * 32], b_smem[256 * 32];
  __shared__ uint32_t d_tmem_addr, sfa_tmem_addr, sfb_tmem_addr;
  __shared__ uint64_t mma_barrier;

  tcgen05_init_barrier(mma_barrier);
  tcgen05_pack_operand<Kind, AType>(a_smem, a, M, tid);
  tcgen05_pack_operand<Kind, BType>(b_smem, b, N, tid);
  const uint64_t a_desc = tcgen05_smem_desc(a_smem);
  const uint64_t b_desc = tcgen05_smem_desc(b_smem);
  tcgen05_alloc_tmem(d_tmem_addr, cols);
  tcgen05_alloc_tmem(sfa_tmem_addr, 32);
  tcgen05_alloc_tmem(sfb_tmem_addr, 32);
  asm volatile("fence.proxy.async.shared::cta;" ::: "memory");
  __syncthreads();

  tcgen05_transfer_d<uint32_t, false>(d, d_tmem_addr, M, N, tid);
  tcgen05_store_scales<scale_vectors>(sfa_tmem_addr, sfa, M, tid);
  tcgen05_store_scales<scale_vectors>(sfb_tmem_addr, sfb, N, tid);
  asm volatile("tcgen05.fence::before_thread_sync;" ::: "memory");
  __syncthreads();
  asm volatile("tcgen05.fence::after_thread_sync;" ::: "memory");

  const uint32_t i_desc = (N >> 3 << 17) | (M >> 4 << 24) | (scale_code << 23) |
                          (tcgen05_type_code<Kind, AType>() << 7) |
                          (tcgen05_type_code<Kind, BType>() << 10);

  for (int i = 0; i < iters; ++i)
    tcgen05_mma_block_scale<Kind, BlockSize>(d_tmem_addr, a_desc, b_desc, i_desc,
                                             sfa_tmem_addr, sfb_tmem_addr);

  tcgen05_commit_and_wait(mma_barrier);
  asm volatile("tcgen05.fence::after_thread_sync;" ::: "memory");
  tcgen05_transfer_d<uint32_t, true>(d, d_tmem_addr, M, N, tid);
  asm volatile("tcgen05.fence::before_thread_sync;" ::: "memory");
  __syncthreads();
  tcgen05_dealloc_tmem(d_tmem_addr, cols);
  tcgen05_dealloc_tmem(sfa_tmem_addr, 32);
  tcgen05_dealloc_tmem(sfb_tmem_addr, 32);
  tcgen05_relinquish_tmem();
}

template <TCGen05Kind Kind, int BlockSize, TCGen05ScaleType SType,
          TCGen05Type AType, TCGen05Type BType>
static void run_bs(const char *name, uint32_t M, uint32_t N) {
  const int grid = g_sm;
  void *a, *b;
  uint8_t *sfa, *sfb;
  uint32_t *d;
  CK(cudaMalloc(&a, 32768));
  CK(cudaMalloc(&b, 65536));
  CK(cudaMalloc(&sfa, 4096));
  CK(cudaMalloc(&sfb, 4096));
  CK(cudaMalloc(&d, (size_t)M * N * 4));
  CK(cudaMemset(a, 0, 32768));
  CK(cudaMemset(b, 0, 65536));
  CK(cudaMemset(sfa, 0, 4096));
  CK(cudaMemset(sfb, 0, 4096));
  CK(cudaMemset(d, 0, (size_t)M * N * 4));

  const int dyn = 131072;
  cudaFuncSetAttribute((const void *)bench_bs<Kind, BlockSize, SType, AType, BType>,
                       cudaFuncAttributeMaxDynamicSharedMemorySize, dyn);
  bench_bs<Kind, BlockSize, SType, AType, BType>
      <<<grid, 128, dyn>>>(d, a, b, sfa, sfb, M, N, g_iters);
  cudaEvent_t s, e;
  CK(cudaEventCreate(&s));
  CK(cudaEventCreate(&e));
  CK(cudaEventRecord(s));
  bench_bs<Kind, BlockSize, SType, AType, BType>
      <<<grid, 128, dyn>>>(d, a, b, sfa, sfb, M, N, g_iters);
  CK(cudaEventRecord(e));
  CK(cudaEventSynchronize(e));
  float ms = 0;
  CK(cudaEventElapsedTime(&ms, s, e));
  cudaError_t err = cudaGetLastError();
  if (err != cudaSuccess) {
    printf("%-34s : 启动失败 %s\n", name, cudaGetErrorString(err));
  } else {
    double flops = 2.0 * grid * (double)g_iters * M * N * kind_K(Kind);
    double tf = flops / (ms * 1e-3) / 1e12;
    printf("%-34s : %8.1f TFLOPS → %7.1f /TC/cycle  (%.2f ms)\n", name, tf,
           tf * 1e12 / (g_tc * g_clk), ms);
  }
  cudaFree(a);
  cudaFree(b);
  cudaFree(sfa);
  cudaFree(sfb);
  cudaFree(d);
  cudaDeviceSynchronize();
}

int main(int argc, char **argv) {
  const double clk_mhz = argc > 1 ? atof(argv[1]) : 2000.0;
  if (argc > 2) g_iters = atoi(argv[2]);

  int dev = 0;
  CK(cudaSetDevice(dev));
  // 先强制建一次 context，把"设备忙/不可用"之类的环境问题暴露在跑 benchmark 之前
  {
    cudaError_t e0 = cudaFree(0);
    if (e0 != cudaSuccess) {
      printf("CUDA context 初始化失败: %s\n", cudaGetErrorString(e0));
      printf("（多半是设备处于 Exclusive Process 模式且已被占用，或 MIG/vGPU 限制）\n");
      return 1;
    }
    size_t fr = 0, tot = 0;
    cudaMemGetInfo(&fr, &tot);
    printf("显存: 空闲 %.1f GB / 总 %.1f GB\n", fr / 1073741824.0,
           tot / 1073741824.0);
  }
  cudaDeviceProp prop{};
  CK(cudaGetDeviceProperties(&prop, dev));
  g_sm = prop.multiProcessorCount;
  g_tc = g_sm * 4;
  g_clk = clk_mhz * 1e6;

  const uint32_t M = 128, N = 256;  // tcgen05 单 CTA 最大 tile
  printf("device : %s  CC %d.%d  SMs %d  TC %d  clock %.0f MHz  iters %d  M%u N%u\n\n",
         prop.name, prop.major, prop.minor, g_sm, g_tc, clk_mhz, g_iters, M, N);

  using K = TCGen05Kind;
  using T = TCGen05Type;
  using S = TCGen05ScaleType;

  printf("--- 非 block-scale ---\n");
  run_ns<K::tf32, T::tf32, T::tf32, uint32_t>("TF32 -> FP32", M, N, "f32");
  run_ns<K::f16, T::f16, T::f16, uint32_t>("FP16 -> FP32", M, N, "f32");
  run_ns<K::f16, T::f16, T::f16, uint16_t>("FP16 -> FP16", M, N, "f16");
  run_ns<K::f16, T::bf16, T::bf16, uint32_t>("BF16 -> FP32", M, N, "f32");
  run_ns<K::f8f6f4, T::e4m3, T::e4m3, uint32_t>("FP8 E4M3 -> FP32", M, N, "f32");
  run_ns<K::f8f6f4, T::e4m3, T::e4m3, uint16_t>("FP8 E4M3 -> FP16", M, N, "f16");
  run_ns<K::f8f6f4, T::e5m2, T::e5m2, uint32_t>("FP8 E5M2 -> FP32", M, N, "f32");
  run_ns<K::f8f6f4, T::e2m3, T::e2m3, uint32_t>("FP6 E2M3 -> FP32", M, N, "f32");
  run_ns<K::f8f6f4, T::e2m3, T::e2m3, uint16_t>("FP6 E2M3 -> FP16", M, N, "f16");
  run_ns<K::f8f6f4, T::e3m2, T::e3m2, uint32_t>("FP6 E3M2 -> FP32", M, N, "f32");
  run_ns<K::f8f6f4, T::e2m1, T::e2m1, uint32_t>("FP4 E2M1 -> FP32", M, N, "f32");
  run_ns<K::f8f6f4, T::e2m1, T::e2m1, uint16_t>("FP4 E2M1 -> FP16", M, N, "f16");

  printf("\n--- block-scale ---\n");
  run_bs<K::mxf8f6f4, 32, S::ue8m0, T::e4m3, T::e4m3>("MXFP8 E4M3 -> FP32", M, N);
  run_bs<K::mxf8f6f4, 32, S::ue8m0, T::e2m3, T::e2m3>("MXFP6 E2M3 -> FP32", M, N);
  run_bs<K::mxf8f6f4, 32, S::ue8m0, T::e3m2, T::e3m2>("MXFP6 E3M2 -> FP32", M, N);
  run_bs<K::mxf4, 32, S::ue8m0, T::e2m1, T::e2m1>("MXFP4 (block32) -> FP32", M, N);
  run_bs<K::mxf4nvf4, 32, S::ue8m0, T::e2m1, T::e2m1>("NVFP4 (block32) -> FP32", M, N);
  run_bs<K::mxf4nvf4, 16, S::ue4m3, T::e2m1, T::e2m1>("NVFP4 (block16) -> FP32", M, N);

  printf("\n注：INT8/INT4 没有 tcgen05 路径（sm_103 上 .kind::i8 被 ptxas 拒绝），\n");
  printf("    它们的实测请用 probe_gb300_cublas_all.cu（cuBLAS COMPUTE_32I）。\n");
  return 0;
}
