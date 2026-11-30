# NVIDIA Tensor Core

## Volta

Volta 的每个 Tensor Core 每周期（吞吐）能做一个 $4\times4\times4$ 的矩阵乘加：

$$
D_{4\times4} = A_{4\times4}\,B_{4\times4} + C_{4\times4}
$$

$A$、$B$ 是 $4\times4$ 的 FP16 矩阵，$C$、$D$ 是 $4\times4$ 的矩阵，元素为 FP32 或 FP16：

| 矩阵 | 大小       | 格式                |
|------|------------|---------------------|
| $A$  | $4\times4$ | FP16（1-5-10）        |
| $B$  | $4\times4$ | FP16（1-5-10）        |
| $C$  | $4\times4$ | FP32（1-8-23）或 FP16 |
| $D$  | $4\times4$ | 同 $C$              |

每个输出元素取 $A$ 的一行和 $B$ 的一列做 4 项点积，再加上 $C$ 的对应元素，即 $d_{ij}=\sum_{k=0}^{3}a_{ik}b_{kj}+c_{ij}$，共 64 次 FMA。

硬件上它是一个 $4\times4$ 的 dot4 阵列：**16 个 dot4 单元**，每个单元有 4 个 11×11 乘法器，负责输出矩阵的一个元素。

每个 SM 有 8 个 TC（每个 Processing Block 2 个），合计 512 FMA/周期，1024 FLOP/周期。按 V100 的 80 个 SM、1.53 GHz 计算，FP16 峰值约为 125 TFLOPS。

SASS 暴露出来的是 HMMA.884 指令，计算的是 8x8x4 的矩阵乘，会拆成 4 个 4x4x4 矩阵乘。因为每个 Processing Block 有 2 个 TC，所以每两个周期可以执行一条 HMMA.884。每个 SM 有四个 Processing Block 共 8 个 TC，所以 SM 是每周期执行两条 HMMA.884。

### dot4 单元

dot4 一次算一个输出元素。FP16 的 1+5+10 位、FP32 的 1+8+23 位首先被拆成整数：`m` 是尾数（11 或 24 位），`E` 是 `m·2^E` 里的指数。伪代码如下：

```text
dot4(A, B, C, i, j):             # A,B: 4×4 FP16；C: 4×4（FP32/FP16）；(i,j) 指明算哪个输出
    # FP16: 1+5+10；FP32: 1+8+23
    # 第一步：计算四个乘积
    for k in 0..3:
        (sa, ea, fa) = A[i][k]                  # 1b, 5b, 10b
        (sb, eb, fb) = B[k][j]
        ma = ea == 0 ? fa : (1 << 10) + fa      # 11b；非规格数没有隐含 1
        mb = eb == 0 ? fb : (1 << 10) + fb
        Ea = (ea == 0 ? -14 : ea - 15) - 10     # m 的指数，6b 有符号
        Eb = (eb == 0 ? -14 : eb - 15) - 10
        # 此时 A[i][k] = (sa ? -1 : 1) * ma * exp(2, Ea)
        # B[k][j] = (sb ? -1 : 1) * mb * exp(2, Eb)

        M[k] = ma * mb                          # 22b 无符号
        E[k] = Ea + Eb                          # 7b 有符号
        s[k] = sa ^ sb                          # 1b
        e[k] = E[k] + 10 + 10                   # 7b：指数
        # 此时 A[i][k] * B[k][j]
        # = (s[k] ? -1 : 1) * M[k] * exp(2, E[k])

    if D 是 FP32:
        (sc, ec, fc) = C[i][j]                  # 1b, 8b, 23b
        mc = ec == 0 ? fc : (1 << 23) + fc      # 24b
        Ec = (ec == 0 ? -126 : ec - 127) - 23   # 9b 有符号
        e_c = Ec + 23                           # 8b
        # 此时 C[i][j] = (sc ? -1 : 1) * mc * exp(2, Ec)
    else:
        (sc, ec, fc) = C[i][j]                  # 1b, 5b, 10b
        mc = ec == 0 ? fc : (1 << 10) + fc      # 11b
        Ec = (ec == 0 ? -14 : ec - 15) - 10     # 6b 有符号
        e_c = Ec + 10                           # 7b
        # 此时 C[i][j] = (sc ? -1 : 1) * mc * exp(2, Ec)

    # 第二步：把四个乘积与 C 按最大的指数对齐并累加
    emax = max(e[0], e[1], e[2], e[3], e_c)     # 8b 有符号

    F = 23
    S = 0                                       # (F+6)-b 有符号，定点（单位 2^(emax-F)）
    for k in 0..3:
        sh = E[k] + F - emax                    # 9b 有符号，sh <= F - 20
        t = sh >= 0 ? M[k] << sh : M[k] >> -sh  # (F+3)-b 有符号（F=23 时 25b 数值 + 符号）
        S += s[k] ? -t : t
    sh = Ec + F - emax
    t = sh >= 0 ? mc << sh : mc >> -sh
    S += sc ? -t : t

    # 第三步：转回浮点并舍入
    d = S * 2^(emax - F)                        # 这里转回浮点
    return D 是 FP32 ? RZ_FP32(d) : RNE_FP16(d)
```

