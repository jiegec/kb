// probe_gb300_verify_all.cu — 在一台 GB300 上把 gpgpu.md 里 GB110 的每一格都实测一遍。
//
// 三部分：
//   1) cuBLAS GEMM：TF32 / FP16→FP32 / FP16→FP16 / BF16→FP32 / INT8 / FP64
//   2) tcgen05.mma 指令级：FP8 / FP6 / FP4 / MXFP8 / MXFP6 / MXFP4 / NVFP4（含 K=96）
//   3) 汇总判定：实测每 TC 每周期 vs 文档值，打印百分比与 PASS/FAIL
//
// 依赖 MMA-Sim 的 tcgen05 描述符代码：
//   git clone --depth 1 https://github.com/microsoft/MMA-Sim ~/MMA-Sim
//
// 编译（必须 sm_103a，且不要同时给 -arch）：
//   nvcc -O3 -std=c++17 -gencode arch=compute_103a,code=sm_103a \
//        -I ~/MMA-Sim/src/mmasim_kernels/mmasim_kernels/nv_ptx/kernels \
//        -o probe_verify scripts/probe_gb300_verify_all.cu -lcublas -lstdc++
//
// 运行（参数 = 锁定频率 MHz；先 sudo nvidia-smi -lgc 2000,2000）：
//   ./probe_verify 2070

#include <cublas_v2.h>
#include <cuda_runtime.h>
#include <cuda_fp16.h>
#include <cuda_bf16.h>

#include "tcgen05mma.h"

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <vector>
#include <cstring>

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
static int g_iters = 20000;

// 主机侧复制 tcgen05_tmem_columns 的逻辑（那个函数是 __device__ 的）
__host__ __device__ static uint32_t host_tmem_columns(uint32_t n) {
  uint32_t cols = 32;
  while (cols < n) cols *= 2;
  return cols;
}

// ---------------- 结果汇总 ----------------
struct Row {
  char name[48];
  double measured;   // 每 TC 每周期
  double expected;   // 文档值
  int probe;         // 1 = tcgen05 指令级（绝对效率受限，只看比值）
};
static std::vector<Row> g_rows;

static void record(const char *name, double per_tc, double expected, int probe = 0) {
  Row r{};
  snprintf(r.name, sizeof(r.name), "%s", name);
  r.measured = per_tc;
  r.expected = expected;
  r.probe = probe;
  g_rows.push_back(r);
  printf("  %-30s : %8.1f /TC/cycle   (文档 %7.0f, %5.1f%%)\n", name, per_tc,
         expected, 100.0 * per_tc / expected);
}

