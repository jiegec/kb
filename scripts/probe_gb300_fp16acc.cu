// probe_gb300_fp16acc.cu — 判定 Blackwell 的 FP16 累加口径（模型 A vs 模型 B）。
//
// 背景：NVIDIA 给 B200/GB300 的 FP16 dense 峰值是 2250 / 2500 TFLOPS，
// 但没写它是 FP16 累加还是 FP32 累加。两种读法差一倍：
//   模型 A：2250 是 FP16 累加 → FP16->FP32 只有一半（GB300 约 1.25 PFLOPS）
//   模型 B：2250 是 FP32 累加 → FP16->FP16 打包翻倍（GB300 约 5.0 PFLOPS）
//
// 用法：
//   nvcc -O3 -arch=sm_103 -lcublas -o probe_fp16acc probe_gb300_fp16acc.cu
//   sudo nvidia-smi -lgc 2000,2000        # 先锁频，否则 DVFS 会污染结论
//   ./probe_fp16acc 16384 10 2000         # N, 重复次数, 锁定的 SM 频率(MHz)
//
// 跑完务必确认两次调用用的是**不同的 cuBLAS kernel**：
//   nsys profile --stats=true ./probe_fp16acc 16384 3 2000
// 若 kernel 名相同，说明 cuBLAS 没有为 COMPUTE_16F 走 f16 累加，本次测试无效。

#include <cublas_v2.h>
#include <cuda_runtime.h>
#include <cuda_fp16.h>

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <vector>

#define CK(x)                                                          \
  do {                                                                 \
    cudaError_t e_ = (x);                                              \
    if (e_ != cudaSuccess) {                                           \
      printf("CUDA error %s  (line %d)\n", cudaGetErrorString(e_), __LINE__); \
      exit(1);                                                         \
    }                                                                  \
  } while (0)

static double bench(cublasHandle_t h, int N, int reps, cublasComputeType_t ct,
                    void *A, void *B, void *C, cudaDataType Ctype,
                    const char *name) {
  const double flops = 2.0 * (double)N * N * N;
  cudaEvent_t s, e;
  CK(cudaEventCreate(&s));
  CK(cudaEventCreate(&e));

  std::vector<float> ms_list;
  int fail = 0;
  for (int r = 0; r < reps + 2; ++r) {
    cublasStatus_t st;
    cudaEventRecord(s);
    if (ct == CUBLAS_COMPUTE_16F) {
      __half alpha = __float2half(1.0f), beta = __float2half(0.0f);
      st = cublasGemmEx(h, CUBLAS_OP_N, CUBLAS_OP_N, N, N, N, &alpha, A,
                        CUDA_R_16F, N, B, CUDA_R_16F, N, &beta, C, Ctype, N,
                        ct, CUBLAS_GEMM_DEFAULT);
    } else {
      float alpha = 1.0f, beta = 0.0f;
      st = cublasGemmEx(h, CUBLAS_OP_N, CUBLAS_OP_N, N, N, N, &alpha, A,
                        CUDA_R_16F, N, B, CUDA_R_16F, N, &beta, C, Ctype, N,
                        ct, CUBLAS_GEMM_DEFAULT);
    }
    cudaEventRecord(e);
    cudaEventSynchronize(e);
    if (st != CUBLAS_STATUS_SUCCESS) {
      fail = (int)st;
      break;
    }
    float ms = 0;
    cudaEventElapsedTime(&ms, s, e);
    if (r >= 2) ms_list.push_back(ms);  // 前两次是 warmup
  }
  CK(cudaEventDestroy(s));
  CK(cudaEventDestroy(e));

  if (fail) {
    printf("%-26s : FAILED (cublasStatus=%d)，该累加口径在本版本 cuBLAS 不可用\n",
           name, fail);
    return 0.0;
  }
  std::sort(ms_list.begin(), ms_list.end());
  double best = ms_list.front();
  double med = ms_list[ms_list.size() / 2];
  printf("%-26s : best %8.1f TFLOPS   median %8.1f TFLOPS   (%.2f ms)\n", name,
         flops / (best * 1e-3) / 1e12, flops / (med * 1e-3) / 1e12, med);
  return flops / (best * 1e-3) / 1e12;
}

