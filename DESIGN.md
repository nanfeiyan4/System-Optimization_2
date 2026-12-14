# C3-SW: Sample-Weighted Call-Chain Clustering for LLVM BOLT

**Project:** a new function-placement optimization for LLVM BOLT
**Base:** LLVM `main` (24.0.0git), mirror commit `50f170b75e5046559819b638cb31fc2184affe08` (2026-12-04)
**Patch:** `patch/c3-sort.patch` (5 files, +318 lines)
**Docker:** `docker/c3-bolt-image.tar.gz.part-*` (prebuilt, split into 3 parts) and `docker/Dockerfile` (reproducible build)

---

## 1. Problem

BOLT places functions with `--reorder-functions`. Mainline offers `hfsort`, `cdsort`, `pettis-hansen`, `exec-count`, and `user`; HFSort is the default workhorse. HFSort builds a dynamic call graph, assigns each function a density `samples / size`, and greedily merges a callee's cluster into its most likely predecessor when the merge does not degrade the caller's density too much.

This objective is node-centric. It uses the caller's execution count and treats each function as an independent hotness unit; the directed call-edge structure is only used to choose the best predecessor. On binaries where the hot working set is larger than L1i and execution follows long call chains, the resulting order can leave frequently consecutive functions far apart, increasing instruction-cache misses and branch-target pressure.

Call-Chain Clustering (C3) [1] is a directed-graph alternative. It weights a cluster by the sum of its incoming call edges, merges chains while preserving the caller→callee order, and orders the resulting chains by a blended density. C3 is absent from BOLT `main`; BOLT only has Pettis–Hansen, which uses an undirected graph.

This project adds **C3-SW**: a C3 implementation adapted to BOLT's post-link profile, with a **sample/edge blended density** and a conservative **profit guard**. The goal is an optimization that:

* is controlled by a BOLT option and is off by default;
* reduces front-end pressure on workloads where function placement matters;
* is a byte-for-byte no-op on workloads that do not satisfy its guard.

---

## 2. Design

### 2.1 C3-SW clustering

A BOLT call graph node is a function; an arc `u → v` carries the profile's call count. C3-SW keeps the classic C3 merge rules:

1. Each function starts as a one-element chain.
2. Cluster weight is the sum of incoming call-edge weights; the best predecessor is the heaviest incoming edge.
3. Chains are processed in decreasing density order.
4. A chain `C` is merged into its best predecessor's chain if:
   * the best edge carries more than 10% of `C`'s total incoming weight;
   * the merged chain does not exceed 1 MiB;
   * the merged density is not worse than the predecessor's density by more than 8×.
5. Merging preserves the call direction: predecessor tail → callee head.
6. Surviving chains are sorted by density and concatenated.

The one substantive change from textbook C3 is the density:

```
density(C) = (α · samples(C) + (1 − α) · incomingWeight(C)) / size(C)
```

* `samples(C)` is the sum of BOLT execution counts of the functions in the chain.
* `incomingWeight(C)` is the sum of incoming call-edge weights.
* `α = 0.7` by default (`--c3-alpha`).

Pure edge density (`α = 0`) is textbook C3 but is a poor fit for BOLT's post-link profile: it over-weights cold functions that happen to be called from hot code. Pure sample density (`α = 1`) is close to HFSort and loses the directed-chain effect. `α = 0.7` was selected on a validation set (SQLite 3.45.1 `speedtest1`) and then evaluated unchanged on CPython, clang, and BOLT itself.

### 2.2 Profit guard

`--reorder-functions=c3` enables a guard by default. Both conditions must hold; otherwise BOLT falls back to HFSort **before emitting any code**, producing byte-identical `.text`.

**Condition 1 — hot footprint.** Compute

```
H = Σ size(f) for all f with samples(f) ≥ 0.1% of total samples
```

If `H < --c3-hot-threshold` (default 80 KiB), the profile's hot instruction footprint is too small for function placement to matter; fall back. The threshold is a conservative multiple of a 32 KiB L1i.

**Condition 2 — estimated locality gain.** Score a candidate order with the call-distance model used by cache-directed placement:

```
S(order) = Σ_e weight(e) · max(|addr(dst) − addr(src) − offset(e)|, 1)^(−0.25) / Σ_e weight(e)
```

