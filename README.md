# shells

自用 Linux 服务器运维与网络调优脚本集合。各目录顶层保留当前推荐使用的稳定入口脚本，历史版本统一归档在对应目录的 `archive/` 中。

## 目录结构

```text
shells/
├── README.md
├── remnawave/
│   └── install_remnawave.sh        # Remnawave Node 一键部署脚本
├── serverstatus/
│   ├── status.sh                   # ServerStatus-Rust 管理脚本 (v1.7.6)
│   └── archive/                    # 历史版本 (v1.7.3, v1.7.5)
└── tcp-tune/
    ├── tcp-tune.sh                 # Linux TCP/qdisc 完整调优工具 (v3.9.2)
    ├── tcp-tune-lite.sh            # 轻量版 TCP 调优 + 高丢包链路加固 (v1.3.0)
    ├── tcp-tune-vless.sh           # VLESS 代理节点安全自适应调优 (v3.3.0)
    ├── tcp-tune-cleanup.sh         # 旧版 tcp-tune 独立清理工具 (v1.0.1)
    └── archive/                    # 历史版本 (12 个)
```

## 脚本一览

| 目录 | 脚本 | 当前版本 | 用途说明 |
| --- | --- | --- | --- |
| `remnawave` | `install_remnawave.sh` | - | Debian/Ubuntu 自动安装 Docker 并部署 `remnawave-node` |
| `serverstatus` | `status.sh` | v1.7.6 | ServerStatus-Rust 服务端/客户端安装、配置、升级、备份与恢复 |
| `tcp-tune` | `tcp-tune.sh` | v3.9.2 | 吞吐导向的完整 TCP/qdisc 调优助手（BBR/FQ/CAKE/自适应整形/诊断/回滚） |
| `tcp-tune` | `tcp-tune-lite.sh` | v1.3.0 | 轻量版调优：BBR + FQ + BDP 缓冲上限 + 高丢包/高延迟代理链路加固 |
| `tcp-tune` | `tcp-tune-vless.sh` | v3.3.0 | 面向 VLESS/TCP 代理节点的安全自适应调优脚本 |
| `tcp-tune` | `tcp-tune-cleanup.sh` | v1.0.1 | 独立清理旧版 `tcp-tune` 配置、systemd 服务与备份残留 |

---

## 快速使用

以下示例均基于本仓库 `main` 分支（`https://raw.githubusercontent.com/poiiwe/shells/main/`）。交互式脚本建议先下载到本地再运行，方便使用菜单和命令行参数。

### 1. Remnawave Node 安装

适用系统：Debian / Ubuntu。

```bash
# 交互式安装
curl -fsSL https://raw.githubusercontent.com/poiiwe/shells/main/remnawave/install_remnawave.sh | bash

# 传参安装
curl -fsSL https://raw.githubusercontent.com/poiiwe/shells/main/remnawave/install_remnawave.sh | bash -s -- -s "你的SECRET_KEY"

# 环境变量方式
SECRET_KEY="你的SECRET_KEY" curl -fsSL https://raw.githubusercontent.com/poiiwe/shells/main/remnawave/install_remnawave.sh | bash
```

### 2. ServerStatus-Rust 管理 (`status.sh`)

```bash
curl -fsSLO https://raw.githubusercontent.com/poiiwe/shells/main/serverstatus/status.sh

# 常用操作
bash status.sh -i -c              # 交互安装 Client
bash status.sh -i -c 'URI'        # 一键安装 Client
bash status.sh -i -s              # 安装 Server
bash status.sh -rc                # 修改 Client 配置
bash status.sh -up -c             # 升级 Client（-s 服务端 / -a 全部）
bash status.sh -b -a              # 备份全部
bash status.sh -rs -a             # 恢复最近一次备份
bash status.sh -un -c             # 卸载 Client
```

### 3. TCP 网络调优 (`tcp-tune/`)

#### 完整版 (`tcp-tune.sh`, v3.9.2)

适合需要完整菜单、多模式切换（`throughput` / `balanced` / `latency` / `cake` / `adaptive`）、连接诊断及回滚能力的服务器。

v3.7.0 的 BBR + FQ 模式默认给 fq 加上每流 pacing 上限（`auto` = 瓶颈带宽的 96%，可用 `--fq-maxrate-mbps off|N` 调整），把 BBR 的探测突发先排在本机 fq 队列中，减少晚高峰端口 policer 直接丢包导致的重传；fq 哈希桶随连接队列规模自动放大。

v3.8.0 新增 `iperf3` 子命令：服务端临时启动 iperf3 server，打印家中客户端的测速命令并读取 JSON 结果；向导和快速优化也支持在“手动输入 / iperf3 实测”中选择带宽来源。

v3.9.0 将 iperf3 改为**多线程测容量 + 单线程测单流**两阶段：先用 `-P 8 -R`（`--iperf3-streams` 可调）求带宽容量，再用 `-P 1 -R` 作单流基准，按多线程容量重算 BDP/缓冲/FQ pacing；当单线程/多线程低于 80% 时自动将 `CURVE` 提高到 1.0 优先单流窗口（显式 `--curve` 不会被覆盖）。

