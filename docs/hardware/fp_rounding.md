# 浮点计算与舍入过程

浮点计算里，很重要的问题就是精度和计算过程。矩阵运算过程中，涉及到乘法和加法，而浮点在每次运算的过程中都会产生一定的误差，所以计算的过程和中间状态的位数就很重要。

## IEEE754

首先回顾浮点加法和乘法的过程。浮点加法：

1. 把两个浮点数的表示从二进制里恢复出来，处理 normal 和 subnormal
2. 对齐两个浮点数的 exp，由于对齐需要移位，移位过程中可能会导致有效数字被移走，移位的时候需要维护 guard、round 和 sticky bit
3. 对齐好以后，进行加法，结合 guard、round 和 sticky bit 以及 rounding mode 计算出结果
4. 再把结果转回浮点数，需要重新 normalize 即规格化

guard、round 和 sticky 的目的：区分移出去的部分是小于二分之一，还是等于二分之一，或者大于二分之一。

考虑求和的两个浮点数的大小关系：如果 exp 相差大，那就是大数加小数，在对齐的时候需要移位比较多，但规格化比较简单；如果 exp 相差小，有抵消的可能性，对齐的移位比较少，规格化反而可能要移的位数比较多。针对这个特点，硬件一般是用 far path 和 near path 分别处理这两种情况，从而在保证计算正确性的同时，优化时序。

浮点乘法则简单一些，不需要对齐，exp 求和，sig 相乘，然后再 round。

而 IEEE-754 的 FMA：计算 `a*b+c`，为一个整体，把 `a*b` 的中间结果和 c 求和，最后再转回浮点。相比一次乘法和一次加法，它减少了一次 rounding。

## Fused dot product

NVIDIA 和 AMD 的 FP32/FP64 的矩阵乘一般都是多次 FMA，是个串行的计算过程。但是这样会影响性能和面积。所以从[之前分析](./nvidia_tensor_core.md)也可以看到，NVIDIA 的低精度矩阵乘，是直接做一个 fused dot product：四路同时乘法，把中间结果对齐，截断后，和 FP32 做累加，最后再转回 FP32。这个过程是损失了精度的：四路同时乘法以后，这四路结果的 exp 差距可能是比较大的：以 FP8 为例，如果要同时支持 E5M2 和 E4M3，那就内部模拟一个 E5M3 出来，此时 exp 的范围就是 E5M2 的 -14 到 15，考虑极端情况，如果有一路的两个输入的 exp 都是 -14，比如 `a.aaa * exp(2, -14)` 和 `b.bbb * exp(2, -14)`，那么这一路的乘法结果就是 `xx.xxxxxx * exp(2, -28)`，然后另一路的两个输入的 exp 都是 15，比如 `c.ccc * exp(2, 15)` 和 `d.ddd * exp(2, 15)`，这一路的乘法结果是 `yy.yyyyyy * exp(2, 30)`，为了对齐它们，就需要都对齐到 `exp(2, -34)` 的整倍数上：

```
xx.xxxxxx * exp(2, -28)
= xxxxxxxx * exp(2, -34)

yy.yyyyyy * exp(2, 30)
= yyyyyyyy * exp(2, 58) * exp(2, -34)
```

对齐后，就变成了两个 67 位（66 位+1 位符号位）整数的求和。而 NVIDIA 在这里，根据不同格式和架构，只保留了十几到二十几位的精度。而且，它还把 FP32 也放进来一起对齐和求和，导致 FP32 自己的精度可能也保持不了了。

所以，Tensor Core 快是快，但代价就是精度。

## HUAWEI Ascend

### FP16/BF16

手上没有 Ascend 910B 或 950 的芯片，所以就拿 cannsim 试了一下（是 CModel，不确定和硬件是否 bit accurate），它的 BF16/FP16->FP32 矩阵乘的情况是这样的：

- Ascend 910B 是 dot16，16 路的乘积与 FP32 C 一起对齐截断再求和，然后再 RNE 舍入到 FP32，对齐截断时保留的精度比较高，F 是 50，得到 FP32 后更新到 L0C 里
- Ascend 950 和 Ascend 910B 类似，只不过 F 从 50 减少到了 28，其他不变
- 它们的 Cube 单元都是每周期做一个 16x16x16 的 BF16/FP16->FP32 矩阵乘，猜测 FP16 和 BF16 复用了相同的单元，由于 FP16 是 1-5-10，BF16 是 1-8-7，猜测硬件上统一成 1-8-10 来做，顺带还能把 TF32（1-8-10）也兼容进来，但因为 TF32 要用 32 位存，所以 TF32 的吞吐只有一半