// ================= 第 1 部分：cuBLAS =================
static void bench_cublas_gemm(cublasHandle_t h, const char *name, int N,
                              cudaDataType_t ab, cudaDataType_t c,
                              cublasComputeType_t comp, cublasMath_t math,
                              double expected, int reps = 10) {
  const size_t n2 = (size_t)N * N;
  size_t ab_sz = (ab == CUDA_R_8I || ab == CUDA_R_8F_E4M3 || ab == CUDA_R_8F_E5M2) ? 1
                 : (ab == CUDA_R_32F ? 4 : 2);
  size_t c_sz = (c == CUDA_R_32F || c == CUDA_R_32I) ? 4
                : (c == CUDA_R_16F || c == CUDA_R_16BF) ? 2 : 4;

  void *A, *B, *C;
  CK(cudaMalloc(&A, n2 * ab_sz));
  CK(cudaMalloc(&B, n2 * ab_sz));
  CK(cudaMalloc(&C, n2 * c_sz));
  CK(cudaMemset(A, 0, n2 * ab_sz));
  CK(cudaMemset(B, 0, n2 * ab_sz));
  CK(cudaMemset(C, 0, n2 * c_sz));
  if (cublasSetMathMode(h, math) != CUBLAS_STATUS_SUCCESS)
    printf("  (cublasSetMathMode failed)\n");

  cudaEvent_t s, e;
  CK(cudaEventCreate(&s));
  CK(cudaEventCreate(&e));
  std::vector<float> ms_list;
  int fail = 0;
  for (int r = 0; r < reps + 2; ++r) {
    cublasStatus_t st;
    cudaEventRecord(s);
    if (comp == CUBLAS_COMPUTE_16F) {
      __half al = __float2half(1.f), be = __float2half(0.f);
      st = cublasGemmEx(h, CUBLAS_OP_N, CUBLAS_OP_N, N, N, N, &al, A, ab, N, B, ab,
                        N, &be, C, c, N, comp, CUBLAS_GEMM_DEFAULT);
    } else if (comp == CUBLAS_COMPUTE_32I) {
      int32_t al = 1, be = 0;
      st = cublasGemmEx(h, CUBLAS_OP_N, CUBLAS_OP_N, N, N, N, &al, A, ab, N, B, ab,
                        N, &be, C, c, N, comp, CUBLAS_GEMM_DEFAULT);
    } else {
      float al = 1.f, be = 0.f;
      st = cublasGemmEx(h, CUBLAS_OP_N, CUBLAS_OP_N, N, N, N, &al, A, ab, N, B, ab,
                        N, &be, C, c, N, comp, CUBLAS_GEMM_DEFAULT);
    }
    cudaEventRecord(e);
    cudaEventSynchronize(e);
    if (st != CUBLAS_STATUS_SUCCESS) {
      fail = (int)st;
      break;
    }
    float ms = 0;
    cudaEventElapsedTime(&ms, s, e);
    if (r >= 2) ms_list.push_back(ms);
  }
  CK(cudaEventDestroy(s));
  CK(cudaEventDestroy(e));
  cudaFree(A);
  cudaFree(B);
  cudaFree(C);

  if (fail) {
    printf("  %-30s : 不可用 (cublasStatus=%d)\n", name, fail);
    return;
  }
  std::sort(ms_list.begin(), ms_list.end());
  double tf = 2.0 * N * N * (double)N / (ms_list.front() * 1e-3) / 1e12;
  record(name, tf * 1e12 / (g_tc * g_clk), expected);
}

// ================= 第 2 部分：tcgen05 =================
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

// 双累加器乒乓：两条 MMA 之间没有 D 依赖，流水线才能填满
template <TCGen05Kind Kind, TCGen05Type AType, TCGen05Type BType, typename D>
__global__ void bench_ns(D *d, const void *a, const void *b, uint32_t M, uint32_t N,
                         int iters, int nacc) {
  const uint32_t tid = threadIdx.x;
  const uint32_t cols = host_tmem_columns(N);
  __shared__ __align__(16) uint8_t a_smem[128 * 32], b_smem[256 * 32];
  __shared__ uint32_t d_tmem_addr;
  __shared__ uint64_t mma_barrier;

  tcgen05_init_barrier(mma_barrier);
  tcgen05_pack_operand<Kind, AType>(a_smem, a, M, tid);
  tcgen05_pack_operand<Kind, BType>(b_smem, b, N, tid);
  const uint64_t a_desc = tcgen05_smem_desc(a_smem);
  const uint64_t b_desc = tcgen05_smem_desc(b_smem);
  tcgen05_alloc_tmem(d_tmem_addr, cols * nacc);
  asm volatile("fence.proxy.async.shared::cta;" ::: "memory");
  __syncthreads();

  tcgen05_transfer_d<D, false>(d, d_tmem_addr, M, N, tid);
  asm volatile("tcgen05.fence::before_thread_sync;" ::: "memory");
  __syncthreads();
  asm volatile("tcgen05.fence::after_thread_sync;" ::: "memory");

  constexpr uint32_t d_code = (sizeof(D) == 2) ? 0 : 1;
  const uint32_t i_desc = (N >> 3 << 17) | (M >> 4 << 24) | (d_code << 4) |
                          (tcgen05_type_code<Kind, AType>() << 7) |
                          (tcgen05_type_code<Kind, BType>() << 10);

  for (int i = 0; i < iters; ++i)
    tcgen05_mma<Kind>(d_tmem_addr + (i % nacc) * cols, a_desc, b_desc, i_desc);

  tcgen05_commit_and_wait(mma_barrier);
  asm volatile("tcgen05.fence::after_thread_sync;" ::: "memory");
  tcgen05_transfer_d<D, true>(d, d_tmem_addr, M, N, tid);
  asm volatile("tcgen05.fence::before_thread_sync;" ::: "memory");
  __syncthreads();
  tcgen05_dealloc_tmem(d_tmem_addr, cols * nacc);
  tcgen05_relinquish_tmem();
}

