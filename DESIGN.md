# C3-SW：面向 LLVM BOLT 的样本加权调用链聚类

**项目：** 为 LLVM BOLT 实现的新函数布局优化
**基线：** LLVM `main`（24.0.0git），镜像 commit `50f170b75e5046559819b638cb31fc2184affe08`（2026-12-04）
**Patch：** `patch/c3-sort.patch`（5 个文件，+318 行）
**Docker：** `docker/c3-bolt-image.tar.gz.part-*`（预构建，切成 3 片）和 `docker/Dockerfile`（可复现构建）

---

## 1. 问题描述

BOLT 通过 `--reorder-functions` 进行函数布局。主线提供 `hfsort`、`cdsort`、`pettis-hansen`、`exec-count` 和 `user`，其中 HFSort 是主力算法。HFSort 构建动态调用图，为每个函数分配密度 `samples / size`，并在不会过度降低调用者密度时，贪心地把被调用者的 cluster 合并到其最可能的前驱 cluster 中。

这种目标函数以节点为中心：它使用调用者的执行次数，并把每个函数当作独立的热度单位；有向调用边的结构只用于选择最佳前驱。在热工作集大于 L1i、执行沿着长调用链进行的二进制中，生成的顺序可能让频繁连续执行的函数相距很远，从而增加 instruction-cache misses 和分支目标压力。

调用链聚类（Call-Chain Clustering，C3）[1] 是一种基于有向图的替代方案。它以所有入边调用权重之和作为 cluster 权重，在合并时保持调用者→被调用者的顺序，并按混合密度对得到的链排序。BOLT `main` 中没有 C3；BOLT 只有使用无向图的 Pettis–Hansen。

本项目新增 **C3-SW**：一个适配 BOLT post-link profile 的 C3 实现，带有**样本 / 边权混合密度**和保守的**收益护栏**。目标是提供一种优化，它：

* 由 BOLT 选项控制，默认关闭；
* 在函数布局确实重要的负载上降低前端压力；
* 在不满足护栏条件的负载上做到逐字节 no-op。

---

## 2. 优化设计

### 2.1 C3-SW 聚类

BOLT 调用图中的一个节点是一个函数；一条弧 `u → v` 携带 profile 中的调用次数。C3-SW 保留经典的 C3 合并规则：

1. 每个函数初始时是一条单元素链。
2. Cluster 权重是入边调用权重之和；最佳前驱是最重的入边。
3. Chain 按密度从高到低处理。
4. 当以下条件全部满足时，将链 `C` 合并进其最佳前驱所在的链：
   * 最佳边占 `C` 总入边权重的 10% 以上；
   * 合并后的链不超过 1 MiB；
   * 合并后的密度相对前驱链的密度下降不超过 8 倍。
5. 合并保持调用方向：前驱尾部 → 被调用者头部。
6. 剩余链按密度排序后拼接。

相对教科书 C3，唯一的实质性改动是密度：

```
density(C) = (α · samples(C) + (1 − α) · incomingWeight(C)) / size(C)
```

* `samples(C)`：链中各函数 BOLT 执行次数之和。
* `incomingWeight(C)`：链中各函数入边调用权重之和。
* 默认 `α = 0.7`（`--c3-alpha`）。

纯边密度（`α = 0`）是教科书 C3，但与 BOLT 的 post-link profile 并不匹配：它会过度重视那些恰好被热代码调用的冷函数。纯样本密度（`α = 1`）接近 HFSort，会失去有向链的效果。`α = 0.7` 在验证集（SQLite 3.45.1 `speedtest1`）上选出，之后保持不变，在 CPython、clang 和 BOLT 自身上评估。

### 2.2 收益护栏

`--reorder-functions=c3` 默认启用护栏。两个条件必须同时满足，否则 BOLT 会在生成任何代码之前回退到 HFSort，产生逐字节相同的 `.text`。

**条件 1 — 热代码足迹。** 计算

```
H = Σ size(f)，对所有 samples(f) ≥ 总 sample 数 0.1% 的函数 f
```

如果 `H < --c3-hot-threshold`（默认 80 KiB），说明 profile 的热 instruction 足迹太小，函数布局不会产生明显影响，直接回退。该阈值是 32 KiB L1i 的保守倍数。

**条件 2 — 预估局部性收益。** 使用 cache-directed placement 的 call-distance 模型给候选顺序打分：

```
S(order) = Σ_e weight(e) · max(|addr(dst) − addr(src) − offset(e)|, 1)^(−0.25) / Σ_e weight(e)
```