对比：Hopper 的 BF16/FP16 也是 dot16，也是把 16 路的乘积与 FP32 的 C 一起对齐截断再求和，F 只有 25，最后是 RZ 到 FP32。

### FP8

用相同的方法，从 cannsim 测出来 Ascend 950 计算 FP8 矩阵乘的做法是两路 dot16（F 只有 18），即矩阵乘是 16x16x32，然后在 K 上，是两个 dot16，分别得到一个 FP32，这两个 FP32 用 RZ 求和得到中间结果，再和 FP32 的 C 进行累加，得到最终的结果。

对比：Hopper 的 FP8 是 dot32，把 32 路的乘积与 FP32 的 C 一起对齐截断再求和，F 是 13，太少了，以至于 Blackwell 又改成了 F 为 25。

### MXFP4

类似地，Ascend 950 计算 MXFP4 的逻辑是这样的：它的矩阵乘是 16x16x64，因为 MXFP4 是在 K 方向上每 32 个元素共享一个 UE8M0 的 scale，所以点积里，前 32 个乘积和后 32 个乘积用的是两个 scale。然后，把这 64 个乘积对齐到最大的指数 Emax，保留 F=19 的精度，累加后再转 FP32，最后再和 FP32 的 C 累加，得到最终的结果。

对比：Blackwell 的 MXFP4 是前 32 个乘积精确累加，乘以 scale，得到一个数，类似地把后 32 个乘积精确累加，乘以 scale，得到第二个数，把这两个数和 FP32 的 C 融合在一起对齐截断和累加，F=35。

### FP32

Ascend 的 FP32 矩阵乘有两种模式，一种就是 FP32 输入，另一种是 HiFloat32 输入。行为：

- Ascend 910B: HiFloat32 是 1-8-11，HiFloat32 性能是 FP32 的两倍
- Ascend 950: HiFloat32 是 1-8-10 也就是 TF32，HiFloat32 性能是 FP32 的八倍

## SME

ARM SME 采用的是另一种计算模式：按照 SVE 的向量宽度，比如 512 位，变成一个 512x512 位的矩阵寄存器，C 和 D 矩阵都在这个寄存器上。计算模式：

- FP64：FMOPA 计算的是 8x8x1 的矩阵乘，用 8x1 的矩阵乘以 1x8，累加到 8x8 的 FP64 矩阵，这里 8x1 的矩阵是 A 的一列，1x8 是 B 的一行，8x1 矩阵正好可以放到一个 512 位的 SVE 寄存器里
- FP32: FMOPA 计算的是 16x16x1 的矩阵乘，累加到 16x16 的 FP32，16x1 FP32 矩阵正好可以放到一个 512 位的 SVE 寄存器里
- FP16->FP32: FMOPA 计算的是 16x16x2 的矩阵乘，累加到 16x16 的 FP32，16x2 FP16 矩阵正好可以放到一个 512 位的 SVE 寄存器里
- FP16->FP16: FMOPA 计算的是 32x32x1 的矩阵乘，累加到 32x32 的 FP16，32x1 FP16 矩阵正好可以放到一个 512 位的 SVE 寄存器里
- BF16->BF16: BFMOPA 计算的是 32x32x1 的矩阵乘，累加到 32x32 的 BF16，32x1 的 BF16 矩阵正好可以放到一个 512 位的 SVE 寄存器里
- BF16->FP32: BFMOPA 计算的是 16x16x2 的矩阵乘，累加到 16x16 的 FP32，16x2 的 BF16 矩阵正好可以放到一个 512 位的 SVE 寄存器里
- FP8->FP32: FMOPA 计算的是 16x16x4 的矩阵乘（还自带一个 FPMR scale），累加到 16x16 的 FP32，16x4 FP8 矩阵正好可以放到一个 512 位的 SVE 寄存器里
- FP8->FP16: FMOPA 计算的是 32x32x2 的矩阵乘（还自带一个 FPMR scale），累加到 32x32 的 FP16，32x2 FP8 矩阵正好可以放到一个 512 位的 SVE 寄存器里
- INT16->INT32: SMOPA 计算的是 16x16x2 的矩阵乘，累加到 16x16 的 INT32，16x2 INT16 矩阵正好可以放到一个 512 位的 SVE 寄存器里
- INT8->INT32: SMOPA 计算的是 16x16x4 的矩阵乘，累加到 16x16 的 INT32，16x4 INT8 矩阵正好可以放到一个 512 位的 SVE 寄存器里