输出为 FP16 时，5 项的对齐、截断和定点求和都不变，只有最后一步从 RZ 到 FP32 换成 RNE 到 FP16。

<figure markdown>
  ![](nvidia_tensor_core_fig13.png){ width="720" }
  <figcaption>HMMA datapath（来源：US10884734B2 FIG. 13）</figcaption>
</figure>

### 模拟器

下面是一个可交互的 $4\times4\times4$ 模拟器：A、B、C 可以自由修改，输出格式可选 FP32（RZ）或 FP16（RNE）；点击 D 的任意元素，左侧会显示该元素的 dot4 逐步计算。

<style>
.tc-sim { width: 100%; height: 880px; border: 0; }
@media (max-width: 760px) { .tc-sim { height: 1280px; } }
</style>
<iframe class="tc-sim" src="nvidia_tensor_core_sim_volta.html" title="Volta Tensor Core 4×4×4 模拟器" loading="lazy"></iframe>

## Turing

Turing（sm_75）的 Tensor Core 相比 Volta 在 FP16 数据通路上改动不大，每周期也是计算一个 4x4x4 的矩阵乘。SASS 上暴露的指令，除了 HMMA.884，还有 HMMA.1688。HMMA.884 的行为和 Volta 相同，而后者体现出来的是 8 个乘积和 C 累加的行为（Volta 的 dot4 是 4 个乘积加上 C）。因此猜测 Turing Tensor Core 在执行后者的时候，在中间的数据通路上有一些特殊的处理，但每周期的性能不变，猜测可能是两个周期各出 4 个乘积，再一起累加起来，来完成等效 dot8 的操作，此时是 8 个乘积一起对齐和累加，所以累加用的加法器也得加宽（伪代码里累加到 S 的时候，F 设置为 24）。

此外，Turing Tensor Core 还支持 INT8 和 INT4 的矩阵乘。

## Ampere

Ampere 的 Tensor Core 针对 FP16 做了 32 个 dot8，每周期计算一个 8x4x8 的矩阵乘。此外，还引入了 BF16/TF32/FP64 的 Tensor Core 支持。

Ampere 每个 SM 只有 4 个 TC（每个 Processing Block 一个），合计 1024 FP16 FMA/周期。按 A100 的 108 个 SM、1.41 GHz 计算，FP16 峰值约 312 TFLOPS。

BF16 和 FP16 的区别在于 BF16 是 1-8-7，而 FP16 是 1-5-10，所以 BF16 的 E 范围更大，M 精度更低，在硬件上应该可以共享大部分电路，只是要给 BF16 扩充一下 E 相关计算的位数。TF32 则是 1-8-10 保存在 32 位里，正好 E 的位数和 BF16 相同，M 的位数和 FP16 不变，所以数据通路上不需要付出太多额外的代价，即可同时支持 BF16/FP16/TF32 三种数据格式。