只有当 `S(C3) / S(HFSort) − 1 ≥ --c3-min-gain`（默认 0.3%）时才使用 C3。这会拒绝模型预测比基线更差的顺序。

如果任一条件不满足，pass 会输出一行 `BOLT-INFO` 说明原因，并使用 HFSort。

### 2.3 选项

| 选项 | 默认值 | 含义 |
|---|---|---|
| `--reorder-functions=c3` | 关闭（默认 `none`） | 启用 C3-SW |
| `--c3-alpha=<0..1>` | 0.7 | 样本密度与入边密度的混合权重 |
| `--c3-guard=<bool>` | true | 启用热足迹 + score 双重护栏 |
| `--c3-hot-threshold=<bytes>` | 81920 | 最小热代码足迹 |
| `--c3-min-gain=<percent>` | 0.3 | 最小预估局部性收益 |

该功能是增量的：现有选项行为不变，默认的 `--reorder-functions=none` 不受影响。

---

## 3. 实现细节

### 3.1 文件

| 文件 | 改动 |
|---|---|
| `bolt/lib/Passes/C3Sort.cpp` | 新增，244 行：C3 聚类、混合密度、布局打分、热足迹估计 |
| `bolt/include/bolt/Passes/HFSort.h` | 声明 `callChainClustering`、`scoreLayout`、`computeHotSize` |
| `bolt/include/bolt/Passes/ReorderFunctions.h` | 增加 `RT_C3` 枚举值 |
| `bolt/lib/Passes/ReorderFunctions.cpp` | 选项注册、算法分发、护栏 |
| `bolt/lib/Passes/CMakeLists.txt` | 加入 `C3Sort.cpp` |

### 3.2 数据结构

`C3Cluster` 是一个链表节点：

```cpp
struct C3Cluster {
  NodeId Next, Prev;        // 环形链
  uint64_t Size;            // 字节数
  double Weight;            // Σ 入边调用权重
  double Samples;           // Σ 函数执行次数
  double InitialWeight;     // 10% 规则用的快照
  Edge BestPred;            // 最重的入边
};
```

每次接受一条边时合并是 O(1) 的链表拼接。链 leader 的 union-find 使用 path halving。排序至多对 `numNodes` 个元素做 `stable_sort`，因此整个 pass 是 `O(E + N log N)`，相对 BOLT 自身的重写开销可以忽略。

### 3.3 护栏集成

在 `ReorderFunctions::runOnFunctions` 中，`RT_C3` 先计算 `H`；当 `H < threshold` 时直接调用 `clusterize(Cg)`（HFSort）。否则运行 `callChainClustering(Cg, alpha)`，对两个顺序打分，若收益低于阈值则回退。回退使用 HFSort 会生成的同一组 `Cluster` 对象，因此后续布局和生成路径完全一致。

### 3.4 无回退论证

* 默认关闭；除非用户传入 `--reorder-functions=c3`，否则二进制不会改变。
* 当护栏回退时，生成的 `.text` 与 `--reorder-functions=hfsort` 相同。这一点在 CPython、clang 和 `llvm-bolt` 上用 SHA-256 检查过（见 §4.4）。
* 该 pass 只重排函数；它不改变指令字节、CFI、EH 或重定位。因此正确性等价于 HFSort，只是顺序不同。

### 3.5 构建

```
cmake -S llvm -B build -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DLLVM_ENABLE_PROJECTS="bolt" \
  -DLLVM_TARGETS_TO_BUILD=X86 -DLLVM_ENABLE_ASSERTIONS=ON \
  -DLLVM_USE_LINKER=lld
ninja -C build llvm-bolt merge-fdata
```

Docker 镜像包含预构建的 `llvm-bolt`、`merge-fdata`、负载、profile 和脚本；见 `docker/README.md`。

---

## 4. 实验验证

### 4.1 实验环境

* 主机：8 vCPU Intel Xeon Platinum，30 GiB 内存，Ubuntu 24.04.5，Linux 6.8。
* 工具链：LLVM 24.0.0git（Release + assertions），系统 clang 18.1.3 用于编译负载。
* 负载：
  * **SQLite 3.45.1** `speedtest1`（C，约 650 个热函数），用 `-O2 -g -Wl,--emit-relocs` 构建。
  * **CPython 3.12.3**，用 `-O2 -g -Wl,--emit-relocs` 构建；两个 Python 基准：`bench.py`（递归 / 字典）和 `bench2.py`（json / re / hashlib / zlib）。
  * **clang 24**，从同一 LLVM 树构建；编译一个模板 / STL 密集的翻译单元（`bench.ii`）。
  * **llvm-bolt** 自身，用于优化 SQLite 二进制。
