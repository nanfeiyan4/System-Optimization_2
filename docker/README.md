# C3-SW Docker image

The image contains a prebuilt `llvm-bolt`/`merge-fdata` (LLVM 24.0.0git), the
SQLite and CPython workloads, their BOLT profiles, the experiment scripts, and
`valgrind`/`binutils` for cachegrind and `.text` hashing.

The 200 MB image is stored in three `<100 MB` parts; `join_image.sh`
reassembles and SHA-256-verifies it.

## Load and run

```bash
bash join_image.sh
docker load -i c3-bolt-image.tar.gz
docker run --rm c3-bolt:latest
```

Or run one workload (the explicit command overrides the entrypoint):

```bash
docker run --rm c3-bolt:latest /opt/bolt/scripts/run_sqlite.sh
docker run --rm c3-bolt:latest /opt/bolt/scripts/run_python.sh
```

## Contents

```
/opt/bolt/bin/llvm-bolt
/opt/bolt/bin/merge-fdata
/opt/bolt/workloads/sqlite/speedtest1_bolt
/opt/bolt/workloads/sqlite/st.prof
/opt/bolt/workloads/python/python-reloc
/opt/bolt/workloads/python/lib/python3.12/...
/opt/bolt/workloads/python/python.prof
/opt/bolt/workloads/python/bench.py
/opt/bolt/scripts/run_sqlite.sh
/opt/bolt/scripts/run_python.sh
/opt/bolt/scripts/run_all.sh
```

`run_sqlite.sh` generates HFSort and C3-SW binaries, checks the guard, runs
cachegrind (`--cache-sim=yes --I1=32768,8,64`), and measures wall time.
`run_python.sh` verifies that the guard falls back and that `.text` is
byte-identical to HFSort.

## Rebuild from source

The patch is in `../patch/c3-sort.patch`. To rebuild the image from scratch:

```bash
docker build -t c3-bolt -f Dockerfile .
```

`Dockerfile` uses `rootfs.tar.gz` (an Ubuntu 24.04 minimal root filesystem with
the binaries and workloads) so the build does not need network access.
