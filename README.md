# C3-SW：面向 LLVM BOLT 的样本加权调用链聚类

本仓库包含一个新的 BOLT 函数布局优化、对应 patch、可复现的 Docker 镜像以及实验数据。

## 是什么

BOLT `main` 使用 HFSort / CDSort / Pettis–Hansen 进行函数布局。本项目新增
**C3-SW**，一种适配 BOLT post-link profile 的调用链聚类（C3）实现：

* 有向调用链聚类，使用样本 / 边权混合密度（默认 `α = 0.7`）；
* 收益护栏：当热代码足迹低于 80 KiB，或预估局部性收益低于 0.3% 时，回退到 HFSort；
* 通过 `--reorder-functions=c3` 控制，默认关闭。

在真实负载 SQLite 3.45.1 `speedtest1` 上，C3-SW 将磁盘工作负载（size 30/10）的
L1i misses 降低 4.8–5.6%，在 `--memdb` 配置下降低 12.3%，并减少 1.5% 的分支误预测
（相对 HFSort）。墙钟时间为中性（SQLite 不是 front-end bound）。在 CPython、clang 和
`llvm-bolt` 上，护栏会回退到 HFSort，`.text` 与 HFSort 逐字节相同。

## 目录结构

```
patch/c3-sort.patch          LLVM patch（5 个文件，+318 行）
DESIGN.md                    问题 / 设计 / 实现 / 实验 / 局限性
docker/c3-bolt-image.tar.gz.part-*  预构建镜像，切成 3 片（GitHub 100 MB 限制）
docker/join_image.sh         合并并校验镜像
docker/Dockerfile            可复现镜像定义（FROM scratch）
docker/rootfs.tar.gz.part-*  Dockerfile 重建用 root filesystem，切成 3 片
docker/join_rootfs.sh        合并并校验 root filesystem
docker/scripts/              宿主机侧复现脚本
results/                     原始宿主机和 Docker 实验日志
```

## 快速开始（Docker）

```bash
bash docker/join_image.sh
docker load -i docker/c3-bolt-image.tar.gz
docker run --rm c3-bolt:latest
```

`join_image.sh` 会拼接 3 个分片并校验结果的 SHA-256。项目服务器上也保留了未分片的完整镜像。

容器会打印护栏决策、cachegrind I1 数据、墙钟时间，以及回退分支的 `.text` 哈希。
结果写在 `/opt/bolt/results/`。

## 重建 Docker 镜像

`Dockerfile` 需要构建用的 root filesystem，它也以 3 个分片保存。构建前先合并：

```bash
bash docker/join_rootfs.sh
cd docker
docker build -t c3-bolt .
```

## 应用 patch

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

基线版本：LLVM `main` `50f170b75e5046559819b638cb31fc2184affe08`
（2026-12-04，24.0.0git）。

## 关键结果

| 负载 | 决策 | I1 misses（HFSort → C3-SW） | 墙钟时间 |
|---|---|---:|---:|
| SQLite `speedtest1`，size 10 | **C3-SW** | 1,892,633 → 1,787,400（−5.56%） | 中性 |
| SQLite `speedtest1`，size 30 | **C3-SW** | 5,953,534 → 5,669,341（−4.77%） | 0.7234 → 0.7247 s（+0.18%，CI 重叠） |
| SQLite `speedtest1 --memdb`，size 10（Docker） | **C3-SW** | 1,770,222 → 1,552,218（−12.32%） | ≈715 ms（中性） |
| CPython `bench.py` | 回退 | 251,027 → 251,027（代码未改变） | — |
| clang `bench.ii` | 回退 | 97,754,744 → 97,754,744（代码未改变） | — |
| llvm-bolt | 回退 | 3,812,742 → 3,812,742（代码未改变） | — |

在 CPython、clang 和 `llvm-bolt` 上，回退分支的 `.text` 与显式指定 HFSort 时 SHA-256 完全一致。

## 局限性

收益体现在前端指标（L1i misses、分支误预测）；SQLite 负载受内存 / 数据库操作限制，
端到端墙钟时间为中性。护栏是保守且经验性的；`bench2.py` 是已知的 score 模型误判案例。
详见 `DESIGN.md` §5。