template <TCGen05Kind Kind, TCGen05Type AType, TCGen05Type BType, typename D>
static void run_ns(const char *name, double expected, uint32_t M, uint32_t N) {
  void *a, *b;
  D *d;
  CK(cudaMalloc(&a, 32768));
  CK(cudaMalloc(&b, 65536));
  CK(cudaMalloc(&d, (size_t)M * N * sizeof(D)));
  CK(cudaMemset(a, 0, 32768));
  CK(cudaMemset(b, 0, 65536));
  CK(cudaMemset(d, 0, (size_t)M * N * sizeof(D)));

  const int dyn = 131072;  // 强制 1 CTA/SM，避免争 TMEM
  // TMEM 每 CTA 512 列：cols = tmem 列数，nacc 取能放下的最多累加器（打断 D 依赖链）
  const uint32_t cols = host_tmem_columns(N);
  int nacc = 1;  // 实测 nacc>1 反而更慢（且会占满 TMEM），回到单累加器
  cudaFuncSetAttribute((const void *)bench_ns<Kind, AType, BType, D>,
                       cudaFuncAttributeMaxDynamicSharedMemorySize, dyn);
  bench_ns<Kind, AType, BType, D><<<g_sm, 128, dyn>>>(d, a, b, M, N, 1000, nacc);  // warmup
  cudaEvent_t s, e;
  CK(cudaEventCreate(&s));
  CK(cudaEventCreate(&e));
  CK(cudaEventRecord(s));
  bench_ns<Kind, AType, BType, D><<<g_sm, 128, dyn>>>(d, a, b, M, N, g_iters, nacc);
  CK(cudaEventRecord(e));
  CK(cudaEventSynchronize(e));
  float ms = 0;
  CK(cudaEventElapsedTime(&ms, s, e));
  cudaError_t err = cudaGetLastError();
  if (err != cudaSuccess) {
    printf("  %-30s : 启动失败 %s\n", name, cudaGetErrorString(err));
  } else {
    double flops = 2.0 * g_sm * (double)g_iters * M * N * kind_K(Kind);
    double per_tc = flops / (ms * 1e-3) / (g_tc * g_clk);
    printf("  [nacc=%d N=%u] ", nacc, N);
    record(name, per_tc, expected, 1);
  }
  cudaFree(a);
  cudaFree(b);
  cudaFree(d);
  cudaDeviceSynchronize();
}

// block-scale，支持 K=64 / K=96（bit 31 = 1 表示 K=96，sm_103a 可用）
template <TCGen05Kind Kind, int BlockSize, TCGen05ScaleType SType,
          TCGen05Type AType, TCGen05Type BType>