猜测是因为 TF32 要用 32bit 来存一个数，所以瓶颈在数据位宽上，dot8 只用到它的一半，比如只用前四个乘积，后四个乘积置零，所以它每周期做的是 8x4x4 的 TF32。

FP64 应该是单独的数据通路，因为每周期的吞吐是 2x2x4，应该就是 16 个 FP64 的 FMA 并行 + 流水起来，比如 d00 就等于 `FMA(a03,b30,FMA(a02,b20,FMA(a01,b10,FMA(a00,b00,c00))))`，其中 FMA(a,b,c) 就是 IEEE-754 的 FMA，计算 `a*b+c`。所以它和 FP16 的搞法不同，FP16 是把几个乘积和 C 在中间一起对齐和累加，而 FP64 的 FMA 是每加一个元素就重新对齐和累加一次。

上面讨论的都是数据中心级 Ampere（GA100，sm_80）。消费级 Ampere（GA102，sm_86）的 TC 吞吐更低：FP16 减半，累加到 FP32 时只有四分之一。

### 模拟器

下面是一个模拟器，画的是一个 TC 一个周期的矩阵乘：FP16/BF16 是 $8\times4\times8$，TF32 是 $8\times4\times4$，FP64 是 $2\times2\times4$；点击 D 的任意元素，左侧会显示该元素的计算过程。

<style>
.tc-sim-amp { width: 100%; height: 960px; border: 0; }
@media (max-width: 760px) { .tc-sim-amp { height: 1600px; } }
</style>
<iframe class="tc-sim-amp" src="nvidia_tensor_core_sim_ampere.html" title="Ampere Tensor Core 模拟器" loading="lazy"></iframe>

## Ada Lovelace

Ada Lovelace（sm_89）继承了消费级 Ampere（GA102，sm_86）的 FP16/BF16/TF32/INT8/INT4 性能，额外增加了 FP8 的支持。

针对 FP8，每周期做 4x4x16 的 FP8 矩阵计算，每周期 256 FMA、512 FLOP。应该是用 dot16 实现 FP8 矩阵乘。支持 E4M3 和 E5M2 两种数据格式，即 1-4-3 和 1-5-2。C/D 矩阵有两种数据格式，一种是 FP16，最终结果是 RNE 到 FP16；另一种是 FP32，最终结果是 RZ 到 E8M13，精度介于 TF32 的 1-8-10 和 FP32 的 1-8-23 之间。猜测在硬件上，内部是按照 E5M3 来设计数据通路的，从而一个数据通路可以同时支持 E4M3 和 E5M2。对齐的时候，F 设为 13，所以输入的 FP32 有很多位数会直接被丢弃。

## Hopper

Hopper（sm_90）的 Tensor Core 支持如下格式：

- FP64：每周期做一个 4x2x4 矩阵乘，还是用一系列 FMA 来实现
- TF32：每周期做一个 8x4x8 矩阵乘，采用 dot8 实现
- FP16/BF16：每周期做一个 8x4x16 矩阵乘，采用 dot16 实现
- FP8：每周期做一个 8x4x32 矩阵乘，采用 dot32 实现
- INT8：每周期做一个 8x4x32 矩阵乘

## 不同代 Tensor Core 比较

|       | Volta | Turing | Ampere (GA100) | Hopper |
|-------|-------|--------|----------------|--------|
| CC    | 70    | 75     | 80             | 90     |
| TC/SM | 8     | 8      | 4              | 4      |
| FP64  | N/A   | N/A    | 2x2x4          | 4x2x4  |
| TF32  | N/A   | N/A    | 8x4x4          | 8x4x8  |
| FP16  | 4x4x4 | 4x4x4  | 8x4x8          | 8x4x16 |
| BF16  | N/A   | N/A    | 8x4x8          | 8x4x16 |
| FP8   | N/A   | N/A    | N/A            | 8x4x32 |