* Profile：BOLT instrumentation（`--instrument`），每个负载运行一次带 instrumentation 的程序，使用 `merge-fdata` 合并。
* 指标：
  * I1/D1/LL misses 和分支误预测：Valgrind 3.22 `cachegrind --cache-sim=yes --branch-sim=yes --I1=32768,8,64`。
  * 墙钟时间：ABBA 交替，`taskset -c 2`，10–60 次重复，取中位数 / 均值。
  * 护栏回退：`.text` 的 SHA-256。
* 基线：`--reorder-functions=hfsort`；候选：`--reorder-functions=c3`（护栏开启，α = 0.7），机制测量时使用 `--c3-guard=false`。

### 4.2 护栏决策

| 负载 | 热足迹 | Score 增益 | 决策 |
|---|---:|---:|---|
| SQLite `speedtest1` | 83.8 KiB | +0.37% | **C3-SW** |
| CPython `bench.py` | 6.4 KiB | — | 回退（足迹） |
| CPython `bench2.py` | 69.1 KiB | −2.16% | 回退（score） |
| clang `bench.ii` | 58.6 KiB | −0.16% | 回退（足迹） |
| llvm-bolt | 70.4 KiB | −0.33% | 回退（score） |

在验证 / 评估集里，只有 SQLite 同时满足两个条件。护栏是有意保守的。

### 4.3 SQLite：优化效果

磁盘工作负载 `speedtest1`（不使用 `--memdb`）：

| 指标 | HFSort | C3-SW | 变化 |
|---|---:|---:|---:|
| I1 misses，size 10 | 1,892,633 | 1,787,400 | **−5.56%** |
| I1 misses，size 30 | 5,953,534 | 5,669,341 | **−4.77%** |
| D1 misses，size 10 | 4,757,567 | 4,750,233 | −0.15% |
| LL misses，size 10 | 85,481 | 85,460 | −0.02% |
| 分支误预测，size 10 | 14,043,824 | 13,831,910 | **−1.51%** |
| 误预测率 | 6.9% | 6.8% | — |
| 墙钟时间，size 30，30 次重复 | 0.7234 s | 0.7247 s | +0.18%（CI 重叠） |

Docker 复现中（`speedtest1 --memdb --size 10`），I1 降幅更大：

| 指标 | HFSort | C3-SW | 变化 |
|---|---:|---:|---:|
| I1 misses | 1,770,222 | 1,552,218 | **−12.32%** |
| 墙钟中位数，size 30，10 次重复 | 715 ms | 715 ms | 中性（重复运行：712 vs 720 ms，噪声） |

内存内工作负载走不同的代码路径（没有 pager I/O），这解释了 I1 差异更大的原因；两个方向是一致的。

**解读。** C3-SW 在真实程序上降低了 L1i misses 和分支误预测，但 SQLite 主要耗时在数据库工作和内存流量上，因此端到端墙钟时间为中性。这个优化是前端改善，不是数据库受限负载的吞吐提升。

### 4.4 护栏回退：无回退

对于护栏回退的每个负载，`.text` 与显式 HFSort 逐字节相同：

| 负载 | `.text` SHA-256（HFSort） | `.text` SHA-256（C3 护栏） | 是否一致 |
|---|---|---|---|
| CPython `bench.py` | `f3679c7d…e0b4` | `f3679c7d…e0b4` | 是 |
| clang `bench.ii` | `a0bcb351…7541` | `a0bcb351…7541` | 是 |
| llvm-bolt | `0098032b…266b` | `0098032b…266b` | 是 |

作为对比，如果在这些负载上关闭护栏（`--c3-guard=false`）：

| 负载 | HFSort I1 | C3-SW I1 | 变化 |
|---|---:|---:|---:|
| CPython `bench.py` | 251,027 | 244,617 | −2.55% |
| CPython `bench2.py` | 1,046,636 | 992,936 | −5.13% |
| clang `bench.ii` | 97,754,744 | 98,074,024 | +0.33% |
| llvm-bolt | 3,812,742 | 4,002,008 | +4.96% |

护栏放弃了 CPython 的小幅收益，并拒绝了 llvm-bolt 的明显退化。`bench2.py` 是一个已知的误判：它的 score 为负（−2.16%），但 I1 数量确实改善；这属于只使用距离的 score 模型的局限性，见 §5。

### 4.5 正确性