int main(int argc, char **argv) {
  const int N = argc > 1 ? atoi(argv[1]) : 8192;
  const int reps = argc > 2 ? atoi(argv[2]) : 10;

  int dev = 0;
  cudaDeviceProp prop{};
  CK(cudaGetDeviceProperties(&prop, dev));
  const int sm = prop.multiProcessorCount;
  const int tc = sm * 4;  // 每 SM 4 个 TC（GB100/GB110 是 592 个 TC）

  // CUDA 13 起 cudaDeviceProp 里没有 clockRate 了，频率必须自己给。
  double clk_mhz;
  const char *clk_src;
  if (argc > 3) {
    clk_mhz = atof(argv[3]);
    clk_src = "argv 传入";
  } else {
    // 只用于粗略参考，务必用 nvidia-smi 确认实际频率
    clk_mhz = (prop.major == 10 && prop.minor == 3) ? 2060.0   // GB300
              : (prop.major == 10 && prop.minor == 0) ? 1860.0  // B200
                                                      : 2000.0;
    clk_src = "默认猜测，未锁频，仅供参考；请用 argv 传入实际锁定频率";
  }
  const double clk = clk_mhz * 1e6;
  const bool locked = (argc > 3);

  printf("device       : %s\n", prop.name);
  printf("compute cap  : %d.%d   SMs %d   TC %d\n", prop.major, prop.minor, sm, tc);
  printf("clock        : %.0f MHz (%s)\n", clk / 1e6, clk_src);
  printf("GEMM         : %d x %d x %d,  A/B = FP16,  %d 次取中位数\n\n", N, N, N,
         reps);

  const size_t n2 = (size_t)N * N;
  void *A, *B, *C16, *C32;
  CK(cudaMalloc(&A, n2 * 2));
  CK(cudaMalloc(&B, n2 * 2));
  CK(cudaMalloc(&C16, n2 * 2));
  CK(cudaMalloc(&C32, n2 * 4));
  CK(cudaMemset(A, 0, n2 * 2));
  CK(cudaMemset(B, 0, n2 * 2));
  CK(cudaMemset(C16, 0, n2 * 2));
  CK(cudaMemset(C32, 0, n2 * 4));

  cublasHandle_t h;
  cublasStatus_t st = cublasCreate(&h);
  if (st != CUBLAS_STATUS_SUCCESS) {
    printf("cublasCreate failed (%d)\n", (int)st);
    return 1;
  }

  double t32 = bench(h, N, reps, CUBLAS_COMPUTE_32F, A, B, C32, CUDA_R_32F,
                     "FP16 -> FP32 (COMPUTE_32F)");
  double t16 = bench(h, N, reps, CUBLAS_COMPUTE_16F, A, B, C16, CUDA_R_16F,
                     "FP16 -> FP16 (COMPUTE_16F)");

  printf("\n折算每 TC 每周期（FLOP）= TFLOPS / (TC × 频率)：\n");
  if (t32 > 0)
    printf("  FP16 -> FP32 : %7.1f FLOP/TC/cycle\n", t32 * 1e12 / (tc * clk));
  if (t16 > 0)
    printf("  FP16 -> FP16 : %7.1f FLOP/TC/cycle\n", t16 * 1e12 / (tc * clk));

  // 用同一频率把 GB300 的两种读法换算出来，便于直接对照
  printf("\n参考（同频率下的理论值，GB300 = 148 SM / 592 TC / 2.06 GHz）：\n");
  const double clk_ref = 2.06e9;
  const int tc_ref = 592;
  auto pf = [&](double per_tc) { return per_tc * tc_ref * clk_ref / 1e12; };
  printf("  模型 A（2250 是 FP16 累加）：FP16->FP32 = %.2f PFLOPS, FP16->FP16 = %.2f PFLOPS\n",
         pf(1024), pf(2048));
  printf("  模型 B（2250 是 FP32 累加）：FP16->FP32 = %.2f PFLOPS, FP16->FP16 = %.2f PFLOPS\n",
         pf(2048), pf(4096));

  printf("\n判读：\n");
  printf("  若 FP16->FP32 ≈ 1.0 倍理论值(1024/TC) 且 FP16->FP16 是它的 2 倍 → 模型 A\n");
  printf("  若 FP16->FP32 ≈ 2048/TC（约 2.5 PFLOPS）                → 模型 B\n");

  cublasDestroy(h);
  cudaFree(A);
  cudaFree(B);
  cudaFree(C16);
  cudaFree(C32);
  return 0;
}
