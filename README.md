# C3-SW: Sample-Weighted Call-Chain Clustering for LLVM BOLT

This repository contains a new BOLT function-placement optimization, its patch, a
reproducible Docker image, and the experimental data.

## What it is

BOLT `main` places functions with HFSort/CDSort/Pettis–Hansen. This project adds
**C3-SW**, a Call-Chain Clustering (C3) implementation adapted to BOLT's
post-link profile:

* directed call-chain clustering with a sample/edge blended density
  (`α = 0.7` by default);
* a profit guard that falls back to HFSort when the hot footprint is below
  80 KiB or the estimated locality gain is below 0.3%;
* controlled by `--reorder-functions=c3`, off by default.

On SQLite 3.45.1 `speedtest1` (a real workload), C3-SW reduces L1i misses by
4.8–5.6% on the on-disk workload (size 30/10) and by 12.3% in the `--memdb`
configuration, plus 1.5% fewer branch mispredictions versus HFSort. Wall time is
neutral (SQLite is not front-end bound). On CPython, clang, and `llvm-bolt`, the
guard falls back and `.text` is byte-identical to HFSort.

## Contents

```
patch/c3-sort.patch          LLVM patch (5 files, +318 lines)
DESIGN.md                    problem / design / implementation / experiments / limitations
docker/c3-bolt-image.tar.gz.part-*  prebuilt image, split into 3 parts (GitHub 100 MB limit)
docker/join_image.sh         reassemble and verify the image
docker/Dockerfile            reproducible image definition (FROM scratch)
docker/rootfs.tar.gz.part-*  root filesystem for Dockerfile rebuild, split into 3 parts
docker/join_rootfs.sh        reassemble and verify the root filesystem
docker/scripts/             host-side reproduction scripts
results/                     raw host and Docker experiment logs
```

## Quick start (Docker)

```bash
bash docker/join_image.sh
docker load -i docker/c3-bolt-image.tar.gz
docker run --rm c3-bolt:latest
```

`join_image.sh` concatenates the three parts and verifies the SHA-256 of the
result. The image is also available unsplit on the project server.

The container prints the guard decision, cachegrind I1 numbers, wall time, and
the fallback `.text` hashes. Results are written under `/opt/bolt/results/`.

## Rebuild the Docker image

The `Dockerfile` needs the build root filesystem, which is also kept in three
parts. Reassemble it before building:

```bash
bash docker/join_rootfs.sh
cd docker
docker build -t c3-bolt .
```

## Apply the patch

```bash
git apply patch/c3-sort.patch
cmake -S llvm -B build -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DLLVM_ENABLE_PROJECTS="bolt" \
  -DLLVM_TARGETS_TO_BUILD=X86 \
  -DLLVM_USE_LINKER=lld \
  -DLLVM_ENABLE_ASSERTIONS=ON
ninja -C build llvm-bolt merge-fdata
```

Base revision: LLVM `main` `50f170b75e5046559819b638cb31fc2184affe08`
(2026-12-04, 24.0.0git).

## Key results

| Workload | Decision | I1 misses (HFSort → C3-SW) | Wall time |
|---|---|---:|---:|
| SQLite `speedtest1`, size 10 | **C3-SW** | 1,892,633 → 1,787,400 (−5.56%) | neutral |
| SQLite `speedtest1`, size 30 | **C3-SW** | 5,953,534 → 5,669,341 (−4.77%) | 0.7234 → 0.7247 s (+0.18%, CIs overlap) |
| SQLite `speedtest1 --memdb`, size 10 (Docker) | **C3-SW** | 1,770,222 → 1,552,218 (−12.32%) | ≈715 ms (neutral) |
| CPython `bench.py` | fallback | 251,027 → 251,027 (no code change) | — |
| clang `bench.ii` | fallback | 97,754,744 → 97,754,744 (no code change) | — |
| llvm-bolt | fallback | 3,812,742 → 3,812,742 (no code change) | — |

Fallback `.text` is SHA-256-identical to explicit HFSort on CPython, clang, and
`llvm-bolt`.

## Limitations

The gain is on front-end metrics (L1i misses, branch mispredictions); end-to-end
wall time is neutral on the SQLite workload because it is memory/DB bound. The
guard is conservative and empirical; `bench2.py` is a known score-model miss.
See `DESIGN.md` §5 for details.