__global__ void bench_bs(uint32_t *d, const void *a, const void *b, const uint8_t *sfa,
                         const uint8_t *sfb, uint32_t M, uint32_t N, int iters,
                         int k_sel, int nacc) {
  constexpr int scale_vectors = (Kind == TCGen05Kind::mxf8f6f4) ? 1 : 64 / BlockSize;
  constexpr uint32_t scale_code = (SType == TCGen05ScaleType::ue8m0) ? 1 : 0;
  const uint32_t tid = threadIdx.x;
  const uint32_t cols = host_tmem_columns(N);
  __shared__ __align__(16) uint8_t a_smem[128 * 32], b_smem[256 * 32];
  __shared__ uint32_t d_tmem_addr, sfa_tmem_addr, sfb_tmem_addr;
  __shared__ uint64_t mma_barrier;

  tcgen05_init_barrier(mma_barrier);
  tcgen05_pack_operand<Kind, AType>(a_smem, a, M, tid);
  tcgen05_pack_operand<Kind, BType>(b_smem, b, N, tid);
  const uint64_t a_desc = tcgen05_smem_desc(a_smem);
  const uint64_t b_desc = tcgen05_smem_desc(b_smem);
  tcgen05_alloc_tmem(d_tmem_addr, cols * nacc);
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

  uint32_t i_desc = (N >> 3 << 17) | (M >> 4 << 24) | (scale_code << 23) |
                    (tcgen05_type_code<Kind, AType>() << 7) |
                    (tcgen05_type_code<Kind, BType>() << 10);
  if (k_sel) i_desc |= (1u << 31);  // K=96（mxf4/mxf4nvf4）

  for (int i = 0; i < iters; ++i)
    tcgen05_mma_block_scale<Kind, BlockSize>(
        d_tmem_addr + (i % nacc) * cols, a_desc, b_desc, i_desc, sfa_tmem_addr,
        sfb_tmem_addr);

  tcgen05_commit_and_wait(mma_barrier);
  asm volatile("tcgen05.fence::after_thread_sync;" ::: "memory");
  tcgen05_transfer_d<uint32_t, true>(d, d_tmem_addr, M, N, tid);
  asm volatile("tcgen05.fence::before_thread_sync;" ::: "memory");
  __syncthreads();
  tcgen05_dealloc_tmem(d_tmem_addr, cols * nacc);
  tcgen05_dealloc_tmem(sfa_tmem_addr, 32);
  tcgen05_dealloc_tmem(sfb_tmem_addr, 32);
  tcgen05_relinquish_tmem();
}

template <TCGen05Kind Kind, int BlockSize, TCGen05ScaleType SType,
          TCGen05Type AType, TCGen05Type BType>
