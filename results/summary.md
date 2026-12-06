# Experimental data summary

Base: LLVM main `50f170b75e5046559819b638cb31fc2184affe08` (2026-12-04).
Metric: Valgrind Cachegrind 3.22, `--cache-sim=yes --branch-sim=yes --I1=32768,8,64`.
Wall time: ABBA, `taskset -c 2`, median/mean.

## Guard decisions

| Workload | Hot footprint | Score gain | Decision |
|---|---:|---:|---|
| SQLite `speedtest1` | 83.8 KiB | +0.37% | C3-SW |
| CPython `bench.py` | 6.4 KiB | — | fallback (footprint) |
| CPython `bench2.py` | 69.1 KiB | −2.16% | fallback (score) |
| clang `bench.ii` | 58.6 KiB | −0.16% | fallback (footprint) |
| llvm-bolt | 70.4 KiB | −0.33% | fallback (score) |

## SQLite: C3-SW active

| Metric | HFSort | C3-SW | Δ |
|---|---:|---:|---:|
| I1 misses, size 10 | 1,892,633 | 1,787,400 | −5.56% |
| I1 misses, size 30 | 5,953,534 | 5,669,341 | −4.77% |
| D1 misses, size 10 | 4,757,567 | 4,750,233 | −0.15% |
| LL misses, size 10 | 85,481 | 85,460 | −0.02% |
| Branch mispredicts, size 10 | 14,043,824 | 13,831,910 | −1.51% |
| Mispredict rate, size 10 | 6.9% | 6.8% | — |
| Wall mean, size 30, 30 reps | 0.7234 s | 0.7247 s | +0.18% (CIs overlap) |

Docker reproduction (`--memdb --size 10`):

| Metric | HFSort | C3-SW | Δ |
|---|---:|---:|---:|
| I1 misses | 1,770,222 | 1,552,218 | −12.32% |
| Wall median, size 30, 10 reps | 715 ms | 715 ms | neutral (repeat: 712 vs 720 ms) |

## Guard fallback: no regression

`.text` SHA-256:

| Workload | HFSort | C3 guard | Match |
|---|---|---|---|
| CPython `bench.py` | `f3679c7d61f990403c1d45634dea345fb7a1c5bd0505aafe65321e735079e0b4` | same | yes |
| clang `bench.ii` | `a0bcb351690f3e3914a427dd473b33a12a46fc8d8e9661dc0fc96d5ad3f17541` | same | yes |
| llvm-bolt | `0098032bec993b69ff00dcee60dc055fcd35607d44c655c3817dbd78e314266b` | same | yes |

Forced C3 (`--c3-guard=false`, α = 0.7) on fallback workloads:

| Workload | HFSort I1 | C3-SW I1 | Δ |
|---|---:|---:|---:|
| CPython `bench.py` | 251,027 | 244,617 | −2.55% |
| CPython `bench2.py` | 1,046,636 | 992,936 | −5.13% |
| clang `bench.ii` | 97,754,744 | 98,074,024 | +0.33% |
| llvm-bolt | 3,812,742 | 4,002,008 | +4.96% |

## Correctness

* SQLite `speedtest1` output identical for HFSort/C3-SW.
* clang `bench.ii` object SHA-256 `a224f471b514102484cb751691921bd62416b5804344fbd53a6321c4556fd1d7` for both layouts.
* CPython `bench.py` output identical on HFSort and guard-fallback binaries.

## Raw logs

`results/host/` contains the guard logs and cachegrind logs.
`results/docker/report.log` contains the container run.