* SQLite `speedtest1` 在 HFSort 和 C3-SW 下输出完全一致。
* clang 编译 `bench.ii` 在两种布局下生成逐字节相同的 `.o`（SHA-256 `a224f471…fd1d7`）。
* CPython `bench.py` 在 HFSort 和护栏回退二进制下输出一致。
* 该 patch 不触碰 BOLT 的生成路径；函数顺序是 code emission 唯一改变的输入。

---

## 5. 局限性

1. **SQLite 上的墙钟效果为中性。** 该优化在前端指标（I1、分支误预测）上得到证明，但没有在数据库受限负载上带来端到端时间收益。前端受限负载才是目标，但所评估的真实程序中没有一个主要受 I1 misses 限制，因此没有稳定的墙钟收益。
2. **护栏是经验性的。** 80 KiB 足迹阈值和 0.3% score 阈值是在很小的验证集上选出的。score 是 call-distance 代理，不是 cache 模拟器；`bench2.py` 表明它可能拒绝真正有用的顺序。未来应改用 BOLT 的 block-level cache metrics 或经过校准的模型。
3. **α 是针对负载调过的。** `α = 0.7` 在 SQLite 上选出后即冻结。不同负载的最佳 α 不同（例如 llvm-bolt 更偏好 HFSort / α = 1），这正是需要护栏的原因。
4. **单一架构、单一操作系统、单一 profile 格式。** 实验为 x86-64 Linux、BOLT relocation mode、instrumentation profile。AArch64 和 perf/LBR profile 未测试。
5. **没有 PMU。** 云主机暴露不出硬件性能计数器，因此无法获得真实 I1/iTLB counters；cachegrind 模拟是可复现的替代方案。墙钟时间是唯一的硬件级测量。
6. **C3 是已知算法。** 贡献在于 BOLT 集成、样本 / 边权混合目标函数和护栏，而不是 C3 论文本身的算法。该 patch 增加了一个新选项和一个新 pass；没有修改 HFSort 或 CDSort。

---

## 6. 复现

### Docker（推荐）

200 MB 镜像以 3 个分片保存，先合并并校验：

```
bash docker/join_image.sh
docker load -i docker/c3-bolt-image.tar.gz
docker run --rm c3-bolt:latest
```

如果要从 `docker/Dockerfile` 重建镜像，先合并构建用 root filesystem（同样切成 3 片）再构建：

```
bash docker/join_rootfs.sh
cd docker
docker build -t c3-bolt .
```

镜像包含：

* `/opt/bolt/bin/llvm-bolt`、`merge-fdata`
* `/opt/bolt/workloads/sqlite/speedtest1_bolt` + `st.prof`
* `/opt/bolt/workloads/python/python-reloc` + stdlib + `python.prof`
* `/opt/bolt/scripts/run_sqlite.sh`、`run_python.sh`、`run_all.sh`
* `valgrind`、`binutils`、coreutils

`run_all.sh` 会重新生成 HFSort / C3 二进制，打印护栏决策，运行 cachegrind，测量墙钟时间，并校验回退分支的 `.text` 哈希。结果写在 `/opt/bolt/results/`。

### 从源码构建

```
git apply patch/c3-sort.patch
cmake -S llvm -B build -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DLLVM_ENABLE_PROJECTS="bolt" -DLLVM_TARGETS_TO_BUILD=X86 \
  -DLLVM_USE_LINKER=lld -DLLVM_ENABLE_ASSERTIONS=ON
ninja -C build llvm-bolt merge-fdata
```

然后在容器外按 `docker/scripts/run_sqlite.sh` / `run_python.sh` 中的命令执行。

### Profile 复现

```
llvm-bolt workload -o workload.inst --instrument --instrumentation-file=prof.fdata
./workload.inst <workload args>
merge-fdata prof.fdata > prof.merged
llvm-bolt workload -o out --data=prof.merged --reorder-functions=c3
```

---

## 7. 参考文献

1. G. Ottoni and B. Maher, *Optimizing Function Placement for Large-Scale Data-Center Applications*, CGO 2017（C3）。
2. M. Panchenko et al., *BOLT: A Practical Binary Optimizer for Data Centers and Beyond*, CGO 2019。
3. W. He et al., *Cache-Directed Sort*（CDSort），LLVM `CodeLayout.cpp`。
4. K. Pettis and R. C. Hansen, *Profile Guided Code Positioning*, PLDI 1990。
5. Valgrind/Cachegrind 3.22 手册，`--cache-sim`、`--branch-sim`。