## 引用

- NVIDIA, *NVIDIA Tesla V100 GPU Architecture* (whitepaper), 2017. <https://images.nvidia.com/content/volta-architecture/pdf/volta-architecture-whitepaper.pdf>
- B. R. Boswell et al., *Generalized acceleration of matrix multiply accumulate operations*, US Patent 10,884,734 B2, 2021. <https://patents.google.com/patent/US10884734B2/en>
- M. Fasi et al., *Numerical behavior of NVIDIA tensor cores*, PeerJ Comput. Sci. 7:e330, 2021. <https://doi.org/10.7717/peerj-cs.330>
- P. Xie et al., *Bit-Accurate Modeling of GPU Matrix Multiply-Accumulate Units: Demystifying Numerical Discrepancy and Accuracy*, MICRO 2026 / arXiv:2511.10909. <https://arxiv.org/abs/2511.10909>，代码：<https://github.com/microsoft/MMA-Sim>
- Z. Jia et al., *Dissecting the NVIDIA Volta GPU Architecture via Microbenchmarking*, arXiv:1804.06826. <https://arxiv.org/abs/1804.06826>
- NVIDIA, *NVIDIA Turing GPU Architecture* (whitepaper), 2018. <https://images.nvidia.com/aem-dam/en-zz/Solutions/design-visualization/technologies/turing-architecture/NVIDIA-Turing-Architecture-Whitepaper.pdf>
- W. Sun et al., *Dissecting Tensor Cores via Microbenchmarks: Latency, Throughput and Numeric Behaviors*, IEEE TPDS 34(1), 2023. <https://arxiv.org/abs/2206.02874>
- NVIDIA, *NVIDIA A100 Tensor Core GPU Architecture* (whitepaper), 2020. <https://images.nvidia.com/aem-dam/en-zz/Solutions/data-center/nvidia-ampere-architecture-whitepaper.pdf>

## 浮点精度问题

浮点计算里，很重要的问题就是精度和计算过程。矩阵运算过程中，涉及到乘法和加法，而浮点在每次运算的过程中都会产生一定的误差，所以计算的过程和中间状态的位数就很重要。

首先回顾浮点加法和乘法的过程。浮点加法：

1. 把两个浮点数的表示从二进制里恢复出来，处理 normal 和 subnormal
2. 对齐两个浮点数的 exp，由于对齐需要移位，移位过程中可能会导致有效数字被移走，移位的时候需要维护 guard、round 和 sticky bit
3. 对齐好以后，进行加法，结合 guard、round 和 sticky bit 以及 rounding mode 计算出结果
4. 再把结果转回浮点数，需要重新 normalize

guard、round 和 sticky 的目的：区分移出去的部分是小于二分之一，还是等于二分之一，或者大于二分之一。

浮点乘法则简单一些，不需要对齐，exp 求和，sig 相乘，然后再 round。

而 IEEE-754 的 FMA：计算 `a*b+c`，为一个整体，把 `a*b` 的中间结果和 c 求和，最后再转回浮点。相比一次乘法和一次加法，它减少了一次 rounding。

由于 FMA 在计算 `a*b` 时不能 round，所以如果朴素地做 FMA，硬件开销会很大：以 FP32 为例，1-8-23，exp 的范围是 -126 到 127，乘法的时候，计算的是 24 位乘以 24 位，得到 48 位的结果，然后这个 48 位的结果自带一个 exp，如果要考虑到最极端的 exp 范围，那么这个结果是 554 位数，单位是 `exp(2, -299)`，再和 c 求和对齐，这样开销太大。所以实际的 FMA 设计做了 near 和 far path，按照 `a*b` 结果与 c 的 exp 差距来决定用哪个 path：near 的话 c 和 `a*b` 接近，很容易对齐，移位很少；far 的话就和 rounding 结合起来，避免计算的浪费。