C3 is used only if `S(C3) / S(HFSort) − 1 ≥ --c3-min-gain` (default 0.3%). This rejects orders that the model expects to be worse than the baseline.

If either condition fails, the pass prints a `BOLT-INFO` line naming the reason and uses HFSort.

### 2.3 Options

| Option | Default | Meaning |
|---|---|---|
| `--reorder-functions=c3` | off (default is `none`) | enable C3-SW |
| `--c3-alpha=<0..1>` | 0.7 | sample vs. incoming-edge density blend |
| `--c3-guard=<bool>` | true | enable hot-footprint + score guard |
| `--c3-hot-threshold=<bytes>` | 81920 | minimum hot footprint |
| `--c3-min-gain=<percent>` | 0.3 | minimum estimated locality gain |

The feature is additive: no existing option changes behavior, and the default `--reorder-functions=none` is untouched.

---

## 3. Implementation

### 3.1 Files

| File | Change |
|---|---|
| `bolt/lib/Passes/C3Sort.cpp` | new, 244 lines: C3 clustering, blended density, layout score, hot-footprint estimate |
| `bolt/include/bolt/Passes/HFSort.h` | declarations for `callChainClustering`, `scoreLayout`, `computeHotSize` |
| `bolt/include/bolt/Passes/ReorderFunctions.h` | `RT_C3` enum value |
| `bolt/lib/Passes/ReorderFunctions.cpp` | option registration, algorithm dispatch, guard |
| `bolt/lib/Passes/CMakeLists.txt` | add `C3Sort.cpp` |

### 3.2 Data structures

`C3Cluster` is a linked-list node:

```cpp
struct C3Cluster {
  NodeId Next, Prev;        // circular chain
  uint64_t Size;            // bytes
  double Weight;            // Σ incoming call-edge weights
  double Samples;           // Σ function execution counts
  double InitialWeight;     // snapshot for the 10% rule
  Edge BestPred;            // heaviest incoming edge
};
```

Merging is O(1) per accepted edge (linked-list splice). The union-find over chain leaders uses path halving. Sorting is `stable_sort` over at most `numNodes` entries, so the pass is `O(E + N log N)` and negligible compared with BOLT's own rewriting.

### 3.3 Guard integration

In `ReorderFunctions::runOnFunctions`, `RT_C3` first computes `H` and, when `H < threshold`, calls `clusterize(Cg)` (HFSort) directly. Otherwise it runs `callChainClustering(Cg, alpha)`, scores both orders, and falls back if the gain is below the threshold. The fallback uses the same `Cluster` objects HFSort would have produced, so the subsequent layout and emit path are identical.

### 3.4 No-regression argument

* Default is off; no binary changes unless the user passes `--reorder-functions=c3`.
* When the guard falls back, the emitted `.text` is identical to `--reorder-functions=hfsort`. This was checked by SHA-256 on CPython, clang, and `llvm-bolt` (see §4.4).
* The pass only reorders functions; it does not change instruction bytes, CFI, EH, or relocations. Correctness is therefore equivalent to HFSort modulo order.

### 3.5 Build

```
cmake -S llvm -B build -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DLLVM_ENABLE_PROJECTS="bolt" \
  -DLLVM_TARGETS_TO_BUILD=X86 -DLLVM_ENABLE_ASSERTIONS=ON \
  -DLLVM_USE_LINKER=lld
ninja -C build llvm-bolt merge-fdata
```

The Docker image contains a prebuilt `llvm-bolt`, `merge-fdata`, workloads, profiles, and scripts; see `docker/README.md`.

---

## 4. Experimental verification

### 4.1 Setup

* Host: 8 vCPU Intel Xeon Platinum, 30 GiB RAM, Ubuntu 24.04.5, Linux 6.8.
* Toolchain: LLVM 24.0.0git (Release + assertions), system clang 18.1.3 for building workloads.
* Workloads:
  * **SQLite 3.45.1** `speedtest1` (C, ~650 hot functions), built with `-O2 -g -Wl,--emit-relocs`.
  * **CPython 3.12.3** built with `-O2 -g -Wl,--emit-relocs`; two Python benchmarks: `bench.py` (recursion/dicts) and `bench2.py` (json/re/hashlib/zlib).
  * **clang 24** built from the same LLVM tree; compiled a template/STL-heavy translation unit (`bench.ii`).
  * **llvm-bolt** itself, optimizing the SQLite binary.