v3.9.1 在交互流程中增加 iperf3 测试方式选择：可以选“仅单线程”（一轮完成），或“单线程 + 多线程”（默认，多线程测容量后单线程测单流）；非交互可用 `--iperf3-mode single|both` 指定。

v3.9.2 将 iperf3 临时服务端默认端口从 5201 改为不常见的 28443，降低与常见服务或默认 iperf3 端口冲突的概率；仍可用 `--iperf3-port N` 覆盖。

```bash
# 远程管道非交互一键优化（无需先下载文件）
curl -fsSL https://raw.githubusercontent.com/poiiwe/shells/main/tcp-tune/tcp-tune.sh \
  | sudo bash -s -- auto --resolve-conflicts --nic-tune

# 下载到本地使用（支持菜单、安装 tcp-tune 命令与模式切换）
curl -fsSLO https://raw.githubusercontent.com/poiiwe/shells/main/tcp-tune/tcp-tune.sh

sudo bash tcp-tune.sh                                          # 打开交互式主菜单
sudo bash tcp-tune.sh auto                                     # 非交互一键优化（全自动默认参数）
sudo bash tcp-tune.sh setup --mbps 1000 --rtt-ms 180 \
  --resolve-conflicts --nic-tune --yes                         # 非交互应用并安装 tcp-tune 命令
sudo bash tcp-tune.sh switch --fq-maxrate-mbps 480 --yes       # 手动指定 FQ 每流 pacing 上限（Mbps）
sudo bash tcp-tune.sh iperf3                                  # 多线程+单线程 iperf3 实测，按数据调优
bash tcp-tune.sh status                                        # 查看当前状态
bash tcp-tune.sh diagnose --test-port 5858                     # 测速期间诊断连接瓶颈
sudo bash tcp-tune.sh restore --yes                            # 撤销最近一次配置
sudo bash tcp-tune.sh uninstall --dry-run                      # 预览卸载计划
sudo bash tcp-tune.sh uninstall --yes                          # 恢复初始配置（保留命令与备份）
sudo bash tcp-tune.sh uninstall --purge --yes                  # 彻底卸载（含命令与备份）
```

#### 轻量版 (`tcp-tune-lite.sh`, v1.3.0)

仅调整 BBR + FQ、基于 BDP 的缓冲上限及高丢包代理链路加固参数，保持系统其余默认项最小改动。

```bash
curl -fsSLO https://raw.githubusercontent.com/poiiwe/shells/main/tcp-tune/tcp-tune-lite.sh

sudo bash tcp-tune-lite.sh                                     # 打开交互式菜单
bash tcp-tune-lite.sh preview --mbps 500 --rtt-ms 260          # 仅预览参数
sudo bash tcp-tune-lite.sh apply --mbps 500 --rtt-ms 260       # 应用调优
bash tcp-tune-lite.sh status                                   # 查看状态
sudo bash tcp-tune-lite.sh restore                             # 回滚最近一次修改
sudo bash tcp-tune-lite.sh purge                               # 清理旧版配置与残留服务
```

#### VLESS 节点版 (`tcp-tune-vless.sh`, v3.3.0)

```bash
curl -fsSLO https://raw.githubusercontent.com/poiiwe/shells/main/tcp-tune/tcp-tune-vless.sh

sudo bash tcp-tune-vless.sh --dry-run                          # 预览不写入
sudo bash tcp-tune-vless.sh                                    # 交互应用
sudo bash tcp-tune-vless.sh --rollback                         # 回滚配置
```

#### 旧版独立清理工具 (`tcp-tune-cleanup.sh`, v1.0.1)

用于从完整版 `tcp-tune` 迁移到轻量版前，安全清理旧配置与 systemd 服务：

```bash
curl -fsSLO https://raw.githubusercontent.com/poiiwe/shells/main/tcp-tune/tcp-tune-cleanup.sh

sudo bash tcp-tune-cleanup.sh --dry-run                        # 预览清理计划
sudo bash tcp-tune-cleanup.sh                                  # 确认后执行清理
```

---

## 版本归档说明

整理后的入口脚本与原版本文件对应关系如下：

- `serverstatus/status.sh` ← 原 `serverstatus/status_v1.7.6.sh`
- `tcp-tune/tcp-tune.sh` ← 原 `tcp-tune/tcp-tune_v3.6.3.sh`（原 v3.0.0 已归档为 `tcp-tune/archive/tcp-tune_v3.0.0.sh`）
- `tcp-tune/tcp-tune-lite.sh` ← 原 `tcp-tune/tcp-tune-lite-new.sh`（原 v1.2.1 已归档为 `tcp-tune/archive/tcp-tune-lite_v1.2.1.sh`）
- `tcp-tune/tcp-tune-vless.sh` ← 原 `tcp-tune/tcp-tune-v3.3.sh`

其余历史版本均保留在各目录的 `archive/` 文件夹中，便于需要时查阅对比。