NVIDIA 和 AMD 的 FP32/FP64 的矩阵乘一般都是多次 FMA，是个串行的计算过程。但是这样会影响性能和面积。所以从上面的分析也可以看到，NVIDIA 的低精度矩阵乘，是直接做一个 fused dot product：四路同时乘法，把中间结果对齐，截断后，和 FP32 做累加，最后再转回 FP32。这个过程是损失了精度的：四路同时乘法以后，这四路结果的 exp 差距可能是比较大的：以 FP8 为例，如果要同时支持 E5M2 和 E4M3，那就内部模拟一个 E5M3 出来，此时 exp 的范围就是 E5M2 的 -14 到 15，考虑极端情况，如果有一路的两个输入的 exp 都是 -14，比如 `a.aaa * exp(2, -14)` 和 `b.bbb * exp(2, -14)`，那么这一路的乘法结果就是 `xx.xxxxxx * exp(2, -28)`，然后另一路的两个输入的 exp 都是 15，比如 `c.ccc * exp(2, 15)` 和 `d.ddd * exp(2, 15)`，这一路的乘法结果是 `yy.yyyyyy * exp(2, 30)`，为了对齐它们，就需要都对齐到 `exp(2, -34)` 的整倍数上：

```
xx.xxxxxx * exp(2, -28)
= xxxxxxxx * exp(2, -34)

yy.yyyyyy * exp(2, 30)
= yyyyyyyy * exp(2, 58) * exp(2, -34)
```

对齐后，就变成了两个 67 位（66 位+1 位符号位）整数的求和。而 NVIDIA 在这里，根据不同格式和架构，只保留了十几到二十几位的精度。而且，它还把 FP32 也放进来一起对齐和求和，导致 FP32 自己的精度可能也保持不了了。

所以，Tensor Core 快是快，但代价就是精度。


另一方面，以 ARM SME 为代表的，则是另一种计算模式：按照 SVE 的向量宽度，比如 512 位，变成一个 512x512 位的矩阵寄存器，C 和 D 矩阵都在这个寄存器上。计算模式：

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
  ![](nvidia_tensor_core_sme_fp16_dotadd.png){ width="720" }
  <figcaption>ARM SME：FP16 2-way dot product + FP32 累加（来源：Arm Architecture Reference Manual for A-profile architecture 伪代码 <code>FPDotAdd_ZA</code>）</figcaption>
</figure>

这就和前面 NVIDIA Tensor Core 的计算过程不同了：它是先做了多路的**精确**的浮点 dot product，结果再去和 FP32 做累加。计算 dot product 只有一次 rounding，然后 FP32 求和完再 round 一次。

BF16->FP32 BFMOPA 则给了两种不同的计算过程，根据 fpcr 寄存器选择：

<figure markdown>
  ![](nvidia_tensor_core_sme_bf16_dotadd.png){ width="720" }
  <figcaption>ARM SME：BF16 2-way dot product，EBF=0/1 两种累加过程（来源：Arm Architecture Reference Manual for A-profile architecture 伪代码 <code>BFDotAdd</code>）</figcaption>
</figure>

EBF=0 的时候，两个乘法各自舍入到 BF16、它们的和再舍入到 BF16、最后与累加器相加又舍入一次；EBF=1 的时候，两个乘积的和只舍入一次到 FP32，再与累加器做一次 FP32 舍入。

ARM 的论文 [Fused FP8 4-Way Dot Product With Scaling and FP32 Accumulation](https://ieeexplore.ieee.org/document/10579354/) ([Mirror](https://www.ac.uma.es/arith2024/papers/Fused%20FP8%204-Way%20Dot%20Product%20with%20Scaling%20and%20FP32%20Accumulation.pdf)) 讲的就是 FP8->FP32 的 FMOPA 实现，即四路 FP8 dot product，和 FP32 累加完之后，最后再 round，中间没有 round。
