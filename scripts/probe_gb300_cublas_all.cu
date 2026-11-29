// probe_gb300_cublas_all.cu — 用 cuBLAS 测 GB300 上所有受支持格式的 GEMM 吞吐。
//
// 覆盖：TF32、FP16→FP32、FP16→FP16、BF16→FP32、FP8(E4M3/E5M2)→FP32、INT8→INT32、FP64。
// 覆盖不到的（FP6/FP4/MXFP8/MXFP6/MXFP4/NVFP4）需要走 tcgen05 指令级探针，
// 见 scripts/probe_gb300_tcgen05_all.cu。
//
// 用法：
//   nvcc -O3 -arch=sm_103 -lcublas -o probe_all scripts/probe_gb300_cublas_all.cu
//   sudo nvidia-smi -lgc 2000,2000
//   ./probe_all 0 2000        # 参数：N(0=按格式自动选)，锁定频率 MHz
//
// 输出每行：格式、TFLOPS/TOPS、折算的每 TC 每周期数（FLOP 或 OP）。

#include <cublas_v2.h>
#include <cuda_runtime.h>
#include <cuda_fp16.h>
#include <cuda_bf16.h>

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <vector>

#define CK(x)                                                                 \
  do {                                                                        \
    cudaError_t e_ = (x);                                                     \
    if (e_ != cudaSuccess) {                                                  \
      printf("CUDA error %s (line %d)\n", cudaGetErrorString(e_), __LINE__);  \
      exit(1);                                                                \
    }                                                                         \
  } while (0)

static int g_sm = 0, g_tc = 0;
static double g_clk = 2.0e9;

// 统一的计时：N×N×N 方阵，A/B/C 由调用方给
struct Cfg {
  const char *name;
  int N;
  cudaDataType_t ab;
  cudaDataType_t c;
  cublasComputeType_t comp;
  cublasMath_t math;
  double ops_per_mac;  // 2 = FLOP（浮点），2 = OP（INT8，一个 MAC 记两个 OP）
};