可见，一旦 SVE 宽度定了，那么矩阵乘的形状就定死了：M 和 N 看输出格式的宽度，K 再根据输入格式和 M 推算。在 FP16 模式下，它做的事情是，先计算 `value1_a * value2_a + value1_b * value2_b`，即 dot product 后，先 round 到 FP32，再去做一次 FP32 的累加：

<figure markdown>
  ![](fp_rounding_sme_fp16_dotadd.png){ width="720" }
  <figcaption>ARM SME：FP16 2-way dot product + FP32 累加（来源：Arm Architecture Reference Manual for A-profile architecture 伪代码 <code>FPDotAdd_ZA</code>）</figcaption>
</figure>

这就和前面 NVIDIA Tensor Core 的计算过程不同了：它是先做了多路的**精确**的浮点 dot product，结果再去和 FP32 做累加。计算 dot product 只有一次 rounding，然后 FP32 求和完再 round 一次。

BF16->FP32 BFMOPA 则给了两种不同的计算过程，根据 fpcr 寄存器选择：

<figure markdown>
  ![](fp_rounding_sme_bf16_dotadd.png){ width="720" }
  <figcaption>ARM SME：BF16 2-way dot product，EBF=0/1 两种累加过程（来源：Arm Architecture Reference Manual for A-profile architecture 伪代码 <code>BFDotAdd</code>）</figcaption>
</figure>

EBF=0 的时候，两个乘法各自舍入到 BF16、它们的和再舍入到 BF16、最后与累加器相加又舍入一次；EBF=1 的时候，两个乘积的和只舍入一次到 FP32，再与累加器做一次 FP32 舍入。

ARM 的论文 [Fused FP8 4-Way Dot Product With Scaling and FP32 Accumulation](https://ieeexplore.ieee.org/document/10579354/) ([Mirror](https://www.ac.uma.es/arith2024/papers/Fused%20FP8%204-Way%20Dot%20Product%20with%20Scaling%20and%20FP32%20Accumulation.pdf)) 讲的就是 FP8->FP32 的 FMOPA 实现，即四路 FP8 dot product，和 FP32 累加完之后，最后再 round，中间没有 round：

<figure markdown>
  ![](fp_rounding_arm_fp8_dot4_block.png){ width="720" }
  <figcaption>FP8 4-way dot product standalone unit 框图（来源：Lutz 等，<em>Fused FP8 4-Way Dot Product With Scaling and FP32 Accumulation</em>, ARITH 2024, Fig. 3）</figcaption>
</figure>

## 内积还是外积

相关阅读：

- <https://zhuanlan.zhihu.com/p/2025222112932021062>
- <https://zhuanlan.zhihu.com/p/29297535012>
- <https://zhuanlan.zhihu.com/p/1997608528660153669>

感觉内积和外积，并没有那么明确的区别，如果从指令的层次来看，NVIDIA/HUAWEI 比较像内积，ARM SME 比较像外积。但其实，到了高精度，NVIDIA 的 FP64 矩阵乘也是多轮 FMA，到了低精度，ARM SME 一样是多路 dot product。只是说，k 的量级不太一样：ARM SME 的 k 就是 1/2/4，还没做到更高的 k，而 NVIDIA 的 FP8 已经做到了 k=32。k 更大的情况下，高精度（如 FP32）的累加和 rounding 就少了一些，但它内部也砍了不少精度。

## 引用

- P. Xie et al., *Bit-Accurate Modeling of GPU Matrix Multiply-Accumulate Units: Demystifying Numerical Discrepancy and Accuracy*, MICRO 2026 / arXiv:2511.10909. <https://arxiv.org/abs/2511.10909>，代码：<https://github.com/microsoft/MMA-Sim>
- [Arm® Architecture Reference Manual for A-profile architecture](https://support.arm.com/documentation/ddi0487)