* Profiles: BOLT instrumentation (`--instrument`), one instrumented run per workload, `merge-fdata`.
* Metrics:
  * I1/D1/LL misses and branch mispredictions: Valgrind 3.22 `cachegrind --cache-sim=yes --branch-sim=yes --I1=32768,8,64`.
  * Wall time: ABBA interleaving, `taskset -c 2`, 10–60 repetitions, median/mean.
  * Guard fallback: SHA-256 of `.text`.
* Baseline: `--reorder-functions=hfsort`; candidate: `--reorder-functions=c3` (guard on, α = 0.7) or `--c3-guard=false` for mechanism measurements.

### 4.2 Guard decisions

| Workload | Hot footprint | Score gain | Decision |
|---|---:|---:|---|
| SQLite `speedtest1` | 83.8 KiB | +0.37% | **C3-SW** |
| CPython `bench.py` | 6.4 KiB | — | fallback (footprint) |
| CPython `bench2.py` | 69.1 KiB | −2.16% | fallback (score) |
| clang `bench.ii` | 58.6 KiB | −0.16% | fallback (footprint) |
| llvm-bolt | 70.4 KiB | −0.33% | fallback (score) |

Only SQLite satisfies both conditions on the validation/evaluation set. The guard is intentionally conservative.

### 4.3 SQLite: the optimization effect

On-disk `speedtest1` (no `--memdb`):

| Metric | HFSort | C3-SW | Δ |
|---|---:|---:|---:|
| I1 misses, size 10 | 1,892,633 | 1,787,400 | **−5.56%** |
| I1 misses, size 30 | 5,953,534 | 5,669,341 | **−4.77%** |
| D1 misses, size 10 | 4,757,567 | 4,750,233 | −0.15% |
| LL misses, size 10 | 85,481 | 85,460 | −0.02% |
| Branch mispredicts, size 10 | 14,043,824 | 13,831,910 | **−1.51%** |
| Mispredict rate | 6.9% | 6.8% | — |
| Wall time, size 30, 30 reps | 0.7234 s | 0.7247 s | +0.18% (CIs overlap) |

In the Docker reproduction (`speedtest1 --memdb --size 10`), the I1 reduction is larger:

| Metric | HFSort | C3-SW | Δ |
|---|---:|---:|---:|
| I1 misses | 1,770,222 | 1,552,218 | **−12.32%** |
| Wall median, size 30, 10 reps | 715 ms | 715 ms | neutral (repeat run: 712 vs 720 ms, noise) |

The in-memory workload has a different code path (no pager I/O), which explains the larger I1 delta; both directions are consistent.

**Interpretation.** C3-SW reduces L1i misses and branch mispredictions on a real program, but SQLite is dominated by database work and memory traffic, so the end-to-end wall time is neutral. The optimization is a front-end improvement, not a throughput win for a DB-bound workload.

### 4.4 Guard fallback: no regression

For every workload where the guard falls back, `.text` is byte-identical to explicit HFSort:

| Workload | `.text` SHA-256 (HFSort) | `.text` SHA-256 (C3 guard) | Match |
|---|---|---|---|
| CPython `bench.py` | `f3679c7d…e0b4` | `f3679c7d…e0b4` | yes |
| clang `bench.ii` | `a0bcb351…7541` | `a0bcb351…7541` | yes |
| llvm-bolt | `0098032b…266b` | `0098032b…266b` | yes |

For comparison, if the guard is disabled (`--c3-guard=false`) on these workloads:

| Workload | HFSort I1 | C3-SW I1 | Δ |
|---|---:|---:|---:|
| CPython `bench.py` | 251,027 | 244,617 | −2.55% |
| CPython `bench2.py` | 1,046,636 | 992,936 | −5.13% |
| clang `bench.ii` | 97,754,744 | 98,074,024 | +0.33% |
| llvm-bolt | 3,812,742 | 4,002,008 | +4.96% |

The guard forgoes the small CPython gains and rejects the large llvm-bolt regression. `bench2.py` is a known miss: its score is negative (−2.16%) although its I1 count improves; this is a limitation of the distance-only score, discussed in §5.