static void run_bs(const char *name, double expected, int k_sel, uint32_t M,
                   uint32_t N) {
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
  const uint32_t cols = host_tmem_columns(N);
  int nacc = 1;  // 同非 block-scale：单累加器，N=256 时 256+64=320 列
  cudaFuncSetAttribute((const void *)bench_bs<Kind, BlockSize, SType, AType, BType>,
                       cudaFuncAttributeMaxDynamicSharedMemorySize, dyn);
  bench_bs<Kind, BlockSize, SType, AType, BType>
      <<<g_sm, 128, dyn>>>(d, a, b, sfa, sfb, M, N, 1000, k_sel, nacc);
  cudaEvent_t s, e;
  CK(cudaEventCreate(&s));
  CK(cudaEventCreate(&e));
  CK(cudaEventRecord(s));
  bench_bs<Kind, BlockSize, SType, AType, BType>
      <<<g_sm, 128, dyn>>>(d, a, b, sfa, sfb, M, N, g_iters, k_sel, nacc);
  CK(cudaEventRecord(e));
  CK(cudaEventSynchronize(e));
  float ms = 0;
  CK(cudaEventElapsedTime(&ms, s, e));
  cudaError_t err = cudaGetLastError();
  if (err != cudaSuccess) {
    printf("  %-30s : 启动失败 %s\n", name, cudaGetErrorString(err));
  } else {
    int K = k_sel ? 96 : kind_K(Kind);
    double flops = 2.0 * g_sm * (double)g_iters * M * N * K;
    double per_tc = flops / (ms * 1e-3) / (g_tc * g_clk);
    printf("  [nacc=%d N=%u] ", nacc, N);
    record(name, per_tc, expected, 1);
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
  {
    cudaError_t e0 = cudaFree(0);
    if (e0 != cudaSuccess) {
      printf("CUDA context 初始化失败: %s\n", cudaGetErrorString(e0));
      return 1;
    }
    size_t fr = 0, tot = 0;
    cudaMemGetInfo(&fr, &tot);
    printf("显存: 空闲 %.1f / 总 %.1f GB\n", fr / 1073741824.0, tot / 1073741824.0);
  }
  cudaDeviceProp prop{};
  CK(cudaGetDeviceProperties(&prop, dev));
  g_sm = prop.multiProcessorCount;
  g_tc = g_sm * 4;
  g_clk = clk_mhz * 1e6;
  printf("device : %s  CC %d.%d  SMs %d  TC %d  clock %.0f MHz  iters %d\n\n",
         prop.name, prop.major, prop.minor, g_sm, g_tc, clk_mhz, g_iters);

  using K = TCGen05Kind;
  using T = TCGen05Type;
  using S = TCGen05ScaleType;
  const uint32_t M = 128, N = 256;   // 非 block-scale：512 列刚好放 2 个累加器
  const uint32_t NB = 256;          // block-scale：256 + 32 + 32 = 320 列，已验证

  printf("--- cuBLAS GEMM（N=8192/4096） ---\n");
  cublasHandle_t ch;
  if (cublasCreate(&ch) != CUBLAS_STATUS_SUCCESS) {
    printf("cublasCreate 失败\n");
    return 1;
  }
  bench_cublas_gemm(ch, "TF32 -> FP32", 8192, CUDA_R_32F, CUDA_R_32F,
                    CUBLAS_COMPUTE_32F, CUBLAS_TF32_TENSOR_OP_MATH, 1024);
  bench_cublas_gemm(ch, "FP16 -> FP32", 8192, CUDA_R_16F, CUDA_R_32F,
                    CUBLAS_COMPUTE_32F, CUBLAS_DEFAULT_MATH, 2048);
  bench_cublas_gemm(ch, "FP16 -> FP16", 8192, CUDA_R_16F, CUDA_R_16F,
                    CUBLAS_COMPUTE_16F, CUBLAS_DEFAULT_MATH, 2048);
  bench_cublas_gemm(ch, "BF16 -> FP32", 8192, CUDA_R_16BF, CUDA_R_32F,
                    CUBLAS_COMPUTE_32F, CUBLAS_DEFAULT_MATH, 2048);
  bench_cublas_gemm(ch, "INT8 -> INT32", 8192, CUDA_R_8I, CUDA_R_32I,
                    CUBLAS_COMPUTE_32I, CUBLAS_DEFAULT_MATH, 128);
  cublasDestroy(ch);
  {
    // FP64 单独跑，尺寸小一些
    const int N64 = 4096;
    double *A, *B, *C;
    size_t n2 = (size_t)N64 * N64;
    CK(cudaMalloc(&A, n2 * 8));
    CK(cudaMalloc(&B, n2 * 8));
    CK(cudaMalloc(&C, n2 * 8));
    CK(cudaMemset(A, 0, n2 * 8));
    CK(cudaMemset(B, 0, n2 * 8));
    cublasHandle_t h2;
    cublasCreate(&h2);
    double al = 1.0, be = 0.0;
    cudaEvent_t s, e;
    CK(cudaEventCreate(&s));
    CK(cudaEventCreate(&e));
    std::vector<float> ms_list;
    for (int r = 0; r < 5; ++r) {
      cudaEventRecord(s);
      cublasDgemm(h2, CUBLAS_OP_N, CUBLAS_OP_N, N64, N64, N64, &al, A, N64, B, N64,
                  &be, C, N64);
      cudaEventRecord(e);
      cudaEventSynchronize(e);
      float ms = 0;
      cudaEventElapsedTime(&ms, s, e);
      if (r >= 2) ms_list.push_back(ms);
    }
    std::sort(ms_list.begin(), ms_list.end());
    double tf = 2.0 * N64 * N64 * (double)N64 / (ms_list.front() * 1e-3) / 1e12;
    record("FP64 -> FP64", tf * 1e12 / (g_tc * g_clk), 1);
    cublasDestroy(h2);
    cudaFree(A);
    cudaFree(B);
    cudaFree(C);
  }

  printf("\n--- tcgen05.mma 指令级（m128n256，双累加器） ---\n");
  run_ns<K::tf32, T::tf32, T::tf32, uint32_t>("TF32 -> FP32 (tcgen05)", 1024, M, N);
  run_ns<K::f16, T::f16, T::f16, uint32_t>("FP16 -> FP32 (tcgen05)", 2048, M, N);
  run_ns<K::f16, T::f16, T::f16, uint16_t>("FP16 -> FP16 (tcgen05)", 2048, M, N);
  run_ns<K::f16, T::bf16, T::bf16, uint32_t>("BF16 -> FP32 (tcgen05)", 2048, M, N);
  run_ns<K::f8f6f4, T::e4m3, T::e4m3, uint32_t>("FP8 E4M3 -> FP32", 4096, M, N);
  run_ns<K::f8f6f4, T::e4m3, T::e4m3, uint16_t>("FP8 E4M3 -> FP16", 4096, M, N);
  run_ns<K::f8f6f4, T::e5m2, T::e5m2, uint32_t>("FP8 E5M2 -> FP32", 4096, M, N);
  run_ns<K::f8f6f4, T::e2m3, T::e2m3, uint32_t>("FP6 E2M3 -> FP32", 4096, M, N);
  run_ns<K::f8f6f4, T::e2m3, T::e2m3, uint16_t>("FP6 E2M3 -> FP16", 4096, M, N);
  run_ns<K::f8f6f4, T::e3m2, T::e3m2, uint32_t>("FP6 E3M2 -> FP32", 4096, M, N);
  run_ns<K::f8f6f4, T::e2m1, T::e2m1, uint32_t>("FP4 E2M1 -> FP32", 4096, M, N);
  run_ns<K::f8f6f4, T::e2m1, T::e2m1, uint16_t>("FP4 E2M1 -> FP16", 4096, M, N);

  printf("\n--- tcgen05 block-scale ---\n");
  run_bs<K::mxf8f6f4, 32, S::ue8m0, T::e4m3, T::e4m3>("MXFP8 E4M3 -> FP32", 4096, 0, M, NB);
  run_bs<K::mxf8f6f4, 32, S::ue8m0, T::e2m3, T::e2m3>("MXFP6 E2M3 -> FP32", 4096, 0, M, NB);
  run_bs<K::mxf8f6f4, 32, S::ue8m0, T::e3m2, T::e3m2>("MXFP6 E3M2 -> FP32", 4096, 0, M, NB);
  run_bs<K::mxf4, 32, S::ue8m0, T::e2m1, T::e2m1>("MXFP4 K=64 -> FP32", 8192, 0, M, NB);
  const bool test_k96 = (argc > 3);
  if (test_k96) {
    printf("  （K=96 已开启；若 illegal instruction 就说明 sm_103a 上 K=96 不可用）\n");
    run_bs<K::mxf4, 32, S::ue8m0, T::e2m1, T::e2m1>("MXFP4 K=96 -> FP32", 12288, 1, M, NB);
  }
  run_bs<K::mxf4nvf4, 16, S::ue4m3, T::e2m1, T::e2m1>("NVFP4 K=64 -> FP32", 8192, 0, M, NB);
  if (test_k96)
    run_bs<K::mxf4nvf4, 16, S::ue4m3, T::e2m1, T::e2m1>("NVFP4 K=96 -> FP32", 12288, 1, M, NB);

  // ---------- 判定 ----------
  // tcgen05 指令级探针喂不满（实测约 57%%），所以先求它自己的 FP16 锚点，再按比值判定
  double probe_norm = 1.0;
  for (auto &r : g_rows)
    if (r.probe && strstr(r.name, "FP16 -> FP32")) probe_norm = r.measured / r.expected;

  printf("\n=== 判定 ===\n");
  printf("cuBLAS 行看绝对值（容差 85%%~110%%）；tcgen05 行按探针自身 FP16 锚点归一后看比值\n");
  printf("（探针归一化系数 = %.3f）\n\n", probe_norm);
  int bad = 0;
  for (auto &r : g_rows) {
    double exp2 = r.probe ? r.expected * probe_norm : r.expected;
    double ratio = r.measured / exp2;
    // cuBLAS 在 8192^3 上实际只能到 86~89%（功耗墙/调度），阈值放 85%；探针行归一后要求 90%
    double lo = r.probe ? 0.90 : 0.85;
    bool ok = ratio >= lo && ratio <= 1.10;
    if (!ok) ++bad;
    printf("%-32s %-6s 实测 %8.1f  文档 %7.0f  %5.1f%%  %s\n", r.name,
           r.probe ? "探针" : "cuBLAS", r.measured, r.expected, 100 * ratio,
           ok ? "OK" : "!! 偏离");
  }
  printf("\n偏离 %d 项\n", bad);
  return 0;
}