static void bench(cublasHandle_t h, const Cfg &cfg, int reps) {
  const int N = cfg.N;
  const size_t n2 = (size_t)N * N;
  void *A = nullptr, *B = nullptr, *C = nullptr;
  size_t absize = (cfg.ab == CUDA_R_8I || cfg.ab == CUDA_R_8F_E4M3 ||
                   cfg.ab == CUDA_R_8F_E5M2)
                      ? 1 : (cfg.ab == CUDA_R_32F ? 4 : 2);
  size_t csize = (cfg.c == CUDA_R_32F || cfg.c == CUDA_R_32I) ? 4
                 : (cfg.c == CUDA_R_16F || cfg.c == CUDA_R_16BF) ? 2 : 4;
  CK(cudaMalloc(&A, n2 * absize));
  CK(cudaMalloc(&B, n2 * absize));
  CK(cudaMalloc(&C, n2 * csize));
  CK(cudaMemset(A, 0, n2 * absize));
  CK(cudaMemset(B, 0, n2 * absize));
  CK(cudaMemset(C, 0, n2 * csize));

  if (cublasSetMathMode(h, cfg.math) != CUBLAS_STATUS_SUCCESS) {
    printf("%s: cublasSetMathMode failed\n", cfg.name);
  }

  cudaEvent_t s, e;
  CK(cudaEventCreate(&s));
  CK(cudaEventCreate(&e));
  std::vector<float> ms_list;
  int fail = 0;
  for (int r = 0; r < reps + 2; ++r) {
    cublasStatus_t st;
    cudaEventRecord(s);
    if (cfg.comp == CUBLAS_COMPUTE_16F) {
      __half alpha = __float2half(1.f), beta = __float2half(0.f);
      st = cublasGemmEx(h, CUBLAS_OP_N, CUBLAS_OP_N, N, N, N, &alpha, A, cfg.ab,
                        N, B, cfg.ab, N, &beta, C, cfg.c, N, cfg.comp,
                        CUBLAS_GEMM_DEFAULT);
    } else if (cfg.comp == CUBLAS_COMPUTE_32I) {
      int32_t alpha = 1, beta = 0;
      st = cublasGemmEx(h, CUBLAS_OP_N, CUBLAS_OP_N, N, N, N, &alpha, A, cfg.ab,
                        N, B, cfg.ab, N, &beta, C, cfg.c, N, cfg.comp,
                        CUBLAS_GEMM_DEFAULT);
    } else {
      float alpha = 1.f, beta = 0.f;
      st = cublasGemmEx(h, CUBLAS_OP_N, CUBLAS_OP_N, N, N, N, &alpha, A, cfg.ab,
                        N, B, cfg.ab, N, &beta, C, cfg.c, N, cfg.comp,
                        CUBLAS_GEMM_DEFAULT);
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
  CK(cudaFree(A));
  CK(cudaFree(B));
  CK(cudaFree(C));

  if (fail) {
    printf("%-26s N=%-6d : FAILED (cublasStatus=%d)\n", cfg.name, N, fail);
    return;
  }
  std::sort(ms_list.begin(), ms_list.end());
  double best = ms_list.front();
  double ops = 2.0 * (double)N * N * N * (cfg.ops_per_mac / 2.0);
  double tops = ops / (best * 1e-3) / 1e12;
  double per_tc = tops * 1e12 / (g_tc * g_clk);
  printf("%-26s N=%-6d : %8.1f T%s  → %7.1f /TC/cycle  (%.2f ms)\n", cfg.name, N,
         tops, cfg.ops_per_mac == 2.0 ? "FLOPS" : "OPS", per_tc, best);
}

int main(int argc, char **argv) {
  const int nArg = argc > 1 ? atoi(argv[1]) : 0;
  const double clk_mhz = argc > 2 ? atof(argv[2]) : 2000.0;

  int dev = 0;
  cudaDeviceProp prop{};
  CK(cudaGetDeviceProperties(&prop, dev));
  g_sm = prop.multiProcessorCount;
  g_tc = g_sm * 4;
  g_clk = clk_mhz * 1e6;

  printf("device : %s   CC %d.%d   SMs %d   TC %d   clock %.0f MHz\n", prop.name,
         prop.major, prop.minor, g_sm, g_tc, clk_mhz);
  printf("注意   : 报出的每 TC 每周期已按上面锁定的频率折算；未锁频则结论仅供参考\n\n");

  cublasHandle_t h;
  if (cublasCreate(&h) != CUBLAS_STATUS_SUCCESS) {
    printf("cublasCreate failed\n");
    return 1;
  }

  const int Ng = nArg > 0 ? nArg : 8192;
  const int Nsmall = nArg > 0 ? nArg : 4096;

  std::vector<Cfg> cfgs = {
      // name,                          N,      A/B dtype,        C dtype,     compute,               math,                          ops/MAC
      {"TF32 -> FP32",                 Ng,     CUDA_R_32F,       CUDA_R_32F,  CUBLAS_COMPUTE_32F,    CUBLAS_TF32_TENSOR_OP_MATH,    2.0},
      {"FP16 -> FP32",                 Ng,     CUDA_R_16F,       CUDA_R_32F,  CUBLAS_COMPUTE_32F,    CUBLAS_DEFAULT_MATH,           2.0},
      {"FP16 -> FP16",                 Ng,     CUDA_R_16F,       CUDA_R_16F,  CUBLAS_COMPUTE_16F,    CUBLAS_DEFAULT_MATH,           2.0},
      {"BF16 -> FP32",                 Ng,     CUDA_R_16BF,      CUDA_R_32F,  CUBLAS_COMPUTE_32F,    CUBLAS_DEFAULT_MATH,           2.0},
      // 硬件没有 bf16 累加（PTX: dtype .f16 只能配 .f16 输入），下面这行是「bf16 输入 + fp32 累加 + bf16 输出」，
      // 用来验证输出类型不影响吞吐。
      {"BF16 in, FP32 acc, BF16 out",  Ng,     CUDA_R_16BF,      CUDA_R_16BF, CUBLAS_COMPUTE_32F,    CUBLAS_DEFAULT_MATH,           2.0},
      {"FP8 E4M3 -> FP32",             Ng,     CUDA_R_8F_E4M3,   CUDA_R_32F,  CUBLAS_COMPUTE_32F,    CUBLAS_DEFAULT_MATH,           2.0},
      {"FP8 E5M2 -> FP32",             Ng,     CUDA_R_8F_E5M2,   CUDA_R_32F,  CUBLAS_COMPUTE_32F,    CUBLAS_DEFAULT_MATH,           2.0},
      {"INT8 -> INT32",                Ng,     CUDA_R_8I,        CUDA_R_32I,  CUBLAS_COMPUTE_32I,    CUBLAS_DEFAULT_MATH,           2.0},
  };

  for (auto &c : cfgs) bench(h, c, 10);

  // FP64 单独跑（慢，用小尺寸）
  {
    double *A, *B, *C;
    size_t n2 = (size_t)Nsmall * Nsmall;
    CK(cudaMalloc(&A, n2 * 8));
    CK(cudaMalloc(&B, n2 * 8));
    CK(cudaMalloc(&C, n2 * 8));
    CK(cudaMemset(A, 0, n2 * 8));
    CK(cudaMemset(B, 0, n2 * 8));
    double alpha = 1.0, beta = 0.0;
    cudaEvent_t s, e;
    CK(cudaEventCreate(&s));
    CK(cudaEventCreate(&e));
    std::vector<float> ms_list;
    for (int r = 0; r < 5; ++r) {
      cudaEventRecord(s);
      cublasDgemm(h, CUBLAS_OP_N, CUBLAS_OP_N, Nsmall, Nsmall, Nsmall, &alpha, A,
                  Nsmall, B, Nsmall, &beta, C, Nsmall);
      cudaEventRecord(e);
      cudaEventSynchronize(e);
      float ms = 0;
      cudaEventElapsedTime(&ms, s, e);
      if (r >= 2) ms_list.push_back(ms);
    }
    std::sort(ms_list.begin(), ms_list.end());
    double best = ms_list.front();
    double tf = 2.0 * (double)Nsmall * Nsmall * Nsmall / (best * 1e-3) / 1e12;
    printf("%-26s N=%-6d : %8.3f TFLOPS → %7.2f /TC/cycle  (%.2f ms)\n",
           "FP64 -> FP64", Nsmall, tf, tf * 1e12 / (g_tc * g_clk), best);
    cudaFree(A); cudaFree(B); cudaFree(C);
    cudaEventDestroy(s); cudaEventDestroy(e);
  }

  cublasDestroy(h);
  return 0;
}