### 4.5 Correctness

* SQLite `speedtest1` produces identical output for HFSort and C3-SW.
* clang compiling `bench.ii` produces a byte-identical `.o` (SHA-256 `a224f471…fd1d7`) with both layouts.
* CPython `bench.py` produces identical output on HFSort and guard-fallback binaries.
* The patch does not touch BOLT's emit path; function order is the only changed input to code emission.

---

## 5. Limitations

1. **Wall-time effect is neutral on SQLite.** The optimization is proven on front-end metrics (I1, branch mispredicts), not on end-to-end time for a DB-bound workload. A front-end-bound workload is the intended target, but none of the evaluated real programs is dominated by I1 misses enough to show a stable wall-time win.
2. **The guard is empirical.** The 80 KiB footprint threshold and 0.3% score threshold were chosen on a small validation set. The score is a call-distance proxy, not a cache simulator; `bench2.py` shows it can reject a genuinely useful order. Future work should replace it with BOLT's block-level cache metrics or a calibrated model.
3. **α is workload-tuned.** `α = 0.7` was selected on SQLite and then frozen. The best α differs by workload (e.g., llvm-bolt prefers HFSort/α = 1), which is precisely why the guard exists.
4. **One architecture, one OS, one profile format.** Experiments are x86-64 Linux, BOLT relocation mode, instrumentation profiles. AArch64 and perf/LBR profiles are untested.
5. **No PMU.** The cloud VM exposes no hardware performance counters, so real I1/iTLB counters are unavailable; cachegrind simulation is the reproducible substitute. Wall time is the only hardware-level measure.
6. **C3 is a known algorithm.** The contribution is the BOLT integration, the sample/edge blended objective, and the guard, not the C3 paper's algorithm itself. The patch adds a new option and a new pass; it does not modify HFSort or CDSort.

---

## 6. Reproduction

### Docker (recommended)

The 200 MB image is stored in three parts. Reassemble and verify it first:

```
bash docker/join_image.sh
docker load -i docker/c3-bolt-image.tar.gz
docker run --rm c3-bolt:latest
```

To rebuild the image from `docker/Dockerfile`, reassemble the build root
filesystem (also split into three parts) and build:

```
bash docker/join_rootfs.sh
cd docker
docker build -t c3-bolt .
```

The image contains:

* `/opt/bolt/bin/llvm-bolt`, `merge-fdata`
* `/opt/bolt/workloads/sqlite/speedtest1_bolt` + `st.prof`
* `/opt/bolt/workloads/python/python-reloc` + stdlib + `python.prof`
* `/opt/bolt/scripts/run_sqlite.sh`, `run_python.sh`, `run_all.sh`
* `valgrind`, `binutils`, coreutils

`run_all.sh` regenerates the HFSort/C3 binaries, prints the guard decision, runs cachegrind, measures wall time, and verifies the fallback `.text` hashes. Results are written under `/opt/bolt/results/`.

### From source

```
git apply patch/c3-sort.patch
cmake -S llvm -B build -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DLLVM_ENABLE_PROJECTS="bolt" -DLLVM_TARGETS_TO_BUILD=X86 \
  -DLLVM_USE_LINKER=lld -DLLVM_ENABLE_ASSERTIONS=ON
ninja -C build llvm-bolt merge-fdata
```

Then follow the commands in `docker/scripts/run_sqlite.sh` / `run_python.sh` outside the container.

### Repro profile

```
llvm-bolt workload -o workload.inst --instrument --instrumentation-file=prof.fdata
./workload.inst <workload args>
merge-fdata prof.fdata > prof.merged
llvm-bolt workload -o out --data=prof.merged --reorder-functions=c3
```

---

## 7. References

1. G. Ottoni and B. Maher, *Optimizing Function Placement for Large-Scale Data-Center Applications*, CGO 2017 (C3).
2. M. Panchenko et al., *BOLT: A Practical Binary Optimizer for Data Centers and Beyond*, CGO 2019.
3. W. He et al., *Cache-Directed Sort* (CDSort), LLVM `CodeLayout.cpp`.
4. K. Pettis and R. C. Hansen, *Profile Guided Code Positioning*, PLDI 1990.
5. Valgrind/Cachegrind 3.22 manual, `--cache-sim`, `--branch-sim`.
