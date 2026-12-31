#!/usr/bin/env bash
# tcp-tune.sh - throughput-oriented Linux TCP/qdisc tuning assistant
# License: MIT
#
# v3.6.5:
# · 收紧 TCP 缓冲窗口上限，抑制跨境/限速（Policer）线路上的 BBR 突发超发与高重传：
#   - 大幅下调各场景 BDP 倍率并区分接收/发送上限（发送端无 50% skb 折算且直接决定本机突发注入量）：
#     streaming 默认由 5.5×BDP（≤256MiB）收紧为 接收 2.2×BDP（≤64MiB）/ 发送 1.7×BDP（≤48MiB）；
#     balanced 收紧至 ≤32MiB，latency 收紧至 ≤16MiB，bulk 收紧至 ≤96MiB/64MiB。
#   - 新增按内存容量分档的单连接上限（≤512M:16/12MiB、1G:32/24MiB、2G:48/36MiB、4G:64/48MiB、8G+:96/64MiB），并适度收紧全局 tcp_mem 占用。
#   - 新增 `--max-buffer-mib N`（或 `auto`），支持在重度限速/丢包线路上显式手动封顶单连接缓冲（如 24 或 32 MiB）。
#   - 收紧 `sch_fq` 初始突发量子（`initial_quantum` 由 24×MTU 降至 10~13×MTU）与单流包队列上限，减少新流起速突发丢包；非交互零参数 `auto` 默认带宽由 1000 Mbps 下调至更稳健的 500 Mbps。
# v3.9.2:
# · iperf3 临时服务端默认端口由 5201 改为不常见的 28443，降低与常见服务/默认 iperf3 冲突；
#   `--iperf3-port N` 仍可覆盖，帮助与示例（含 diagnose --test-port）同步更新。
# v3.9.1:
# · iperf3 交互流程增加测试方式选择：
#   - 可选「仅单线程」（-P 1，一轮完成）或「单线程 + 多线程」（-P 8 测容量再 -P 1 测单流，默认）；
#   - both 模式沿用多线程容量/单线程基准；仅单线程模式明确提示并用单线程吞吐作为带宽输入；
#   - 新增 `--iperf3-mode both|single` 供非交互/脚本默认选择（交互时仍会询问，默认沿用该值）。
# v3.9.0:
# · 单线程 iperf3 不再被当作“带宽上限”：改为多线程测容量 + 单线程测单流可达速度：
#   - `iperf3` 子命令依次用 `-P 8`（--iperf3-streams 2-64 可调）和 `-P 1` 做两轮 -R 测速；
#     多线程吞吐（或两者较大值）作为带宽容量重算 BDP/窗口/FQ pacing，单线程值只作单流基准。
#   - 单线程/多线程低于 80% 且未显式 --curve 时，自动将缓冲/队列倍率 CURVE 提到 1.0 优先单流窗口。
#   - `--iperf3-result FILE` 可重复指定；按 JSON 的 num_streams 自动归为多线程/单线程结果。
# v3.8.0:
# · 新增 iperf3 单线程实测调优与交互式带宽来源选择：
#   - 新增 `iperf3` 子命令：服务端临时启动 `iperf3 -s --one-off -J`，打印家中客户端执行的
#     单线程命令 `iperf3 -c HOST -p PORT -t 10 -P 1 -R`，等待一次测速后读取 JSON 吞吐，并进入
#     方案预览/确认/应用流程；`--iperf3-result FILE` 可直接读取已有 iperf3 -J JSON（不启动服务端）。
#   - 向导与快速优化的带宽输入改为“手动输入 / iperf3 单线程实测”选项；主菜单新增第 10 项。
#   - 交互式 quick 预览后进入与向导一致的选项复核菜单，可继续修改带宽/RTT/模式/高级项；
#   - 新增 `--iperf3-port/-host/-wait`；解析优先采用接收侧 goodput，否则采用发送侧吞吐；
#     实测值四舍五入到 1-100000 Mbps，并在确认前明确提示它只是当前条件下的观察值而非线路容量。
# v3.7.0:
# · 面向晚高峰/限速线路的 BBR+FQ 抗重传与单流优化：
#   - 新增 fq 每流 pacing 上限（默认 auto = 瓶颈带宽 96%，--fq-maxrate-mbps 可改或 off）：
#     用本机 fq 排队吸收 BBR 的 2.77× Startup / 1.25× 探测突发，避免撞端口或云厂商 policer
#     的硬上限后被随机丢包；仅约束单流 pacing，仍是 BBR + FQ + 不整形。
#   - fq 哈希桶按 BACKLOG 放大到 2 的幂（1024–16384），降低晚高峰高并发代理的流哈希碰撞。
#   - 预览展示 pacing 上限/占比/桶数；该设置随 INPUT_STATE_FILE 保存并在 switch 时复用。
#   - 说明：Linux 5.15–6.12 在启用 pacing 时 TSQ 按 pacing_rate>>10 自算，不采用
#     tcp_limit_output_bytes，因此 BBR+FQ 压重传的重点放在 fq maxrate 而非继续压 TSQ。
# v3.6.6:
# · 修复诊断与无基线卸载的收尾问题，并补齐兼容性/显示细节：
#   - diagnose 的 rwnd/sndbuf 提示恢复连接端点：兼容 `ss -H ... state established` 省略 State 列（4 列）的输出；
#   - 无基线兜底卸载因非本工具配置或自定义 class/filter 跳过清理时返回失败并保留备份，不再误报“卸载清理完成”；
#   - `--dry-run install` 与其它预览一致不再要求 root；RTT 预览补充抖动；修正配置注释中 `average=n/ams`；
#   - 支持 NO_COLOR 环境变量；`human_bytes` 在小于 1 KiB 时显示 B；
#   - 关联数组判空改用参数展开（不再依赖 Bash 4.2 专属 `[[ -v ]]`），并在启动时明确提示 Bash 4.2+ 要求。
# v3.6.4:
# · 优化 TCP 缓存参数数值模型：
#   - 为所有场景（含 bulk/balanced/latency）引入明确单连接硬上限与分档全局 tcp_mem 预算，避免大内存主机溢出或过度占用。
#   - 缓冲区上限统一按 1 MiB 边界对齐（极小内存按 256 KiB），并按场景设定合理下限（latency 1MiB / balanced 2MiB / streaming&bulk 4MiB）。
#   - 初始缓冲（tcp_rmem/tcp_wmem 中间值）改为按内存与场景分档（128K-512K / 16K-128K），避免小内存高并发 VPS 触发 tcp_mem 内存压力。
#   - 修正 tcp_limit_output_bytes（TSQ）按瓶颈线速约 1-2ms 推算（128K-1MiB），不再错误乘以远端 RTT 放大至 16MiB。
#   - 收紧 optmem_max（64K-256K）并对齐 qdisc memory_limit；保留两位小数 --curve 精度；预览与 status 增加 tcp_rmem/tcp_wmem 及倍率告警。
# · 完善非交互一键模式与帮助文档：
#   - 新增 `auto` 子命令与 `--non-interactive` 参数，支持省略子命令直接传参（如 `sudo bash tcp-tune.sh --yes`）及管道一键运行。
#   - 非交互 `auto`/`quick`/`setup` 未指定带宽时自动检测网卡速率或默认 1000 Mbps；未指定 RTT 时依次测移动/电信，ICMP 不可达时安全回退 150 ms（显式 `--rtt-line`/`--rtt-host` 仍严格校验）。
#   - 支持参数与子命令任意顺序组合，彻底消除 `--yes`/`--non-interactive` 下的残留交互提示；重构 `--help` 分组说明与实战示例。
# · 完善卸载功能：
#   - 支持 `uninstall --dry-run` 预览、`--remove-cli` 移除 `/usr/local/sbin/tcp-tune`、`--purge` 彻底清理命令与备份，交互模式提供分层卸载选项。
#   - 缺少或损坏 baseline 时自动提供安全兜底卸载（停用/移除服务与配置、保留吸收的非管理 sysctl、先重载 sysctl 并回退 default_qdisc 再清除 CAKE/FQ 队列与 RPS）。
#   - 修复 Debian 13 (iproute2-6.15) 回放 `fq` 默认 `weights`/`bands/priomap` 报错问题，并支持从已有快照 `qdisc.txt` 自动重建兼容回放脚本。
#   - 修复预览阶段未提示 `/etc/sysctl.d` 冲突文件（含后置覆盖文件）、卸载/回滚残留 unit 启用链接、基线含旧版 tcp-tune 被误还原及后续 `--resolve-conflicts` 删除文件漏恢复等问题。
# v3.6.3:
# · 修复自适应调速命令缺少 qdisc 类型 `cake`，导致 `tc qdisc change` 必然失败的问题。
# · 修复 qdisc 回滚回放：`cake` 的 `bandwidth unlimited` 归一化为 `unlimited`，剥离 `limit`/`flow_limit` 的 `p` 与 `quantum`/`initial_quantum` 的 `b` 显示后缀，修复默认 `mq 0:` 根队列句柄变化导致 `parent :N` 失败。
# · 修复 `--cake-rate-mbps` 与默认 `SHAPE_REQUEST=off` 必然冲突，以及 `switch` 覆盖旧 `CAKE_RATE_MBPS` 失败或被静默忽略的问题；统一参数从左到右覆盖语义。
# · 修复 `--resolve-conflicts` 处理符号链接（如 Debian/Ubuntu 的 `/etc/sysctl.d/99-sysctl.conf -> ../sysctl.conf`）时先删目标导致断链读取失败的问题。
# · 修复 `audit_sysctl_sources` 在 `find_conflicts` 前读取空 `READONLY_CONFLICTS` 的顺序问题，以及把被同名覆盖的系统 `sysctl.d` 文件误报为孤儿文件的问题。
# · 修复 `apply_config` 自动 `cake` 降级 `fq` 时误用 `set_mode throughput` 覆盖用户 `--cc`/`--profile` 及已适配 `netdev_budget_usecs` 的问题。
# · 修复开机重放/自适应脚本未创建 `/run/lock` 目录且开机重放遇锁静默退出的问题；自适应控制器改为无 `source` 安全解析与原子状态写入。
# · 修复主菜单重复进入向导/快速优化时的会话状态残留；`setup` 先应用成功再安装 CLI（保留管道运行预检）。
# · 修复 `LC_NUMERIC` 区域设置下小数点解析风险；支持含 `-`/`/` 及 `sysctl.d(5)` `-` 前缀的键；`diagnose` 标注受限连接对端地址；抽取复用函数减少重复扫描与子进程。
# v3.6.2:
# · TCP 累计计数保留十进制文本，避免科学计数法与 awk %d 截断。
# · 自适应状态归一化十进制；空样本安全跳过，零流量基线不反复初始化。
# · latest/baseline 备份指针纳入事务快照，失败时同步恢复。
# · diagnose 区分空连接结果，并提示对端接收窗口/本地发送缓冲限制及瞬时估算。
# · 明确自动调节与显式 socket 缓冲的差异；补齐大计数、窗口、MSS 与控制器回归。
# v3.6.1:
# · 单流缓冲策略合并到默认 streaming 场景；single 仅作为旧参数兼容别名。
# · 状态检查与备份选择在锁内复核，避免并发切换/恢复使用过期状态。
# · status 复用 sysctl 文件与连接快照，减少重复扫描。
# · 主菜单直接提供单线程入口；--version 显示版本和实际运行文件。
# · diagnose --test-port 按测速端口筛选，并检查旧调优参数与实际连接限制。
# v3.6.0:
# · single 单线程优先：BBR + FQ + 不整形，增加有界的自动调节缓冲预算。
# · 自适应增加 throughput / balanced 重传策略，吞吐策略允许少量重传并更快回升。
# · diagnose 显示窗口、内存压力和现有 TCP 连接；优化效果须同端点实测核验。
# v3.5.1:
# · 保留单节点 quick / setup / install；移除远程节点与 SSH 批量管理。
# · --mbps 简写、--dry-run 预览、菜单独立切换队列/拥塞控制/整形。
# · 交互数字输入就地重试；支持单节点非交互执行。
# v3.4.0:
# · 默认 BBR + FQ + 不整形；支持 throughput/balanced/latency/cake/adaptive 预设。
# · switch 与菜单可复用链路参数切换模式；参数按命令行从左到右覆盖。
# · 显式清除 CAKE/FQ 旧限速、RPS 与场景参数；旧调速服务在切换前停止。
# · 记录原文件、实时 sysctl、队列参数、RPS、offload 和服务状态；失败/信号回滚。
# · flock 避免切换、开机重放和自适应控制器并发；自适应模式需要 systemd。
# · RTT 移动 120.222.50.77 / 电信 60.235.1.202 / 自定义 / 手动。
# · 仅自动接管可完整回放的普通队列；CAKE 内部 class 不当作自定义 class。
# · 实际算法依赖内核；BBR 不可用时默认报错，--cc auto 可选择自动降级。
#

set -Eeuo pipefail
IFS=$'\n\t'

# 关联数组 / local -A 需要 Bash 4.2+；先给出可读提示，避免旧版 shell
# 在解析或执行后续函数时才报出难以理解的语法/invalid option 错误。
if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 2) )); then
  printf 'tcp-tune.sh 需要 Bash 4.2 或更高版本（当前：%s）\n' "$BASH_VERSION" >&2
  exit 1
fi

VERSION="3.9.2"
SCRIPT_SOURCE="${BASH_SOURCE[0]:-}"
CLI_FILE="/usr/local/sbin/tcp-tune"
CONFIG_FILE="/etc/sysctl.d/99-tcp-tune.conf"
MODULE_FILE="/etc/modules-load.d/99-tcp-tune.conf"
LEGACY_RUNTIME_FILE="/usr/local/libexec/tcp-tune-runtime"
LEGACY_SERVICE_FILE="/etc/systemd/system/tcp-tune-runtime.service"
QDISC_RUNTIME_FILE="/usr/local/libexec/tcp-tune-qdisc"
QDISC_SERVICE_FILE="/etc/systemd/system/tcp-tune-qdisc.service"
QDISC_SERVICE_NAME="tcp-tune-qdisc.service"
ADAPT_RUNTIME_FILE="/usr/local/libexec/tcp-tune-adapt"
ADAPT_SERVICE_FILE="/etc/systemd/system/tcp-tune-adapt.service"
ADAPT_TIMER_FILE="/etc/systemd/system/tcp-tune-adapt.timer"
ADAPT_SERVICE_NAME="tcp-tune-adapt.service"
ADAPT_TIMER_NAME="tcp-tune-adapt.timer"
MANAGED_UNITS=("$ADAPT_TIMER_NAME" "$ADAPT_SERVICE_NAME" "$QDISC_SERVICE_NAME" "tcp-tune-runtime.service")
ADAPT_STATE_DIR="/var/lib/tcp-tune"
ADAPT_STATE_FILE="/var/lib/tcp-tune/adapt.state"
BACKUP_ROOT="/var/backups/tcp-tune"
INPUT_STATE_FILE="/var/lib/tcp-tune/settings.conf"
MUTATION_LOCK_FILE="/run/lock/tcp-tune.lock"
SYS_NET_DIR="/sys/class/net"
TRANSACTION_ACTIVE=0
CURRENT_BACKUP_DIR=""
MODE_REQUEST="throughput"
MANAGED_KEYS=(net.core.default_qdisc net.ipv4.tcp_congestion_control
  net.core.rmem_max net.core.wmem_max net.ipv4.tcp_rmem net.ipv4.tcp_wmem
  net.ipv4.tcp_moderate_rcvbuf net.ipv4.tcp_window_scaling net.ipv4.tcp_limit_output_bytes
  net.ipv4.tcp_mem net.core.optmem_max net.core.netdev_max_backlog net.core.netdev_budget
  net.core.netdev_budget_usecs net.core.somaxconn net.ipv4.tcp_max_syn_backlog
  net.core.rps_sock_flow_entries net.ipv4.tcp_mtu_probing net.ipv4.tcp_fastopen
  net.ipv4.tcp_sack
  net.ipv4.tcp_keepalive_time net.ipv4.tcp_keepalive_intvl net.ipv4.tcp_keepalive_probes
  net.ipv4.tcp_fin_timeout net.ipv4.tcp_slow_start_after_idle)

ACTION=""
DIAG_PORT=""
LOCAL_MBPS=""
SERVER_MBPS=""
RTT_MS=""
RTT_HOST=""
RTT_LINE=""
RTT_MOBILE_HOST="120.222.50.77"
RTT_TELECOM_HOST="60.235.1.202"
RTT_AVG_MS=""
RTT_JITTER_MS=""
RTT_RECEIVED=""
RTT_LOSS_PCT=""
RTT_SOURCE="manual"
# 默认避开 iperf3 官方 5201 与其他常见服务端口；可用 --iperf3-port 覆盖。
IPERF3_PORT="28443"
IPERF3_HOST=""
IPERF3_WAIT="180"
IPERF3_RESULT_FILES=()
IPERF3_STREAMS="8"
IPERF3_MODE="both"
IPERF3_MBPS=""
IPERF3_MULTI_BPS=""
IPERF3_MULTI_MBPS=""
IPERF3_MULTI_RETRANS=""
IPERF3_MULTI_SECONDS=""
IPERF3_MULTI_STREAMS=""
IPERF3_MULTI_REVERSE=0
IPERF3_SINGLE_BPS=""
IPERF3_SINGLE_MBPS=""
IPERF3_SINGLE_RETRANS=""
IPERF3_SINGLE_SECONDS=""
IPERF3_SINGLE_STREAMS=""
IPERF3_SINGLE_REVERSE=0
MEMORY_MIB=""
MAX_BUFFER_MIB=""
PROFILE="streaming"
CURVE="0.8"
CURVE_STEP=8
CURVE_PCT=80
CURVE_EXPLICIT=0
QDISC_REQUEST="fq"
QDISC=""
CC_REQUEST="bbr"
CC=""
ROLE="host"
IFACE="auto"
MTU=1500
CPU_COUNT=1
RX_QUEUES=1
TX_QUEUES=1
TUNE_RPS="auto"
NIC_TUNE=0
CAKE_RATE_MBPS=""
CAKE_RATE_KBIT=""
SHAPE_REQUEST="off"
SHAPE_MBPS=""
SHAPE_KBIT=""
SHAPE_CPU_X10=0
SHAPE_SOURCE=""
ADAPT=0
RETRANS_POLICY="throughput"
FQ_PIE_FLOWS_REQUEST="auto"
FQ_PIE_FLOWS=""
FQ_MAXRATE_REQUEST="auto"
FQ_MAXRATE_KBIT=""
FQ_BUCKETS=1024
ASSUME_YES=0
NON_INTERACTIVE=0
AUTO_FLAG_SEEN=0
DRY_RUN=0
UNINSTALL_REMOVE_CLI=0
UNINSTALL_PURGE=0
TUNING_EXPLICIT=0
RESOLVE_CONFLICTS=0
ABSORB_ORPHANS=0
# 尊重 NO_COLOR 约定（任意非空值即禁用颜色）；--no-color 也会将此处置 1。
NO_COLOR="${NO_COLOR:+1}"; NO_COLOR="${NO_COLOR:-0}"
VERBOSE=0
APPLIED_FILES=()
ORPHAN_FILES=()
ORPHAN_LINES=()
ORPHAN_SKIPPED=()
CARRY_FILES=()
CONFLICTS=()
READONLY_CONFLICTS=()
QDISC_ARGS=()
QDISC_RESTORE_ARGS=()

if [[ -t 1 && "${TERM:-dumb}" != "dumb" && "$NO_COLOR" == 0 ]]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_CYAN=$'\033[36m'
  C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_RED=$'\033[31m'
else
  C_RESET=""; C_BOLD=""; C_CYAN=""; C_GREEN=""; C_YELLOW=""; C_RED=""
fi

say()  { printf '%s\n' "$*"; }
running_script_path() {
  local path
  path=$(readlink -f -- "$SCRIPT_SOURCE" 2>/dev/null || true)
  printf '%s' "${path:-${SCRIPT_SOURCE:-stdin}}"
}
show_version() {
  say "tcp-tune v${VERSION}"
  say "运行文件：$(running_script_path)"
}
info() { printf '%sℹ%s %s\n' "$C_CYAN" "$C_RESET" "$*"; }
ok()   { printf '%s✓%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%s!%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
die()  {
  printf '%s✗%s %s\n' "$C_RED" "$C_RESET" "$*" >&2
  if (( TRANSACTION_ACTIVE )); then transaction_failed 1; fi
  exit 1
}

atomic_write() {
  local dest=$1 mode=$2 tmp
  install -d -m 0755 "$(dirname "$dest")"
  tmp=$(mktemp "${dest}.XXXXXX")
  if ! cat > "$tmp"; then rm -f -- "$tmp"; return 1; fi
  chmod "$mode" "$tmp"
  mv -f -- "$tmp" "$dest"
}

set_mode() {
  MODE_REQUEST=$1
  [[ "$MODE_REQUEST" != single ]] || MODE_REQUEST=throughput
  CAKE_RATE_MBPS=""
  SHAPE_MBPS=""; SHAPE_KBIT=""; CAKE_RATE_KBIT=""; ADAPT=0
  CC_REQUEST=bbr
  RETRANS_POLICY=throughput
  case "$MODE_REQUEST" in
    throughput) PROFILE=streaming; QDISC_REQUEST=fq; SHAPE_REQUEST=off ;;
    balanced) PROFILE=balanced; QDISC_REQUEST=fq_pie; SHAPE_REQUEST=off; RETRANS_POLICY=balanced ;;
    latency) PROFILE=latency; QDISC_REQUEST=fq_pie; SHAPE_REQUEST=off; RETRANS_POLICY=balanced ;;
    cake) PROFILE=streaming; QDISC_REQUEST=cake; SHAPE_REQUEST=auto ;;
    adaptive) PROFILE=streaming; QDISC_REQUEST=cake; SHAPE_REQUEST=adapt ;;
    custom) PROFILE=streaming; QDISC_REQUEST=fq; SHAPE_REQUEST=off ;;
    *) die "mode 必须是 throughput、balanced、latency、cake 或 adaptive" ;;
  esac
}

infer_mode_label() {
  if [[ "$PROFILE" == streaming && "$QDISC" == fq && "$SHAPE_REQUEST" == off && "$CC" == bbr ]]; then
    printf 'throughput'
  elif [[ "$PROFILE" == balanced && "$QDISC" == fq_pie && "$SHAPE_REQUEST" == off && "$CC" == bbr ]]; then
    printf 'balanced'
  elif [[ "$PROFILE" == latency && "$QDISC" == fq_pie && "$SHAPE_REQUEST" == off && "$CC" == bbr ]]; then
    printf 'latency'
  elif [[ "$PROFILE" == streaming && "$QDISC" == cake && "$SHAPE_REQUEST" == auto && -z "$CAKE_RATE_MBPS" && "$CC" == bbr ]]; then
    printf 'cake'
  elif [[ "$PROFILE" == streaming && "$QDISC" == cake && "$SHAPE_REQUEST" == adapt && -z "$CAKE_RATE_MBPS" && "$CC" == bbr ]]; then
    printf 'adaptive'
  else
    printf 'custom'
  fi
}

reset_session_defaults() {
  set_mode throughput
  LOCAL_MBPS=""; SERVER_MBPS=""
  RTT_MS=""; RTT_HOST=""; RTT_LINE=""; RTT_SOURCE="manual"
  RTT_AVG_MS=""; RTT_JITTER_MS=""; RTT_RECEIVED=""; RTT_LOSS_PCT=""
  MEMORY_MIB=$(detect_memory_mib)
  MAX_BUFFER_MIB=""
  CURVE="0.8"; CURVE_STEP=8; CURVE_PCT=80; CURVE_EXPLICIT=0
  ROLE="host"; IFACE="auto"
  TUNE_RPS="auto"; NIC_TUNE=0
  FQ_PIE_FLOWS_REQUEST="auto"; FQ_PIE_FLOWS=""
  FQ_MAXRATE_REQUEST="auto"
  TUNING_EXPLICIT=0; RESOLVE_CONFLICTS=0; ABSORB_ORPHANS=0
  UNINSTALL_REMOVE_CLI=0; UNINSTALL_PURGE=0
}

honor_queue_choice() {
  if [[ "$QDISC_REQUEST" == fq || "$QDISC_REQUEST" == fq_pie ]]; then
    if [[ "$SHAPE_REQUEST" != off || -n "$CAKE_RATE_MBPS" ]]; then
      SHAPE_REQUEST=off; CAKE_RATE_MBPS=""
      info "已选择 $QDISC_REQUEST，整形同时关闭；需要整形时请选 CAKE"
    fi
  fi
}

systemd_available() { command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; }

load_link_settings() {
  [[ -r "$INPUT_STATE_FILE" ]] || return 1
  local key value
  while IFS='=' read -r key value || [[ -n "$key" ]]; do
    case "$key" in
      LOCAL_MBPS|SERVER_MBPS|RTT_MS|MEMORY_MIB|CURVE|IFACE|ROLE|TUNE_RPS|NIC_TUNE)
        printf -v "$key" '%s' "$value" ;;
    esac
  done < "$INPUT_STATE_FILE"
  RTT_HOST=""; RTT_LINE=""; RTT_SOURCE=saved
  [[ -n "$LOCAL_MBPS" && -n "$SERVER_MBPS" && -n "$RTT_MS" ]]
}

load_tuning_settings() {
  local key value mode=throughput
  while IFS='=' read -r key value || [[ -n "$key" ]]; do
    [[ "$key" != MODE ]] || mode=$value
  done < "$INPUT_STATE_FILE"
  case "$mode" in
    throughput|single|balanced|latency|cake|adaptive|custom) set_mode "$mode" ;;
    *) set_mode custom ;;
  esac
  while IFS='=' read -r key value || [[ -n "$key" ]]; do
    case "$key" in
      QDISC) QDISC_REQUEST=$value ;;
      CC) CC_REQUEST=$value ;;
      SHAPE) SHAPE_REQUEST=$value ;;
      PROFILE|CAKE_RATE_MBPS|FQ_PIE_FLOWS_REQUEST|FQ_MAXRATE_REQUEST|RETRANS_POLICY|MAX_BUFFER_MIB) printf -v "$key" '%s' "$value" ;;
    esac
  done < "$INPUT_STATE_FILE"
  [[ "$PROFILE" != single ]] || PROFILE=streaming
}

save_link_settings() {
  local key mode_label
  mode_label=$(infer_mode_label)
  {
    for key in LOCAL_MBPS SERVER_MBPS RTT_MS MEMORY_MIB CURVE IFACE ROLE TUNE_RPS NIC_TUNE; do
      printf '%s=%s\n' "$key" "${!key}"
    done
    printf 'MODE=%s\nQDISC=%s\nCC=%s\nSHAPE=%s\n' "$mode_label" "$QDISC" "$CC" "$SHAPE_REQUEST"
    printf 'PROFILE=%s\nCAKE_RATE_MBPS=%s\nFQ_PIE_FLOWS_REQUEST=%s\n' "$PROFILE" "$CAKE_RATE_MBPS" "$FQ_PIE_FLOWS_REQUEST"
    printf 'RETRANS_POLICY=%s\nMAX_BUFFER_MIB=%s\nFQ_MAXRATE_REQUEST=%s\n' "$RETRANS_POLICY" "$MAX_BUFFER_MIB" "$FQ_MAXRATE_REQUEST"
  } | atomic_write "$INPUT_STATE_FILE" 0644
}

usage() {
  printf 'tcp-tune.sh v%s — Linux TCP / qdisc 性能调优助手（支持交互菜单与非交互一键部署）\n' "$VERSION"
  cat <<'EOF'

================================================================================
一、常用子命令速览
================================================================================
  【交互与一键部署】
    sudo bash tcp-tune.sh                         # 打开交互式主菜单（无参数默认）
    sudo bash tcp-tune.sh auto [参数]             # 非交互一键优化（等价于 quick --yes）
    sudo bash tcp-tune.sh quick [参数]            # 快速优化；加 --yes 即全自动运行
    sudo bash tcp-tune.sh setup [参数]            # 一次完成网络优化并安装 /usr/local/sbin/tcp-tune 命令
    sudo bash tcp-tune.sh install [--yes]         # 仅安装/更新 tcp-tune 命令，不修改网络
    sudo bash tcp-tune.sh wizard                  # 完整交互向导（逐项配置所有高级参数）

  【显式应用、预览与模式切换】
    bash tcp-tune.sh preview [参数]               # 仅计算并预览方案，不修改任何系统设置
    sudo bash tcp-tune.sh apply [参数]            # 严格按显式链路参数应用（需带宽与 RTT）
    sudo bash tcp-tune.sh switch [参数]           # 复用上次保存的带宽/RTT/网卡，快速切换模式

  【状态检查、测速与排错】
    bash tcp-tune.sh status                       # 查看内核算法、缓冲、队列、重传率与持久化状态
    bash tcp-tune.sh diagnose [--test-port 端口]  # 测速期间运行：诊断窗口限制、缓冲与活动连接
    bash tcp-tune.sh rtt [--rtt-line|--rtt-host]  # 单独测量到移动/电信或自定义目标的 RTT
    sudo bash tcp-tune.sh iperf3 [参数]            # 多线程+单线程 iperf3 实测，按数据调优

  【回滚与卸载】
    sudo bash tcp-tune.sh restore [--yes]         # 撤销最近一次应用，恢复上一份快照
    sudo bash tcp-tune.sh uninstall [--dry-run] [--remove-cli] [--purge] [--yes]
                                                  # 卸载配置并恢复调优前设置（支持预览与彻底清理）

  提示：支持省略子命令直接传参（如 `sudo bash tcp-tune.sh --yes`），将自动按 `quick` 一键优化处理；
        参数与子命令可任意顺序组合，同名调优参数按从左到右覆盖生效。

================================================================================
二、命令行参数详解
================================================================================
  【链路与硬件参数】
    --mbps N                 快捷参数：将本地宽带与服务器端口带宽同时设为 N（Mbps）
    --bandwidth-mbps N       等价于 --mbps；请填写实测瓶颈容量，脚本不会主动跑满测速
    --local-mbps N           本地接入带宽（Mbps），与 --server-mbps 搭配取较小值算 BDP
    --server-mbps N          服务器出口/端口带宽（Mbps）
    --rtt-ms N               手动指定典型往返延迟（ms，1-10000），跳过 ICMP 探测
    --rtt-line LINE          自动探测内置线路 RTT：
                               mobile  = 移动参考节点（120.222.50.77）
                               telecom = 电信参考节点（60.235.1.202）
    --rtt-host HOST          ping 指定 IP/域名 5 次，平均 RTT 向上取整到 10 ms
                             （--rtt-ms / --rtt-line / --rtt-host 三选一）
    --memory-mib N           用于计算缓冲与 tcp_mem 的内存容量（MiB）；默认自动检测 MemTotal
    --max-buffer-mib N       手动限制单连接最大缓冲上限（1-256 MiB，或 auto 恢复按场景自动封顶）；
                             跨境限速/重传偏高线路可显式收紧（如 --max-buffer-mib 24 或 32）
    --interface NAME         指定出口网卡；默认 auto（自动检测默认路由出口网卡）

  【调优模式与算法】
    --mode NAME              一键预设模式（后面单独指定的 --qdisc/--cc/--shape 会覆盖预设）：
                               throughput（默认）: BBR + FQ + 不整形 + 每流 pacing 上限 96% 瓶颈带宽
                               balanced          : BBR + FQ-PIE + 不整形 + 综合均衡缓冲
                               latency           : BBR + FQ-PIE + 不整形 + 紧凑低延迟缓冲
                               cake              : BBR + CAKE 固定整形（按瓶颈带宽限速）
                               adaptive          : BBR + CAKE 自适应整形（按重传率自动调速，需 systemd）
    --profile NAME           缓冲与队列场景策略（接收/发送分离封顶，抑制 BBR 突发超发重传）：
                               streaming（默认） : 代理/视频/跨境单流（接收 ≤2.4×BDP 且 ≤64MiB，发送 ≤1.85×BDP 且 ≤48MiB）
                               balanced          : 综合业务均衡（接收 ≤2.05×BDP，收/发均 ≤32MiB）
                               latency           : 游戏/实时交互低延迟（接收 ≤1.7×BDP，收/发均 ≤16MiB）
                               bulk              : 大文件/多连接批量传输（接收 ≤96MiB，发送 ≤64MiB）
    --cc NAME                拥塞控制算法：bbr（默认，不支持则报错）| cubic | auto（优先 BBR，否则降级 Cubic）
    --qdisc NAME             队列调度算法：fq（默认，配合 BBR pacing）| fq_pie | cake | auto
    --curve N                缓冲/队列激进倍率（0.1-1.0，支持两位小数如 0.75；默认 0.8，不改 BBR 增益）
    --role NAME              机器角色：host（默认，VPS/代理主机）| router（网关/转发设备）

  【出口整形与网卡优化】
    --shape MODE             出口整形策略（仅 CAKE 支持可靠整形；选 fq/fq_pie 会自动关闭整形）：
                               off（默认） : 关闭整形（CAKE 下显式设 unlimited 清除旧限速）
                               auto        : 按瓶颈带宽固定限速（受单核 ~500 Mbps 安全上限保护）
                               adapt       : 自适应调速（以瓶颈带宽为上限，每 30 秒按整机重传率升降）
                               N（正整数） : 自定义固定整形速率（Mbps）
    --adapt                  等价于 --shape adapt
    --cake-rate-mbps N       启用 CAKE 并固定整形为 N Mbps（等价于 --qdisc cake --shape N）
    --retrans-policy NAME    自适应调速重传策略（仅 --shape adapt 时生效）：
                               throughput（默认）: ≤1% 快速回升，1%-3% 定期探测，连续 >3% 降 6%，>8% 立即降 15%
                               balanced          : ≤0.3% 两窗回升，>2% 温和退让（对丢包更敏感）
    --fq-pie-flows N         FQ-PIE 流表桶数：auto（默认，按连接容量推算）或 256-65536
    --fq-maxrate-mbps MODE   FQ 每流 pacing 上限（仅 fq 生效；不是整机限速）：
                               auto（默认，仅 BBR）: 瓶颈带宽的 96%，让 BBR 的 2.77×/1.25× 探测突发
                                             先在本机 fq 排队，避免越过端口/云 policer 被丢包重传
                               off          : 不设上限（清掉旧的每流 maxrate）
                               N（正整数）  : 指定每流上限 N Mbps
    --rps MODE               多核软中断分发 RPS/RFS：auto（单 RX 队列且多核时自动开启）| on | off
    --nic-tune               尝试开启网卡 GRO / GSO / TSO / checksum 等吞吐型硬件卸载

  【配置清理、卸载与诊断】
    --resolve-conflicts      备份并移除 /etc 下含冲突 TCP 参数的旧 sysctl 文件（自动保留其中的非调优键）
    --absorb-orphans         吸收存在但开机不会生效的孤儿 sysctl 文件（如 systemd 未加载的 /etc/sysctl.conf）
    --remove-cli             仅用于 uninstall：卸载网络配置的同时删除 /usr/local/sbin/tcp-tune 命令
    --purge                  仅用于 uninstall：彻底卸载（同时删除 tcp-tune 命令、全部备份与锁文件）
    --test-port N            仅用于 diagnose：按本机源/目标端口 N（1-65535）筛选活动连接
    --iperf3-port N          仅用于 iperf3：临时服务端端口（默认 28443，测完自动退出）
    --iperf3-host HOST       仅用于 iperf3：客户端命令显示的服务器地址（NAT 后请填公网 IP）
    --iperf3-wait N          仅用于 iperf3：等待客户端连接的最长秒数（默认 180，5-3600）
    --iperf3-streams N       仅用于 iperf3：多线程容量测试并发流数（默认 8，2-64）
    --iperf3-mode MODE       仅用于 iperf3：both（默认，单线程+多线程）| single（仅单线程）
    --iperf3-result FILE     仅用于 iperf3：读取已有 `iperf3 -J` 结果（可重复给多线程/单线程各一份）

  【运行控制】
    -y, --yes                跳过所有交互确认（非交互自动化执行必选，auto 子命令默认自带）
    --non-interactive        强制非交互模式（等价于 --yes，且绝不弹出任何交互菜单或输入提示）
    --dry-run                仅预览执行计划与参数，不修改网络、配置或文件（支持 apply/quick/setup/uninstall 等）
    --verbose                预览时打印完整生成的 sysctl 配置文件与 tc 命令
    --no-color               禁用终端彩色输出（也支持 NO_COLOR 环境变量；适合日志采集、CI/CD）
    -V, --version            显示当前版本号与实际运行文件路径
    -h, --help               显示本帮助说明

================================================================================
三、详细使用示例（带中文说明）
================================================================================
  1. 非交互一键优化（零配置，最省心）
     # 本地脚本零参数一键优化：自动检测内存/网卡，默认 BBR+FQ+streaming，
     # 带宽默认按网卡速率（<500M）或 500 Mbps，RTT 自动探测移动→电信（ICMP 不通回退 150 ms）
     sudo bash tcp-tune.sh auto

     # 效果相同，通过省略子命令直接传 --yes 触发一键优化
     sudo bash tcp-tune.sh --yes

     # 远程一行命令直接拉取并完成非交互优化（不下载文件，适合新机初始化）
     curl -fsSL https://raw.githubusercontent.com/poiiwe/shells/main/tcp-tune/tcp-tune.sh \
       | sudo bash -s -- auto --resolve-conflicts --nic-tune

  2. 生产服务器推荐：指定真实带宽/RTT + 清理冲突 + 安装 tcp-tune 命令
     # 先下载脚本，再一次完成优化并安装 /usr/local/sbin/tcp-tune 命令（推荐）
     curl -fsSLO https://raw.githubusercontent.com/poiiwe/shells/main/tcp-tune/tcp-tune.sh
     sudo bash tcp-tune.sh setup --mbps 1000 --rtt-ms 160 \
       --resolve-conflicts --absorb-orphans --nic-tune --yes

     # 端口限速（Policer）较严或重传偏高的跨境 VPS，可显式限制单连接最大缓冲为 24 或 32 MiB
     sudo bash tcp-tune.sh setup --mbps 500 --rtt-ms 160 --max-buffer-mib 24 \
       --resolve-conflicts --nic-tune --yes

     # 兼容不确定是否支持 BBR 的多机批量部署（无 BBR 时自动降级 Cubic，无彩色输出）
     sudo bash tcp-tune.sh auto --mbps 500 --rtt-ms 160 --cc auto --resolve-conflicts --no-color

  3. 仅预览方案，不改动任何系统配置（强烈建议首次上生产前运行）
     # 查看默认一键方案的完整 sysctl 配置和 tc 命令
     bash tcp-tune.sh auto --mbps 1000 --rtt-ms 180 --dry-run --verbose

     # 预览不对称链路（本地 1000M、服务器 500M，测电信线路 RTT，低延迟模式）
     bash tcp-tune.sh preview --local-mbps 1000 --server-mbps 500 \
       --rtt-line telecom --mode latency --verbose

  4. 复用已保存链路参数，一键切换调优模式（无需重复填带宽与 RTT）
     # 切换为 CAKE 自适应整形（晚高峰高重传自动退让、通畅时自动回升）
     sudo tcp-tune switch --mode adaptive --retrans-policy throughput --yes

     # 切换为 CAKE 固定 600 Mbps 整形
     sudo tcp-tune switch --cake-rate-mbps 600 --yes

     # 切回纯吞吐优先模式（BBR + FQ + 不限速）
     sudo tcp-tune switch --mode throughput --yes

     # 切换前先预览变化
     sudo tcp-tune switch --mode balanced --dry-run --verbose

  5. 日常状态巡检、延迟测量与测速瓶颈诊断
     # 查看当前拥塞算法、rmem/wmem、tcp_rmem/tcp_wmem、qdisc 与整机重传率
     bash tcp-tune.sh status

     # 在 iperf3 测速进行时，针对 28443 端口诊断是否受对端窗口（rwnd）或发送缓冲（sndbuf）限制
     bash tcp-tune.sh diagnose --test-port 28443

     # 单独测试自定义目标 RTT（例如客户端所在地域节点）
     bash tcp-tune.sh rtt --rtt-host 1.1.1.1

 6. 安全回滚与分层卸载
     # 仅撤销最近一次应用（恢复到上一步配置）
     sudo bash tcp-tune.sh restore --yes

     # 卸载前先预览将会恢复/删除哪些服务、文件与队列（不作任何修改）
     sudo bash tcp-tune.sh uninstall --dry-run

     # 标准卸载：恢复首次调优前的网络配置（缺基线时自动兜底清理），保留命令与历史备份
     sudo bash tcp-tune.sh uninstall --yes

     # 卸载网络配置的同时移除 /usr/local/sbin/tcp-tune 命令（保留备份）
     sudo bash tcp-tune.sh uninstall --remove-cli --yes

     # 彻底卸载：恢复网络设置并删除 tcp-tune 命令、所有历史备份与锁文件
     sudo bash tcp-tune.sh uninstall --purge --yes

  7. 用家中 iperf3 多线程 + 单线程实测调优
     # 交互中可选：单线程 + 多线程（推荐），或仅单线程
     # both 会依次启动两次临时 iperf3 server：先 8 线程测容量，再 1 线程测单流
     sudo bash tcp-tune.sh iperf3
     # 按提示先后执行（-R 让服务端发送，正好测试 BBR+FQ 的发送方向）：
     #   iperf3 -c <服务器公网IP> -p 28443 -t 10 -P 8 -R   # 多线程测容量
     #   iperf3 -c <服务器公网IP> -p 28443 -t 10 -P 1 -R   # 单线程看单流
     # 脚本用多线程容量重算带宽/BDP/缓冲；单线程值用于评估单流利用率
     # 仅单线程：sudo bash tcp-tune.sh iperf3 --iperf3-mode single
     # 如已有 JSON（可各给一份），可用 --iperf3-result FILE 重复指定：
     sudo bash tcp-tune.sh iperf3 --iperf3-result multi.json \
       --iperf3-result single.json --yes

================================================================================
四、关键机制与使用说明
================================================================================
  • 运行环境：Linux + Bash 4.2+（关联数组）；需要 root 的操作会在执行前检查。
  • 非交互默认策略：`auto` / `quick --yes` / `setup --yes` 未填带宽时按物理网卡速率（<500M）或默认
    500 Mbps（避免未知跨境 VPS 按 1G 虚高估算导致缓冲过大）；未填 RTT 时依次测移动→电信，若均不通则
    回退 150 ms 并告警。若显式指定 --rtt-line 或 --rtt-host，探测失败会直接终止，绝不静默猜测。
  • TCP 缓冲与抗重传保护：接收与发送上限分离计算（发送侧略严于接收侧，默认 streaming 约 2.2×/1.7× BDP，
    封顶 64/48 MiB 并受内存分档约束），防止在 DMIT 等端口限速（Policer）线路上因窗口过大引发 BBR 突发丢包
    与高重传；仍偏高时可用 --max-buffer-mib 24（或 32）进一步收紧，或填客户端实际可用下载带宽。
  • iperf3 实测调优：交互中可选「仅单线程」或「单线程 + 多线程」（--iperf3-mode single|both）。
    both 模式先起 `iperf3 -s --one-off -J` 等 `-P 8 -R` 多线程测速，
    再起一次等 `-P 1 -R` 单线程测速；用多线程吞吐（两者取大）作为带宽容量重算 BDP/缓冲/FQ pacing，
    单线程值作为单流基准。单线程/多线程 < 80% 且未显式 --curve 时，自动把 CURVE 提到 1.0 优先单流窗口。
    `--iperf3-result` 可重复给多线程/单线程各一份 JSON。实测吞吐只代表当时路径条件下的能力
    （晚高峰、policer、窗口都可能影响），并不必然是购买带宽；向导与快速优化也提供选项式带宽来源。
  • 晚高峰 BBR+FQ 抗重传：fq 的 maxrate 是每流 pacing 上限，默认按瓶颈带宽 96% 设置（自动留 4% 余量），
    BBR 的 2.77× Startup 和 1.25× 探测突发会先在本机 fq 排队，不再撞上端口/云 policer 的硬上限被随机丢包；
    fq 哈希桶随连接队列放大（1024–16384）降低高并发哈希碰撞。该值是「每流」上限，整机聚合整形仍需
    --mode cake / --shape。注意 Linux 5.15–6.12 在启用 pacing 时 TSQ 按 pacing_rate>>10 自算，
    不再采用 tcp_limit_output_bytes，因此晚高峰压重传主要靠上述 maxrate 与窗口上限。
  • 实测核验建议：带宽请填可信链路瓶颈容量（参考同端点多流测速），RTT 尽量填真实业务路径延迟；
    高 RTT 单流吞吐需两端配合（如 iperf3 -R 需同时核对客户端 tcp_rmem），切换算法后请新建连接测试。
  • 事务与备份保障：每次应用均先快照原文件、实时 sysctl、qdisc、RPS、offload 与服务状态，
    中途出错或中断自动回滚；重复 setup 会安全更新命令并保留完整备份链。
EOF
}

is_uint() {
  local value=${1:-}
  [[ "$value" =~ ^[0-9]+$ ]] || return 1
  value=${value#"${value%%[!0]*}"}
  [[ -n "$value" && ${#value} -le 9 ]] && (( 10#$value > 0 ))
}
# 归一化：把可带前导零的十进制串转成规范十进制，避免 bash 算术把 0100 当八进制(64)
norm_uint() {
  local value=${1:-}
  if [[ "$value" =~ ^[0-9]+$ ]]; then
    value=${value#"${value%%[!0]*}"}
    printf '%s' "${value:-0}"
  else
    printf '%s' "$value"
  fi
}
clamp() {
  local n=$1 lo=$2 hi=$3
  (( lo > hi )) && lo=$hi
  (( n < lo )) && n=$lo
  (( n > hi )) && n=$hi
  printf '%s' "$n"
}
min() { local a b; a=$(norm_uint "$1"); b=$(norm_uint "$2"); (( a < b )) && printf '%s' "$a" || printf '%s' "$b"; }
align_up() {
  local value=$1 unit=$2
  (( value <= 0 )) && { printf '0'; return 0; }
  printf '%s' "$(( (value + unit - 1) / unit * unit ))"
}
align_down() {
  local value=$1 unit=$2
  (( value <= 0 )) && { printf '0'; return 0; }
  printf '%s' "$(( value / unit * unit ))"
}

option_takes_value() {
  case "$1" in
    --mbps|--bandwidth-mbps|--local-mbps|--server-mbps|--rtt-ms|--rtt-host|--rtt-line|--memory-mib|--max-buffer-mib|--profile|--mode|--qdisc|--cc|--role|--interface|--curve|--cake-rate-mbps|--shape|--retrans-policy|--fq-pie-flows|--fq-maxrate-mbps|--rps|--test-port|--iperf3-port|--iperf3-host|--iperf3-wait|--iperf3-streams|--iperf3-mode|--iperf3-result)
      return 0 ;;
    *) return 1 ;;
  esac
}

detect_action_token() {
  while (($#)); do
    case "$1" in
      -h|--help|-V|--version) return 0 ;;
      -*)
        if option_takes_value "$1"; then
          shift
          (($#)) && shift || break
        else
          shift
        fi
        ;;
      *)
        printf '%s' "$1"
        return 0
        ;;
    esac
  done
}

is_interactive() {
  [[ -t 0 ]] && (( ! ASSUME_YES && ! NON_INTERACTIVE ))
}

parse_args() {
  ACTION=""
  DIAG_PORT=""
  AUTO_FLAG_SEEN=0
  while (($#)); do
    case "$1" in
      --mbps|--bandwidth-mbps) [[ $# -ge 2 ]] || die "$1 缺少数值"; LOCAL_MBPS=$2; SERVER_MBPS=$2; AUTO_FLAG_SEEN=1; shift 2 ;;
      --local-mbps)      [[ $# -ge 2 ]] || die "$1 缺少数值"; LOCAL_MBPS=$2; AUTO_FLAG_SEEN=1; shift 2 ;;
      --server-mbps)     [[ $# -ge 2 ]] || die "$1 缺少数值"; SERVER_MBPS=$2; AUTO_FLAG_SEEN=1; shift 2 ;;
      --rtt-ms)          [[ $# -ge 2 ]] || die "$1 缺少数值"; RTT_MS=$2; AUTO_FLAG_SEEN=1; shift 2 ;;
      --rtt-host)        [[ $# -ge 2 ]] || die "$1 缺少 IP 或域名"; RTT_HOST=$2; AUTO_FLAG_SEEN=1; shift 2 ;;
      --rtt-line)        [[ $# -ge 2 ]] || die "$1 缺少线路名称"; RTT_LINE=$2; AUTO_FLAG_SEEN=1; shift 2 ;;
      --memory-mib)      [[ $# -ge 2 ]] || die "$1 缺少数值"; MEMORY_MIB=$2; AUTO_FLAG_SEEN=1; shift 2 ;;
      --max-buffer-mib)  [[ $# -ge 2 ]] || die "$1 缺少数值"; MAX_BUFFER_MIB=$2; TUNING_EXPLICIT=1; AUTO_FLAG_SEEN=1; shift 2 ;;
      --profile)         [[ $# -ge 2 ]] || die "$1 缺少名称"; PROFILE=$2; TUNING_EXPLICIT=1; AUTO_FLAG_SEEN=1; shift 2 ;;
      --mode)            [[ $# -ge 2 ]] || die "$1 缺少模式"; [[ "$2" != custom ]] || die "mode 必须是 throughput、balanced、latency、cake 或 adaptive"; set_mode "$2"; TUNING_EXPLICIT=1; AUTO_FLAG_SEEN=1; shift 2 ;;
      --qdisc)           [[ $# -ge 2 ]] || die "$1 缺少名称"; QDISC_REQUEST=$2; honor_queue_choice; TUNING_EXPLICIT=1; AUTO_FLAG_SEEN=1; shift 2 ;;
      --cc)              [[ $# -ge 2 ]] || die "$1 缺少名称"; CC_REQUEST=$2; TUNING_EXPLICIT=1; AUTO_FLAG_SEEN=1; shift 2 ;;
      --role)            [[ $# -ge 2 ]] || die "$1 缺少名称"; ROLE=$2; AUTO_FLAG_SEEN=1; shift 2 ;;
      --interface)       [[ $# -ge 2 ]] || die "$1 缺少名称"; IFACE=$2; AUTO_FLAG_SEEN=1; shift 2 ;;
      --curve)           [[ $# -ge 2 ]] || die "$1 缺少数值"; CURVE=$2; CURVE_EXPLICIT=1; AUTO_FLAG_SEEN=1; shift 2 ;;
      --cake-rate-mbps)
        [[ $# -ge 2 ]] || die "$1 缺少数值"
        CAKE_RATE_MBPS=$2; SHAPE_REQUEST=$2; TUNING_EXPLICIT=1; AUTO_FLAG_SEEN=1; shift 2 ;;
      --shape)
        [[ $# -ge 2 ]] || die "$1 缺少数值"
        SHAPE_REQUEST=$2; CAKE_RATE_MBPS=""; TUNING_EXPLICIT=1; AUTO_FLAG_SEEN=1; shift 2 ;;
      --adapt)
        SHAPE_REQUEST=adapt; CAKE_RATE_MBPS=""; TUNING_EXPLICIT=1; AUTO_FLAG_SEEN=1; shift ;;
      --retrans-policy)  [[ $# -ge 2 ]] || die "$1 缺少策略名称"; RETRANS_POLICY=$2; TUNING_EXPLICIT=1; AUTO_FLAG_SEEN=1; shift 2 ;;
      --fq-pie-flows)    [[ $# -ge 2 ]] || die "$1 缺少数值"; FQ_PIE_FLOWS_REQUEST=$2; AUTO_FLAG_SEEN=1; shift 2 ;;
      --fq-maxrate-mbps) [[ $# -ge 2 ]] || die "$1 缺少数值"; FQ_MAXRATE_REQUEST=$2; TUNING_EXPLICIT=1; AUTO_FLAG_SEEN=1; shift 2 ;;
      --rps)             [[ $# -ge 2 ]] || die "$1 缺少模式"; TUNE_RPS=$2; AUTO_FLAG_SEEN=1; shift 2 ;;
      --nic-tune)        NIC_TUNE=1; AUTO_FLAG_SEEN=1; shift ;;
      --test-port)       [[ $# -ge 2 ]] || die "$1 缺少端口"; is_uint "$2" || die "--test-port 必须是 1-65535 的端口"; DIAG_PORT=$(norm_uint "$2"); (( DIAG_PORT <= 65535 )) || die "--test-port 必须是 1-65535 的端口"; shift 2 ;;
      --iperf3-port)     [[ $# -ge 2 ]] || die "$1 缺少端口"; is_uint "$2" || die "--iperf3-port 必须是 1-65535 的端口"; IPERF3_PORT=$(norm_uint "$2"); (( IPERF3_PORT <= 65535 )) || die "--iperf3-port 必须是 1-65535 的端口"; shift 2 ;;
      --iperf3-host)     [[ $# -ge 2 ]] || die "$1 缺少地址"; IPERF3_HOST=$2; shift 2 ;;
      --iperf3-wait)     [[ $# -ge 2 ]] || die "$1 缺少秒数"; is_uint "$2" || die "--iperf3-wait 必须是 5-3600 的秒数"; IPERF3_WAIT=$(norm_uint "$2"); (( IPERF3_WAIT >= 5 && IPERF3_WAIT <= 3600 )) || die "--iperf3-wait 必须是 5-3600 的秒数"; shift 2 ;;
      --iperf3-streams)  [[ $# -ge 2 ]] || die "$1 缺少数值"; is_uint "$2" || die "--iperf3-streams 必须是 2-64"; IPERF3_STREAMS=$(norm_uint "$2"); (( IPERF3_STREAMS >= 2 && IPERF3_STREAMS <= 64 )) || die "--iperf3-streams 必须是 2-64"; shift 2 ;;
      --iperf3-mode)     [[ $# -ge 2 ]] || die "$1 缺少模式"; case "$2" in both|single) IPERF3_MODE=$2 ;; *) die "--iperf3-mode 必须是 both 或 single" ;; esac; shift 2 ;;
      --iperf3-result)   [[ $# -ge 2 ]] || die "$1 缺少 JSON 文件路径"; IPERF3_RESULT_FILES+=("$2"); shift 2 ;;
      --resolve-conflicts) RESOLVE_CONFLICTS=1; AUTO_FLAG_SEEN=1; shift ;;
      --absorb-orphans)  ABSORB_ORPHANS=1; AUTO_FLAG_SEEN=1; shift ;;
      --remove-cli)      UNINSTALL_REMOVE_CLI=1; shift ;;
      --purge)           UNINSTALL_PURGE=1; UNINSTALL_REMOVE_CLI=1; shift ;;
      --yes|-y)          ASSUME_YES=1; AUTO_FLAG_SEEN=1; shift ;;
      --non-interactive|--batch) NON_INTERACTIVE=1; ASSUME_YES=1; AUTO_FLAG_SEEN=1; shift ;;
      --dry-run)         DRY_RUN=1; AUTO_FLAG_SEEN=1; shift ;;
      --verbose)         VERBOSE=1; shift ;;
      --no-color)        NO_COLOR=1; C_RESET=""; C_BOLD=""; C_CYAN=""; C_GREEN=""; C_YELLOW=""; C_RED=""; shift ;;
      -h|--help)         usage; exit 0 ;;
      -*)                die "未知参数：$1（使用 --help 查看帮助）" ;;
      *)
        if [[ -z "$ACTION" ]]; then
          ACTION=$1; shift
        else
          die "多余的位置参数：$1（当前操作：$ACTION；使用 --help 查看帮助）"
        fi
        ;;
    esac
  done
}

require_linux() {
  [[ "$(uname -s)" == "Linux" ]] || die "仅支持 Linux"
  [[ -r /proc/meminfo && -d /proc/sys/net/ipv4 ]] || die "当前环境缺少 Linux procfs"
}

require_root() { (( EUID == 0 )) || die "该操作需要 root：请使用 sudo bash $0 $ACTION ..."; }

detect_memory_mib() {
  local kb
  kb=$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo)
  printf '%s' "$((kb / 1024))"
}

resolve_rtt_args() {
  local count=0
  [[ -z "$RTT_MS" ]] || count=$((count + 1))
  [[ -z "$RTT_HOST" ]] || count=$((count + 1))
  [[ -z "$RTT_LINE" ]] || count=$((count + 1))
  (( count <= 1 )) || die "--rtt-ms、--rtt-host、--rtt-line 只能选择一个，避免 RTT 来源被静默覆盖"
  case "$RTT_LINE" in
    "") ;;
    mobile) RTT_HOST=$RTT_MOBILE_HOST ;;
    telecom) RTT_HOST=$RTT_TELECOM_HOST ;;
    *) die "--rtt-line 必须是 mobile（移动）或 telecom（电信）" ;;
  esac
}

rtt_target_label() {
  case "$RTT_HOST" in
    "$RTT_MOBILE_HOST") printf '移动线路（%s）' "$RTT_HOST" ;;
    "$RTT_TELECOM_HOST") printf '电信线路（%s）' "$RTT_HOST" ;;
    *) printf '自定义目标（%s）' "$RTT_HOST" ;;
  esac
}

measure_rtt() {
  local target=$1 output measured rounded received avg jitter loss ping_cmd=ping
  # 每次测试清除旧样本，失败不能沿用其他线路的 RTT。
  RTT_MS=""; RTT_AVG_MS=""; RTT_JITTER_MS=""; RTT_RECEIVED=""; RTT_LOSS_PCT=""
  RTT_SOURCE="manual"
  if [[ -z "$target" || "$target" == -* || ! "$target" =~ ^[a-zA-Z0-9._:%-]+$ ]]; then
    warn "RTT 测试目标不是有效的 IP 或域名：${target:-空}"
    return 1
  fi
  # 旧版系统可能需要独立的 ping6；现代 iputils 的 ping 可直接识别 IPv6。
  if [[ "$target" == *:* ]] && command -v ping6 >/dev/null 2>&1; then ping_cmd=ping6; fi
  if ! command -v "$ping_cmd" >/dev/null 2>&1; then
    warn "自动测量 RTT 需要 $ping_cmd（通常由 iputils-ping 提供），也可以手动输入 RTT"
    return 1
  fi
  info "正在测试 $target 的 RTT（5 次，超时 2 秒/次，总期限 15 秒）..."
  output=$(LC_ALL=C "$ping_cmd" -n -c 5 -W 2 -w 15 "$target" 2>&1 || true)
  measured=$(printf '%s\n' "$output" | LC_ALL=C awk '
    /(icmp_[sr]eq|seq)=/ && !/DUP!/ {
      # 同时兼容 iputils 的 time=1.2 与 BusyBox 的 time= 1.2。
      if (match($0, /time[=<][[:space:]]*[0-9]+([.][0-9]+)?/)) {
        v=substr($0, RSTART, RLENGTH); sub(/^time[=<][[:space:]]*/, "", v)
        sum+=v; squares+=v*v; n++
      }
    }
    END {
      if (n > 0) {
        avg=sum/n; variance=squares/n-avg*avg
        if (variance < 0) variance=0
        rounded=int(avg/10); if (avg > rounded*10) rounded++
        rounded*=10; if (rounded < 10) rounded=10
        loss=(5-n)*20; if (loss < 0) loss=0
        printf "%d:%d:%.3f:%.3f:%d", rounded, n, avg, sqrt(variance), loss
      }
    }')
  if [[ -z "$measured" ]]; then
    printf '%s\n' "$output" >&2
    warn "无法从 $target 获得 RTT：目标可能不回应 ICMP，也可能是 DNS 或网络问题"
    return 1
  fi
  IFS=: read -r rounded received avg jitter loss <<< "$measured"
  if ! is_uint "$rounded" || (( rounded > 10000 )); then
    warn "测得 RTT 超出可用范围（1-10000 ms），请重试或手动输入"
    return 1
  fi
  RTT_HOST=$target; RTT_MS=$rounded; RTT_RECEIVED=$received; RTT_AVG_MS=$avg
  RTT_JITTER_MS=$jitter; RTT_LOSS_PCT=$loss; RTT_SOURCE="ping"
  ok "RTT 测量完成：成功 $received/5，平均 ${avg} ms，抖动（标准差）${jitter} ms，丢包 ${loss}%"
  info "用于调优的 RTT：${RTT_MS} ms（平均值向上取整到 10ms）"
  (( received >= 3 )) || warn "有效样本少于 3 个，建议重测；ICMP 丢包不能直接代表 TCP 丢包"
  return 0
}

input_manual_rtt() {
  local answer
  while true; do
    answer=$(prompt_default "典型往返 RTT（ms）" "${RTT_MS:-150}") || return 1
    if is_uint "$answer"; then
      answer=$(norm_uint "$answer")
      if (( answer <= 10000 )); then
        RTT_MS=$answer; RTT_HOST=""; RTT_LINE=""; RTT_SOURCE="manual"
        RTT_AVG_MS=""; RTT_JITTER_MS=""; RTT_RECEIVED=""; RTT_LOSS_PCT=""
        return 0
      fi
    fi
    warn "RTT 必须是 1-10000 的整数"
  done
}

choose_rtt() {
  local mode recovery select_target=1 default_index=1
  [[ "$RTT_HOST" != "$RTT_TELECOM_HOST" ]] || default_index=2
  [[ -z "$RTT_HOST" || "$RTT_HOST" == "$RTT_MOBILE_HOST" || "$RTT_HOST" == "$RTT_TELECOM_HOST" ]] || default_index=3
  [[ -z "$RTT_MS" || -n "$RTT_HOST" ]] || default_index=4
  while true; do
    if (( select_target )); then
      choose_option mode "RTT 测试目标" "$default_index" \
        "mobile|移动线路：$RTT_MOBILE_HOST" \
        "telecom|电信线路：$RTT_TELECOM_HOST" \
        'custom|自定义 IP 或域名' \
        'manual|手动输入 RTT（跳过测试）'
      case "$mode" in
        mobile) RTT_LINE=mobile; RTT_HOST=$RTT_MOBILE_HOST; default_index=1 ;;
        telecom) RTT_LINE=telecom; RTT_HOST=$RTT_TELECOM_HOST; default_index=2 ;;
        custom) RTT_LINE=""; RTT_HOST=$(prompt_default "用于测试 RTT 的 IP 或域名" "${RTT_HOST:-$RTT_MOBILE_HOST}") || return 1; default_index=3 ;;
        manual) input_manual_rtt || return 1; return 0 ;;
      esac
    fi
    if measure_rtt "$RTT_HOST"; then return 0; fi
    choose_option recovery "RTT 测试未成功，接下来" 1 \
      'select|更换测试目标' 'retry|重试当前目标' 'manual|手动输入 RTT' 'cancel|取消当前操作'
    case "$recovery" in
      select) select_target=1 ;;
      retry) select_target=0 ;;
      manual) input_manual_rtt || return 1; return 0 ;;
      cancel) info "已取消 RTT 测试"; return 1 ;;
    esac
  done
}

iperf3_require() {
  command -v iperf3 >/dev/null 2>&1 \
    || die "未找到 iperf3。请先在服务端安装：apt install iperf3（Debian/Ubuntu）或 dnf install iperf3（RHEL 系）"
}

detect_iperf3_host() {
  local iface=$IFACE addr=""
  [[ -z "$IPERF3_HOST" ]] || { printf '%s' "$IPERF3_HOST"; return 0; }
  if [[ "$iface" == auto ]]; then iface=$(detect_default_interface || true); fi
  if [[ -n "$iface" ]] && command -v ip >/dev/null 2>&1; then
    addr=$(ip -4 -o addr show scope global dev "$iface" 2>/dev/null \
      | awk '{split($4, a, "/"); print a[1]; exit}' || true)
  fi
  if [[ -z "$addr" ]] && command -v hostname >/dev/null 2>&1; then
    addr=$(hostname -I 2>/dev/null | awk '{print $1; exit}' || true)
  fi
  printf '%s' "${addr:-<服务器公网IP>}"
}

# 输出 5 个以制表符分隔的字段：吞吐(bit/s) / 重传数 / 时长 / 流数 / 是否 reverse。
parse_iperf3_json() {
  local file=$1
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$file" <<'PY'
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8", errors="replace") as f:
        data = json.load(f)
except Exception as exc:
    sys.stderr.write("iperf3 JSON 解析失败: %s\n" % exc)
    sys.exit(1)
end = data.get("end") or {}
sent = end.get("sum_sent") or {}
recv = end.get("sum_received") or {}
test_start = (data.get("start") or {}).get("test_start") or {}
try:
    sent_bps = float(sent.get("bits_per_second") or 0)
    recv_bps = float(recv.get("bits_per_second") or 0)
except (TypeError, ValueError):
    sent_bps = recv_bps = 0.0
bps = recv_bps if recv_bps > 0 else sent_bps
retrans = sent.get("retransmits")
retrans = "" if retrans is None else str(retrans)
seconds = sent.get("seconds") or recv.get("seconds") or 0
streams = test_start.get("num_streams", 0)
reverse = 1 if test_start.get("reverse") else 0
print("%.3f\t%s\t%s\t%s\t%s" % (bps, retrans, seconds, streams, reverse))
PY
  elif command -v jq >/dev/null 2>&1; then
    jq -r '
      ((.end.sum_received.bits_per_second // 0)) as $recv
      | [
          (if $recv > 0 then $recv else (.end.sum_sent.bits_per_second // 0) end),
          (.end.sum_sent.retransmits // ""),
          (.end.sum_sent.seconds // .end.sum_received.seconds // 0),
          (.start.test_start.num_streams // 0),
          (if .start.test_start.reverse then 1 else 0 end)
        ] | @tsv' "$file"
  else
    # iperf3 的 JSON 为 cJSON 缩进输出；无 python3/jq 时按顶层 sum_sent/sum_received 块解析。
    LC_ALL=C awk '
      /"sum_sent"[[:space:]]*:/ { sec="sent"; next }
      /"sum_received"[[:space:]]*:/ { sec="recv"; next }
      sec=="sent" && sent=="" && /"bits_per_second"/ {
        v=$0; sub(/^.*:[[:space:]]*/, "", v); sub(/[[:space:]]*,?[[:space:]]*$/, "", v); sent=v+0
      }
      sec=="recv" && recv=="" && /"bits_per_second"/ {
        v=$0; sub(/^.*:[[:space:]]*/, "", v); sub(/[[:space:]]*,?[[:space:]]*$/, "", v); recv=v+0
      }
      sec=="sent" && retr=="" && /"retransmits"/ {
        v=$0; sub(/^.*:[[:space:]]*/, "", v); sub(/[[:space:]]*,?[[:space:]]*$/, "", v); retr=v+0
      }
      sec=="sent" && secs=="" && /"seconds"/ {
        v=$0; sub(/^.*:[[:space:]]*/, "", v); sub(/[[:space:]]*,?[[:space:]]*$/, "", v); secs=v+0
      }
      streams=="" && /"num_streams"/ {
        v=$0; sub(/^.*:[[:space:]]*/, "", v); sub(/[[:space:]]*,?[[:space:]]*$/, "", v); streams=v+0
      }
      rev=="" && /"reverse"/ {
        v=$0; sub(/^.*:[[:space:]]*/, "", v); rev=(v ~ /^(1|true)/) ? 1 : 0
      }
      END {
        printf "%.3f\t%s\t%s\t%s\t%s\n", (recv > 0 ? recv : sent), retr, secs, streams, rev
      }' "$file"
  fi
}

iperf3_store_result() {
  local prefix=$1 bps=$2 retrans=$3 seconds=$4 streams=$5 reverse=$6 mibps
  mibps=$(LC_ALL=C awk -v b="$bps" 'BEGIN { v=b/1000000; if (v < 1) v=1; printf "%d", int(v + 0.5) }')
  if (( mibps > 100000 )); then mibps=100000; fi
  printf -v "${prefix}_BPS" '%s' "$bps"
  printf -v "${prefix}_MBPS" '%s' "$mibps"
  printf -v "${prefix}_RETRANS" '%s' "$retrans"
  printf -v "${prefix}_SECONDS" '%s' "$seconds"
  printf -v "${prefix}_STREAMS" '%s' "$streams"
  printf -v "${prefix}_REVERSE" '%s' "$reverse"
}

iperf3_show_result() {
  local prefix=$1 label=$2
  local bps="" mbps="" retr="" secs="" streams="" rev=""
  case "$prefix" in
    IPERF3_MULTI)
      bps=$IPERF3_MULTI_BPS; mbps=$IPERF3_MULTI_MBPS; retr=$IPERF3_MULTI_RETRANS
      secs=$IPERF3_MULTI_SECONDS; streams=$IPERF3_MULTI_STREAMS; rev=$IPERF3_MULTI_REVERSE ;;
    IPERF3_SINGLE)
      bps=$IPERF3_SINGLE_BPS; mbps=$IPERF3_SINGLE_MBPS; retr=$IPERF3_SINGLE_RETRANS
      secs=$IPERF3_SINGLE_SECONDS; streams=$IPERF3_SINGLE_STREAMS; rev=$IPERF3_SINGLE_REVERSE ;;
    *) warn "未知 iperf3 结果前缀：$prefix"; return 1 ;;
  esac
  local direction="客户端→服务端（上传）" text
  [[ "$rev" != 1 ]] || direction="服务端→客户端（下载）"
  text="$label：${mbps} Mbps（${bps} bit/s，${secs}s，${streams:-?} 流，$direction"
  if [[ "$retr" =~ ^[0-9]+$ ]] && (( retr > 0 )); then text+="，发送侧重传 ${retr}"; fi
  say "  • ${text}）"
  if (( mbps == 100000 )) && LC_ALL=C awk -v b="$bps" 'BEGIN { exit !(b > 100000000000) }'; then
    warn "实测吞吐超过 100000 Mbps 上限，已按 100000 Mbps 参与计算"
  fi
}

iperf3_measure_live() {
  local streams=$1 prefix=$2
  local result tmpdir pid host server_rc=0 deadline parsed
  detect_interface
  host=$(detect_iperf3_host)
  tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/tcp-tune-iperf3.XXXXXX") || { warn "无法创建 iperf3 临时目录"; return 1; }
  result="$tmpdir/result.json"
  iperf3 -s --one-off -J -p "$IPERF3_PORT" > "$result" 2> "$tmpdir/stderr.log" &
  pid=$!
  sleep 1
  if ! kill -0 "$pid" 2>/dev/null; then
    warn "iperf3 服务端启动失败（端口 $IPERF3_PORT 可能被占用，或不支持 --one-off/-J）"
    sed -n '1,3p' "$tmpdir/stderr.log" >&2 || true
    rm -rf -- "$tmpdir"
    return 1
  fi
  say "已启动临时 iperf3 服务端（TCP $IPERF3_PORT，单次测速后自动退出）。"
  if (( streams > 1 )); then
    say "请在家里电脑执行【多线程容量】命令（-P $streams；-R 表示由服务端发往客户端）："
  else
    say "请在家里电脑执行【单线程基准】命令（-P 1；-R 表示由服务端发往客户端）："
  fi
  say
  say "    iperf3 -c $host -p $IPERF3_PORT -t 10 -P $streams -R"
  say
  say "若 $host 是内网地址，请替换为服务器公网 IP；并在防火墙/安全组放行 TCP $IPERF3_PORT。"
  say "等待客户端连接（最长 ${IPERF3_WAIT} 秒，Ctrl-C 可取消）..."
  deadline=$((SECONDS + IPERF3_WAIT))
  while kill -0 "$pid" 2>/dev/null; do
    if (( SECONDS >= deadline )); then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      warn "等待 iperf3 客户端超时（${IPERF3_WAIT} 秒），未取得测速结果"
      rm -rf -- "$tmpdir"
      return 1
    fi
    sleep 1
  done
  wait "$pid" || server_rc=$?
  if (( server_rc != 0 )) || [[ ! -s "$result" ]]; then
    warn "iperf3 服务端未取得有效结果（退出码 $server_rc）"
    sed -n '1,5p' "$tmpdir/stderr.log" >&2 || true
    rm -rf -- "$tmpdir"
    return 1
  fi
  if ! parsed=$(parse_iperf3_json "$result"); then
    warn "无法解析 iperf3 JSON 结果：$result"
    rm -rf -- "$tmpdir"
    return 1
  fi
  rm -rf -- "$tmpdir"
  local bps retrans seconds found_streams reverse
  IFS=$'\t' read -r bps retrans seconds found_streams reverse <<< "$parsed"
  if ! LC_ALL=C awk -v b="$bps" 'BEGIN { exit !(b + 0 > 0) }'; then
    warn "iperf3 结果中的吞吐为 0 或无效（可能测速未完成 / 客户端只用单端统计）"
    return 1
  fi
  iperf3_store_result "$prefix" "$bps" "$retrans" "$seconds" "$found_streams" "$reverse"
  return 0
}

iperf3_measure() {
  iperf3_require
  if ! is_uint "$IPERF3_PORT" || (( IPERF3_PORT > 65535 )); then die "--iperf3-port 必须是 1-65535 的端口"; fi
  if ! is_uint "$IPERF3_WAIT" || (( IPERF3_WAIT < 5 || IPERF3_WAIT > 3600 )); then die "--iperf3-wait 必须是 5-3600 的秒数"; fi
  if ! is_uint "$IPERF3_STREAMS" || (( IPERF3_STREAMS < 2 || IPERF3_STREAMS > 64 )); then die "--iperf3-streams 必须是 2-64"; fi
  case "$IPERF3_MODE" in both|single) ;; *) die "--iperf3-mode 必须是 both 或 single" ;; esac

  IPERF3_MBPS=""
  IPERF3_MULTI_BPS=""; IPERF3_MULTI_MBPS=""
  IPERF3_SINGLE_BPS=""; IPERF3_SINGLE_MBPS=""

  local file parsed bps retr secs streams reverse prefix capacity ratio
  if ((${#IPERF3_RESULT_FILES[@]})); then
    for file in "${IPERF3_RESULT_FILES[@]}"; do
      [[ -f "$file" && -r "$file" ]] || { warn "无法读取 iperf3 JSON 文件：$file"; return 1; }
      if ! parsed=$(parse_iperf3_json "$file"); then
        warn "无法解析 iperf3 JSON 结果：$file"
        return 1
      fi
      IFS=$'\t' read -r bps retr secs streams reverse <<< "$parsed"
      if ! LC_ALL=C awk -v b="$bps" 'BEGIN { exit !(b + 0 > 0) }'; then
        warn "iperf3 结果中的吞吐为 0 或无效：$file"
        return 1
      fi
      if (( streams <= 1 )); then prefix=IPERF3_SINGLE; else prefix=IPERF3_MULTI; fi
      iperf3_store_result "$prefix" "$bps" "$retr" "$secs" "$streams" "$reverse"
      info "读取已有 iperf3 JSON（${streams:-?} 流）：$file"
      if [[ "$prefix" == IPERF3_MULTI ]]; then
        iperf3_show_result IPERF3_MULTI "多线程实测"
      else
        iperf3_show_result IPERF3_SINGLE "单线程实测"
      fi
    done
  else
    if [[ "$IPERF3_MODE" == single ]]; then
      say "iperf3 实测：仅单线程（-P 1）。单线程吞吐会直接作为带宽输入，可能低于线路容量。"
      if ! iperf3_measure_live 1 IPERF3_SINGLE; then return 1; fi
      iperf3_show_result IPERF3_SINGLE "单线程实测"
    else
      say "iperf3 实测分两步：先用 ${IPERF3_STREAMS} 线程测带宽瓶颈，再用 1 线程测单流可达速度。"
      say "请按提示分两次执行客户端命令；两次都完成后再自动计算参数（Ctrl-C 可取消）。"
      if ! iperf3_measure_live "$IPERF3_STREAMS" IPERF3_MULTI; then return 1; fi
      iperf3_show_result IPERF3_MULTI "多线程实测"
      if iperf3_measure_live 1 IPERF3_SINGLE; then
        iperf3_show_result IPERF3_SINGLE "单线程实测"
      else
        warn "单线程基准未取得结果；继续使用多线程容量调优（不计算单线程利用率）"
      fi
    fi
  fi

  if [[ -z "$IPERF3_MULTI_MBPS" && -n "$IPERF3_SINGLE_MBPS" ]]; then
    if [[ "$IPERF3_MODE" == single && ${#IPERF3_RESULT_FILES[@]} -eq 0 ]]; then
      info "已选择仅单线程模式：按单线程吞吐作为带宽输入；需要更接近容量的估算时可选 both"
    else
      warn "只拿到单线程结果，无法确认带宽瓶颈；将按单线程吞吐作为带宽输入（建议补多线程结果）"
    fi
  elif [[ -z "$IPERF3_MULTI_MBPS" && -z "$IPERF3_SINGLE_MBPS" ]]; then
    warn "没有可用的 iperf3 测试结果"
    return 1
  fi

  capacity=0
  if [[ -n "$IPERF3_MULTI_MBPS" ]]; then capacity=$IPERF3_MULTI_MBPS; fi
  if [[ -n "$IPERF3_SINGLE_MBPS" ]] && (( IPERF3_SINGLE_MBPS > capacity )); then
    if [[ -n "$IPERF3_MULTI_MBPS" ]]; then
      warn "单线程实测（$IPERF3_SINGLE_MBPS Mbps）高于多线程（$IPERF3_MULTI_MBPS Mbps）；按较大值作为容量（可能测速受干扰）"
    fi
    capacity=$IPERF3_SINGLE_MBPS
  fi
  (( capacity > 0 )) || { warn "没有可用的 iperf3 测试结果"; return 1; }
  IPERF3_MBPS=$capacity

  if [[ -n "$IPERF3_MULTI_MBPS" && -n "$IPERF3_SINGLE_MBPS" ]]; then
    ratio=$(( IPERF3_SINGLE_MBPS * 100 / IPERF3_MULTI_MBPS ))
    info "单线程 / 多线程 = ${IPERF3_SINGLE_MBPS} / ${IPERF3_MULTI_MBPS} Mbps（${ratio}%）"
    if (( ratio < 80 )); then
      if (( CURVE_EXPLICIT == 0 )); then
        if [[ "$CURVE" != "1.0" ]]; then
          CURVE="1.0"; CURVE_STEP=10; CURVE_PCT=100
          info "单流利用率偏低：已把缓冲/队列倍率 CURVE 提到 1.0，优先单流窗口（可用 --curve 覆盖）"
        fi
      else
        info "单流利用率偏低；保留你指定的 CURVE=$CURVE，必要时可考虑 --curve 1.0"
      fi
    fi
  fi
  info "用于计算的带宽容量：${IPERF3_MBPS} Mbps"
  return 0
}

validate_inputs() {
  local name value
  for name in LOCAL_MBPS SERVER_MBPS RTT_MS MEMORY_MIB; do
    value=${!name}
    is_uint "$value" || die "$name 必须是大于 0 的整数（当前：${value:-空}）"
    printf -v "$name" '%s' "$(norm_uint "$value")"   # 0100 -> 100，杜绝八进制误读
  done
  ((LOCAL_MBPS <= 100000)) || die "本地带宽不能超过 100000 Mbps"
  ((SERVER_MBPS <= 100000)) || die "服务器带宽不能超过 100000 Mbps"
  ((RTT_MS <= 10000)) || die "RTT 不能超过 10000 ms"
  ((MEMORY_MIB >= 64 && MEMORY_MIB <= 1048576)) || die "内存范围必须是 64-1048576 MiB"
  if [[ "$MAX_BUFFER_MIB" == auto || "$MAX_BUFFER_MIB" == 0 ]]; then
    MAX_BUFFER_MIB=""
  elif [[ -n "$MAX_BUFFER_MIB" ]]; then
    is_uint "$MAX_BUFFER_MIB" || die "--max-buffer-mib 必须是 auto 或 1-256 的正整数（当前：$MAX_BUFFER_MIB）"
    MAX_BUFFER_MIB=$(norm_uint "$MAX_BUFFER_MIB")
    (( MAX_BUFFER_MIB >= 1 && MAX_BUFFER_MIB <= 256 )) || die "--max-buffer-mib 范围是 1-256（MiB）"
  fi
  [[ "$NIC_TUNE" == 0 || "$NIC_TUNE" == 1 ]] || die "NIC_TUNE 必须是 0 或 1"
  normalize_curve
  [[ "$PROFILE" != single ]] || PROFILE=streaming
  case "$PROFILE" in balanced|streaming|latency|bulk) ;; *) die "未知场景：$PROFILE" ;; esac
  case "$RETRANS_POLICY" in throughput|balanced) ;; *) die "retrans-policy 必须是 throughput 或 balanced" ;; esac
  case "$QDISC_REQUEST" in auto|fq|fq_pie|cake) ;; *) die "未知 qdisc：$QDISC_REQUEST" ;; esac
  case "$CC_REQUEST" in auto|bbr|cubic) ;; *) die "未知拥塞控制：$CC_REQUEST" ;; esac
  case "$ROLE" in host|router) ;; *) die "role 必须是 host 或 router" ;; esac
  case "$TUNE_RPS" in auto|on|off) ;; *) die "rps 必须是 auto、on 或 off" ;; esac
  if [[ -n "$CAKE_RATE_MBPS" ]]; then
    is_uint "$CAKE_RATE_MBPS" || die "cake-rate-mbps 必须是正整数"
    CAKE_RATE_MBPS=$(norm_uint "$CAKE_RATE_MBPS")
    (( CAKE_RATE_MBPS <= 100000 )) || die "cake-rate-mbps 不能超过 100000"
  fi
  case "$SHAPE_REQUEST" in
    auto|adapt|off) ;;
    *)
      is_uint "$SHAPE_REQUEST" || die "shape 必须是 auto、adapt、off 或正整数 Mbps（当前：${SHAPE_REQUEST:-空}）"
      SHAPE_REQUEST=$(norm_uint "$SHAPE_REQUEST")
      (( SHAPE_REQUEST <= 100000 )) || die "shape 不能超过 100000 Mbps"
      ;;
  esac
  case "$FQ_PIE_FLOWS_REQUEST" in
    auto) ;;
    *)
      is_uint "$FQ_PIE_FLOWS_REQUEST" || die "fq-pie-flows 必须是 auto 或正整数（当前：${FQ_PIE_FLOWS_REQUEST:-空}）"
      FQ_PIE_FLOWS_REQUEST=$(norm_uint "$FQ_PIE_FLOWS_REQUEST")
      (( FQ_PIE_FLOWS_REQUEST >= 256 && FQ_PIE_FLOWS_REQUEST <= 65536 )) || die "fq-pie-flows 范围是 256-65536"
      ;;
  esac
  case "$FQ_MAXRATE_REQUEST" in
    auto|off) ;;
    *)
      is_uint "$FQ_MAXRATE_REQUEST" || die "fq-maxrate-mbps 必须是 auto、off 或正整数（当前：${FQ_MAXRATE_REQUEST:-空}）"
      FQ_MAXRATE_REQUEST=$(norm_uint "$FQ_MAXRATE_REQUEST")
      (( FQ_MAXRATE_REQUEST <= 100000 )) || die "fq-maxrate-mbps 不能超过 100000 Mbps"
      ;;
  esac
  [[ "$IFACE" == auto || ( "$IFACE" != -* && "$IFACE" =~ ^[a-zA-Z0-9_.:@-]+$ ) ]] || die "网卡名称含有非法字符"
}

normalize_curve() {
  local frac hundredths
  case "$CURVE" in
    # 纯整数解析，避免 LC_NUMERIC 区域设置导致小数点误读；支持一位与两位小数
    0.[0-9])
      frac=${CURVE#0.}
      (( 10#$frac >= 1 )) || die "curve 必须是 0.1-1.0（当前：$CURVE）"
      CURVE_STEP=$(( 10#$frac ))
      CURVE_PCT=$(( CURVE_STEP * 10 ))
      ;;
    0.[0-9][0-9])
      frac=${CURVE#0.}
      hundredths=$(( 10#$frac ))
      (( hundredths >= 10 && hundredths <= 100 )) || die "curve 必须是 0.1-1.0（当前：$CURVE）"
      CURVE_PCT=$hundredths
      CURVE_STEP=$(( (hundredths + 5) / 10 ))
      ;;
    1|1.0|1.00) CURVE_STEP=10; CURVE_PCT=100; CURVE="1.0" ;;
    10)        CURVE_STEP=10; CURVE_PCT=100; CURVE="1.0" ;;
    [1-9])     CURVE_STEP=$(( 10#$CURVE )); CURVE_PCT=$(( CURVE_STEP * 10 )); CURVE="0.$CURVE" ;;
    *) die "curve 必须是 0.1-1.0（也兼容旧写法 1-10；支持两位小数如 0.75）" ;;
  esac
}

detect_default_interface() {
  command -v ip >/dev/null 2>&1 || return 1
  local iface=""
  iface=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}' || true)
  [[ -n "$iface" ]] || iface=$(ip -6 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}' || true)
  [[ -n "$iface" ]] || return 1
  printf '%s' "$iface"
}

detect_interface() {
  if [[ "$IFACE" == auto ]]; then
    command -v ip >/dev/null 2>&1 || die "自动检测网卡需要 iproute2"
    IFACE=$(detect_default_interface || true)
    if [[ -z "$IFACE" ]] && is_interactive; then IFACE=$(prompt_interface); fi
  fi
  [[ -n "$IFACE" && -d "$SYS_NET_DIR/$IFACE" ]] || die "无法找到出口网卡：${IFACE:-空}；可通过 --interface 显式指定"
  MTU=$(cat "$SYS_NET_DIR/$IFACE/mtu" 2>/dev/null || true)
  is_uint "$MTU" || MTU=1500
  CPU_COUNT=$(getconf _NPROCESSORS_ONLN 2>/dev/null || say 1)
  is_uint "$CPU_COUNT" || CPU_COUNT=1
  RX_QUEUES=$(find "$SYS_NET_DIR/$IFACE/queues" -maxdepth 1 -type d -name 'rx-*' 2>/dev/null | wc -l)
  TX_QUEUES=$(find "$SYS_NET_DIR/$IFACE/queues" -maxdepth 1 -type d -name 'tx-*' 2>/dev/null | wc -l)
  RX_QUEUES=$(norm_uint "${RX_QUEUES//[[:space:]]/}")
  TX_QUEUES=$(norm_uint "${TX_QUEUES//[[:space:]]/}")
  ((RX_QUEUES > 0)) || RX_QUEUES=1
  ((TX_QUEUES > 0)) || TX_QUEUES=1
}

prompt_interface() {
  local directory name answer default="" names=""
  for directory in "$SYS_NET_DIR"/*; do
    [[ -d "$directory" ]] || continue
    name=${directory##*/}
    [[ "$name" != lo ]] || continue
    names+=" ${name}"; [[ -n "$default" ]] || default=$name
  done
  [[ -n "$default" ]] || die "未找到可用网卡；请检查网络设备与 iproute2"
  warn "未检测到默认路由，请手动选择出口网卡。可选：$names"
  while true; do
    answer=$(prompt_default "出口网卡" "$default") || return 1
    if [[ "$answer" != -* && "$answer" =~ ^[a-zA-Z0-9_.:@-]+$ && -d "$SYS_NET_DIR/$answer" ]]; then printf '%s' "$answer"; return 0; fi
    warn "网卡不存在或名称无效：$answer；可选：$names"
  done
}

prompt_default() {
  local prompt=$1 default=$2 answer
  read -r -p "$prompt [$default]: " answer || die "输入已结束，操作已取消"
  # 去除首尾空白，避免误敲空格导致校验失败
  answer=${answer#"${answer%%[![:space:]]*}"}
  answer=${answer%"${answer##*[![:space:]]}"}
  printf '%s' "${answer:-$default}"
}

prompt_uint() {
  local prompt=$1 default=$2 lo=$3 hi=$4 answer
  while true; do
    answer=$(prompt_default "$prompt" "$default") || return 1
    answer=$(norm_uint "$answer")
    if [[ "$answer" == 0 && "$lo" == 0 ]] || is_uint "$answer"; then
      if (( answer >= lo && answer <= hi )); then printf '%s' "$answer"; return 0; fi
    fi
    warn "请输入 ${lo}-${hi} 的整数；当前输入：${answer:-空}"
  done
}

prompt_memory() {
  local value
  while true; do
    value=$(prompt_uint "服务器内存（MiB，0=自动检测）" 0 0 1048576) || return 1
    if [[ "$value" == 0 ]] || (( value >= 64 )); then printf '%s' "$value"; return 0; fi
    warn "内存至少需要 64 MiB；输入 0 可自动检测"
  done
}

prompt_curve() {
  local answer
  while true; do
    answer=$(prompt_default "缓冲/队列倍率 0.1-1.0（不改变 BBR 发送增益）" "$CURVE") || return 1
    if (CURVE=$answer; normalize_curve) >/dev/null 2>&1; then printf '%s' "$answer"; return 0; fi
    warn "请输入 0.1-1.0；例如 0.8"
  done
}

option_index() {
  local value=$1 index=1 item
  shift
  for item in "$@"; do
    if [[ "$value" == "$item" ]]; then printf '%s' "$index"; return 0; fi
    index=$((index + 1))
  done
  printf '1'
}

choose_queue() {
  choose_option QDISC_REQUEST "队列算法（整形需要 CAKE）" "$(option_index "$QDISC_REQUEST" fq fq_pie cake auto)" \
    'fq|FQ：BBR 与吞吐优先' 'fq_pie|FQ-PIE：兼顾公平和延迟' \
    'cake|CAKE：整形、公平与抗 bufferbloat' 'auto|自动按场景选择'
  honor_queue_choice
}

choose_cc() {
  choose_option CC_REQUEST "拥塞控制算法" "$(option_index "$CC_REQUEST" bbr cubic auto)" \
    'bbr|BBR（需要内核支持）' 'cubic|使用内核 Cubic' 'auto|优先 BBR，不支持时使用 Cubic'
}

choose_shape() {
  local default=4 shape_hint=1000
  case "$SHAPE_REQUEST" in off) default=1 ;; auto) default=2 ;; adapt) default=3 ;; esac
  choose_option SHAPE_REQUEST "出口整形" "$default" \
    'off|不整形（清除原限速）' 'auto|固定整形：按瓶颈带宽定速' \
    'adapt|自适应：按整机 TCP 重传率调速（需要 systemd）' 'custom|自定义固定速率（Mbps）'
  CAKE_RATE_MBPS=""
  if [[ "$SHAPE_REQUEST" == custom ]]; then
    if is_uint "$LOCAL_MBPS" && is_uint "$SERVER_MBPS"; then shape_hint=$(min "$LOCAL_MBPS" "$SERVER_MBPS"); fi
    SHAPE_REQUEST=$(prompt_uint "整形速率（Mbps）" "$shape_hint" 1 100000) || return 1
  fi
  if [[ "$SHAPE_REQUEST" != off ]]; then
    QDISC_REQUEST=cake
    info "已启用整形，队列选择 CAKE"
  fi
}

choose_max_buffer() {
  local val
  val=$(prompt_uint "单连接最大缓冲上限（MiB，0=按场景与内存自动封顶）" "${MAX_BUFFER_MIB:-0}" 0 256) || return 1
  if [[ "$val" == 0 ]]; then
    MAX_BUFFER_MIB=""
    info "单连接最大缓冲上限已恢复为自动计算"
  else
    MAX_BUFFER_MIB=$val
    info "单连接最大缓冲上限已设为 ${MAX_BUFFER_MIB} MiB"
  fi
}

choose_fq_maxrate() {
  local choice default=1 hint
  case "$FQ_MAXRATE_REQUEST" in
    auto) default=1 ;;
    off) default=2 ;;
    *) default=3 ;;
  esac
  choose_option choice "FQ 每流 pacing 上限（仅 fq 生效，不是整机限速）" "$default" \
    'auto|自动：瓶颈带宽的 96%（推荐，晚高峰抗重传）' \
    'off|关闭：unlimited（追求极限单流速度时）' \
    'custom|手动指定上限（Mbps）'
  case "$choice" in
    auto) FQ_MAXRATE_REQUEST=auto ;;
    off) FQ_MAXRATE_REQUEST=off ;;
    custom)
      hint=$FQ_MAXRATE_REQUEST
      if ! is_uint "$hint"; then
        hint=$(min "$LOCAL_MBPS" "$SERVER_MBPS")
        hint=$((hint * 96 / 100))
        (( hint > 0 )) || hint=1
      fi
      FQ_MAXRATE_REQUEST=$(prompt_uint "FQ 每流 pacing 上限（Mbps）" "$hint" 1 100000) || return 1
      ;;
  esac
  info "FQ 每流 pacing 上限：${FQ_MAXRATE_REQUEST}"
}

choose_tuning() {
  local choice cap_label
  while true; do
    cap_label=${MAX_BUFFER_MIB:+${MAX_BUFFER_MIB} MiB}
    cap_label=${cap_label:-自动}
    say "当前选择：${CC_REQUEST} + ${QDISC_REQUEST}，整形 ${SHAPE_REQUEST}，缓冲上限 ${cap_label}"
    choose_option choice "单独调整（其他选择保留）" 1 \
      'queue|队列算法' 'cc|拥塞控制算法' 'shape|整形 / 自适应' \
      'bufcap|单连接最大缓冲上限（MiB）' 'fqpacing|FQ 每流 pacing 上限（晚高峰抗重传）' \
      'back|返回方案预览' \
      'policy|自适应重传策略'
    case "$choice" in
      queue) choose_queue ;;
      cc) choose_cc ;;
      shape) choose_shape ;;
      bufcap) choose_max_buffer ;;
      fqpacing) choose_fq_maxrate ;;
      back) return 0 ;;
      policy) choose_option RETRANS_POLICY "重传策略（仅自适应整形生效）" "$(option_index "$RETRANS_POLICY" throughput balanced)" \
        'throughput|吞吐优先：允许少量重传，恢复更快' 'balanced|均衡：对持续重传更敏感' ;;
    esac
  done
}

choose_option() {
  local target=$1 prompt=$2 default_index=$3 answer index option label marker
  shift 3
  local options=("$@")
  while true; do
    say
    say "${C_BOLD}${prompt}${C_RESET}"
    for index in "${!options[@]}"; do
      option=${options[$index]}
      label=${option#*|}
      marker=""
      if [[ $((index + 1)) -eq $default_index ]]; then marker='（默认）'; fi
      printf '  %d) %s%s\n' "$((index + 1))" "$label" "$marker"
    done
    read -r -p "请选择 [$default_index]: " answer || die "输入已结束，操作已取消"
    answer=${answer#"${answer%%[![:space:]]*}"}
    answer=${answer%"${answer##*[![:space:]]}"}
    answer=${answer:-$default_index}
    if is_uint "$answer"; then
      answer=$(norm_uint "$answer")
      if ((answer >= 1 && answer <= ${#options[@]})); then
        option=${options[$((answer - 1))]}
        printf -v "$target" '%s' "${option%%|*}"
        return 0
      fi
    fi
    warn "请输入 1-${#options[@]}"
  done
}

choose_yes_no() {
  local target=$1 prompt=$2 default=${3:-yes} result
  if [[ "$default" == yes ]]; then
    choose_option result "$prompt" 1 'yes|是' 'no|否'
  else
    choose_option result "$prompt" 2 'yes|是' 'no|否'
  fi
  [[ "$result" == yes ]] && printf -v "$target" '%s' 1 || printf -v "$target" '%s' 0
}

choose_iperf3_mode() {
  local choice default=1
  [[ "$IPERF3_MODE" != single ]] || default=2
  choose_option choice "iperf3 测试方式" "$default" \
    'both|单线程 + 多线程（推荐：多线程测容量，单线程测单流）' \
    'single|仅单线程（只需一轮，但可能低估带宽容量）'
  IPERF3_MODE=$choice
  if [[ "$IPERF3_MODE" == both ]]; then
    info "将先测 ${IPERF3_STREAMS} 线程容量，再测 1 线程单流"
  else
    info "将只测 1 线程单流，按单线程吞吐作为带宽输入"
  fi
}

choose_bandwidth_source() {
  local source
  while true; do
    choose_option source "瓶颈带宽来源" 1 \
      'manual|手动输入本地宽带与服务器端口' \
      'iperf3|iperf3 多线程+单线程实测（服务端启动 server，家中客户端测试）'
    case "$source" in
      manual)
        LOCAL_MBPS=$(prompt_uint "本地宽带（Mbps）" "1000" 1 100000) || return 1
        SERVER_MBPS=$(prompt_uint "服务器端口（Mbps）" "1000" 1 100000) || return 1
        return 0
        ;;
      iperf3)
        if ! command -v iperf3 >/dev/null 2>&1; then
          warn "未找到 iperf3；请先安装（apt install iperf3 / dnf install iperf3），或改用手动输入"
          continue
        fi
        if is_interactive && (( ${#IPERF3_RESULT_FILES[@]} == 0 )); then
          choose_iperf3_mode || return 1
        fi
        if iperf3_measure; then
          LOCAL_MBPS=$IPERF3_MBPS; SERVER_MBPS=$IPERF3_MBPS
          info "已把 iperf3 实测容量 ${IPERF3_MBPS} Mbps 同时填入本地宽带与服务器端口"
          return 0
        fi
        warn "iperf3 测速未完成，可重试或改用手动输入"
        ;;
    esac
  done
}

iperf3_tune() {
  local choice
  if is_interactive && (( ${#IPERF3_RESULT_FILES[@]} == 0 )); then
    choose_iperf3_mode || return 0
  fi
  iperf3_measure || die "iperf3 测速失败，未修改任何配置"
  if is_interactive; then
    choose_option choice "如何使用 iperf3 实测结果（${IPERF3_MBPS} Mbps）" 1 \
      'measured|用实测容量作为瓶颈带宽并继续调优（推荐）' \
      'manual|手动输入其他瓶颈带宽' \
      'cancel|取消'
    case "$choice" in
      measured) ;;
      manual)
        LOCAL_MBPS=$(prompt_uint "本地宽带（Mbps）" "${LOCAL_MBPS:-$IPERF3_MBPS}" 1 100000) || return 0
        SERVER_MBPS=$(prompt_uint "服务器端口（Mbps）" "${SERVER_MBPS:-$LOCAL_MBPS}" 1 100000) || return 0
        quick_setup
        return 0
        ;;
      cancel) info "已取消"; return 0 ;;
    esac
  fi
  if [[ -n "$LOCAL_MBPS" || -n "$SERVER_MBPS" ]]; then
    warn "将使用实测容量 ${IPERF3_MBPS} Mbps 覆盖先前指定的带宽参数"
  fi
  LOCAL_MBPS=$IPERF3_MBPS
  SERVER_MBPS=$IPERF3_MBPS
  if [[ -n "$IPERF3_MULTI_MBPS" ]]; then
    info "容量取多线程/单线程中的较大实测值；后续可用 --mbps 改回已知线路容量"
  else
    info "当前按仅单线程实测值 ${IPERF3_MBPS} Mbps 作为带宽输入；后续可用 --mbps 改回已知线路容量"
  fi
  quick_setup
}

wizard() {
  is_interactive || die "wizard 为交互式向导；非交互一键优化请使用：auto 或 quick --yes（详见 --help）"
  require_root
  reset_session_defaults
  say "${C_BOLD}TCP 性能调优向导 v${VERSION}${C_RESET}"
  say "默认：BBR + FQ + 不整形；直接按回车即可采用默认值。"
  say "带宽优先填【可信的瓶颈容量】，可参考同端点多连接测速结果。"
  say "若选 iperf3 实测，会先多线程测容量再单线程测单流；它只代表当前条件，不一定等于线路容量。"
  say "整形模式按此值限制出口；不整形模式用它计算缓冲，不限速。"
  say
  choose_bandwidth_source || return 0
  choose_rtt || return 0
  MEMORY_MIB=$(prompt_memory)
  [[ "$MEMORY_MIB" == "0" ]] && MEMORY_MIB=$(detect_memory_mib)
  choose_option PROFILE "使用场景" 1 \
    'streaming|代理、视频与高吞吐（推荐）' \
    'balanced|综合均衡' \
    'latency|游戏与低延迟' \
    'bulk|大文件传输与多连接下载'
  choose_option ROLE "机器角色" 1 \
    'host|VPS、代理服务器或普通主机（推荐）' \
    'router|路由器、网关或转发设备'
  choose_queue
  choose_cc
  choose_shape
  CURVE=$(prompt_curve)
  choose_max_buffer
  if [[ "$QDISC_REQUEST" == fq || "$QDISC_REQUEST" == auto ]]; then choose_fq_maxrate; fi
  IFACE=$(prompt_default "出口网卡（auto=自动）" "auto")
  choose_option TUNE_RPS "多核网络处理 RPS/RFS（systemd 环境支持开机重放）" 1 \
    'auto|单 RX 队列且多核时自动开启（推荐）' \
    'on|强制开启' \
    'off|关闭'
  choose_yes_no NIC_TUNE "开启 GRO/GSO/TSO 等吞吐型网卡 offload？" no
  choose_yes_no RESOLVE_CONFLICTS "备份并删除包含冲突参数的整个旧 sysctl 文件？" yes
  review_and_apply
}

choose_mode() {
  local selected
  choose_option selected "调优模式" "$(option_index "$MODE_REQUEST" throughput balanced latency cake adaptive)" \
    'throughput|默认方案：BBR + FQ + 不整形（含单流缓冲优化）' \
    'balanced|均衡：BBR + FQ-PIE + 不整形' \
    'latency|低延迟：BBR + FQ-PIE + 不整形（较小缓冲）' \
    'cake|CAKE 固定整形：按瓶颈带宽限速' \
    'adaptive|CAKE 自适应整形：按整机重传率调速'
  set_mode "$selected"
}

prepare_plan() {
  validate_inputs
  detect_interface
  calculate
  find_conflicts
  audit_sysctl_sources
  collect_orphans
}

review_and_apply() {
  local choice saved_verbose
  while true; do
    prepare_plan
    preview_config
    choose_option choice "接下来" 1 \
      'apply|应用以上方案' \
      'details|查看完整参数' \
      'mode|更换调优模式' \
      'link|修改带宽或 RTT' \
      'back|返回 / 取消' \
      'tuning|单独调整队列 / 拥塞控制 / 整形 / 缓冲上限 / FQ pacing'
    case "$choice" in
      apply)
        if (( DRY_RUN )); then info "预览结束，未作修改"; return 0; fi
        if (( ADAPT )) && ! systemd_available; then warn "自适应需要 systemd；请选择其他模式或整形策略"; continue; fi
        if confirm "确认应用到当前服务器？"; then ACTION=apply; apply_config; fi
        return 0 ;;
      details) saved_verbose=$VERBOSE; VERBOSE=1; preview_config; VERBOSE=$saved_verbose ;;
      mode) choose_mode ;;
      link)
        choose_bandwidth_source || return 0
        choose_rtt || return 0 ;;
      tuning) choose_tuning ;;
      back) info "已取消"; return 0 ;;
    esac
  done
}

switch_wizard() {
  is_interactive || die "交互式模式切换需要终端；非交互切换请使用：switch --mode throughput --yes"
  require_root
  if ! load_link_settings; then info "没有可复用的链路参数，先完成首次向导"; wizard; return 0; fi
  load_tuning_settings
  choose_mode
  review_and_apply
}

script_file() {
  [[ -n "$SCRIPT_SOURCE" && -f "$SCRIPT_SOURCE" ]] || die "请先将脚本下载为文件再执行 install/setup；通过 bash -s / 管道一键优化请改用 auto 或 quick --yes"
  printf '%s' "$SCRIPT_SOURCE"
}

validate_cli_install() {
  local source_file
  source_file=$(script_file)
  bash -n "$source_file" || die "脚本语法检查失败，未安装"
  [[ ! -L "$CLI_FILE" ]] || die "$CLI_FILE 是符号链接，拒绝覆盖；请检查后手动处理"
  if [[ -e "$CLI_FILE" ]]; then
    [[ -f "$CLI_FILE" ]] || die "$CLI_FILE 不是普通文件，拒绝覆盖"
    grep -Fxq '# tcp-tune.sh - throughput-oriented Linux TCP/qdisc tuning assistant' "$CLI_FILE" || die "$CLI_FILE 已被其他程序使用，拒绝覆盖"
  fi
}

install_cli() {
  local source_file tmp
  validate_cli_install
  source_file=$(script_file)
  if (( DRY_RUN )); then info "预览：将安装命令到 $CLI_FILE；未作修改"; return 0; fi
  require_root
  if [[ "$source_file" -ef "$CLI_FILE" ]]; then ok "tcp-tune 命令已是当前脚本"; return 0; fi
  install -d -m 0755 "$(dirname "$CLI_FILE")"
  tmp=$(mktemp "${CLI_FILE}.XXXXXX")
  if ! install -m 0755 "$source_file" "$tmp"; then rm -f -- "$tmp"; die "无法复制命令到 $CLI_FILE"; fi
  if ! mv -f -- "$tmp" "$CLI_FILE"; then rm -f -- "$tmp"; die "无法安装命令到 $CLI_FILE"; fi
  ok "已安装命令：$CLI_FILE（v$VERSION）"
  info "后续可用：sudo tcp-tune status；sudo tcp-tune switch --mode throughput --yes"
}

detect_default_bandwidth_mbps() {
  local iface speed=""
  iface=$IFACE
  [[ "$iface" != auto ]] || iface=$(detect_default_interface || true)
  if [[ -n "$iface" && -r "$SYS_NET_DIR/$iface/speed" ]]; then
    speed=$(cat "$SYS_NET_DIR/$iface/speed" 2>/dev/null || true)
  fi
  # 虚拟网卡（virtio 等）常上报 -1 或 10000，而跨境 VPS 实际单流/家用宽带瓶颈多在 300-500 Mbps；
  # 零参数自动模式下按 <500 Mbps 的真实物理速率或保守默认 500 Mbps 估算，避免缓冲过大引发突发高重传。
  if [[ "$speed" =~ ^[0-9]+$ ]] && (( 10#$speed >= 10 && 10#$speed < 500 )); then
    printf '%s' "$((10#$speed))"
  else
    printf '500'
  fi
}

quick_setup() {
  local bandwidth
  if [[ -z "$LOCAL_MBPS" && -z "$SERVER_MBPS" ]]; then
    if is_interactive && (( ! DRY_RUN )); then
      say "快速优化：选择瓶颈带宽来源；默认 BBR + FQ + 不整形。"
      choose_bandwidth_source || return 0
    else
      bandwidth=$(detect_default_bandwidth_mbps)
      LOCAL_MBPS=$bandwidth; SERVER_MBPS=$bandwidth
      info "非交互模式未指定带宽，采用默认值 ${bandwidth} Mbps（可用 --mbps N 指定实际瓶颈带宽）"
    fi
  fi
  [[ -n "$LOCAL_MBPS" && -n "$SERVER_MBPS" ]] || die "请用 --mbps N，或同时提供 --local-mbps N 与 --server-mbps N"
  if [[ -z "$RTT_MS" && -z "$RTT_HOST" ]]; then
    if is_interactive && (( ! DRY_RUN )); then
      choose_rtt || return 0
    else
      info "非交互模式未指定 RTT，依次探测移动（$RTT_MOBILE_HOST）/ 电信（$RTT_TELECOM_HOST）线路..."
      if measure_rtt "$RTT_MOBILE_HOST"; then
        RTT_LINE=mobile
      elif measure_rtt "$RTT_TELECOM_HOST"; then
        RTT_LINE=telecom
      else
        RTT_MS=150; RTT_HOST=""; RTT_LINE=""; RTT_SOURCE="default"
        warn "移动与电信 ICMP 测速均不可达，非交互模式回退采用默认 RTT 150 ms（建议后续用 --rtt-ms 实测值微调）"
      fi
    fi
  elif [[ -n "$RTT_HOST" && "$RTT_SOURCE" != ping ]]; then
    measure_rtt "$RTT_HOST" || die "RTT 测试失败；可改用 --rtt-line telecom、--rtt-host 目标 或 --rtt-ms 实测值重试；未修改网络"
  fi
  if is_interactive && (( ! DRY_RUN && ! TUNING_EXPLICIT )); then choose_mode; fi
  # 交互式 quick / iperf3：进入统一的选项复核菜单（可继续改带宽/模式/高级项），
  # 与 wizard 的 review_and_apply 流程保持一致；setup 仍需保留安装 CLI 的确认路径。
  if is_interactive && (( ! DRY_RUN )) && [[ "$ACTION" != setup ]]; then
    review_and_apply
    return 0
  fi
  prepare_plan
  preview_config
  if (( DRY_RUN )); then info "预览结束，未安装命令、未修改网络或配置"; return 0; fi
  require_root
  if [[ "$ACTION" == setup ]]; then
    # 管道运行或目标文件冲突在任何网络变更前明确拒绝；待网络应用成功后再落盘 CLI。
    validate_cli_install
    if confirm "确认应用以上方案并安装 tcp-tune 命令？"; then apply_config; install_cli; else info "已取消"; fi
  else
    if confirm "确认应用以上方案？"; then apply_config; else info "已取消"; fi
  fi
}

main_menu() {
  local choice
  while true; do
    say "${C_BOLD}TCP 性能优化工具 v${VERSION}${C_RESET}"
    say "运行文件：$(running_script_path)"
    say "默认 BBR + FQ + 不整形；切换模式复用已保存的链路参数"
    say '  1) 完整向导（所有设置）'
    say '  2) 查看当前网络状态'
    say '  3) 恢复最近一次备份'
    say '  4) 卸载并恢复初始设置'
    say '  5) 显示命令行帮助'
    say '  6) 单独测试 RTT（选择线路）'
    say '  7) 切换调优模式'
    say '  8) 快速优化（推荐：带宽、RTT、模式）'
    say '  9) 单独调整队列 / 拥塞控制 / 整形 / 缓冲上限 / FQ pacing'
    say ' 10) iperf3 多线程+单线程测速并据此调优（家中客户端配合）'
    say '  0) 退出'
    read -r -p '请选择 [8]: ' choice || return 0
    choice=${choice#"${choice%%[![:space:]]*}"}
    choice=${choice%"${choice##*[![:space:]]}"}
    choice=$(norm_uint "${choice:-8}")
    case "$choice" in
      1) ACTION=wizard; wizard ;;
      2) ACTION=status; IFACE=auto; status ;;
      3) ACTION=restore; restore_latest ;;
      4) ACTION=uninstall; IFACE=auto; UNINSTALL_REMOVE_CLI=0; UNINSTALL_PURGE=0; uninstall_config ;;
      5) usage ;;
      6) reset_session_defaults; if choose_rtt; then :; fi ;;
      7) ACTION=switch; switch_wizard ;;
      8) ACTION=quick; reset_session_defaults; quick_setup ;;
      9)
        ACTION=switch
        require_root
        if load_link_settings; then load_tuning_settings; choose_tuning; review_and_apply
        else info "尚无已应用的链路参数，请先进行快速优化或完整向导"; fi ;;
      10) ACTION=iperf3; reset_session_defaults; iperf3_tune ;;
      0) info "已退出"; return 0 ;;
      *) warn "无效选项：$choice" ;;
    esac
  done
}

confirm() {
  local prompt=$1 answer
  (( ASSUME_YES || NON_INTERACTIVE )) && return 0
  [[ -t 0 ]] || die "非交互执行需明确添加 --yes 或 --non-interactive"
  read -r -p "$prompt [Y/n]: " answer || return 1
  answer=${answer#"${answer%%[![:space:]]*}"}
  answer=${answer%"${answer##*[![:space:]]}"}
  [[ -z "$answer" || "$answer" =~ ^[Yy]$ ]]
}

cc_available() {
  local cc=$1 available
  available=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)
  [[ " $available " == *" $cc "* ]]
}

select_congestion_control() {
  case "$CC_REQUEST" in
    bbr) CC=bbr ;;
    cubic) CC=cubic ;;
    auto)
      if cc_available bbr; then
        CC=bbr
      elif command -v modinfo >/dev/null 2>&1 && modinfo tcp_bbr >/dev/null 2>&1; then
        CC=bbr
      else
        CC=cubic
      fi
      ;;
  esac
}

select_qdisc() {
  if [[ -n "$SHAPE_KBIT" || -n "$CAKE_RATE_MBPS" ]]; then
    # 需要整形时只能用 cake
    QDISC=cake
    [[ "$QDISC_REQUEST" == auto || "$QDISC_REQUEST" == cake ]] || \
      warn "已启用整形，qdisc 由 ${QDISC_REQUEST} 改为 cake（只有 cake 能可靠整形）"
  elif [[ "$QDISC_REQUEST" != auto ]]; then
    QDISC=$QDISC_REQUEST
  elif [[ "$ROLE" == router ]]; then
    QDISC=cake
  elif [[ "$PROFILE" == latency || "$PROFILE" == balanced ]]; then
    QDISC=fq_pie
  else
    QDISC=fq
  fi
}

calculate() {
  local bottleneck recv_factor send_factor profile_backlog socket_floor
  local profile_recv_cap profile_send_cap tier_recv_cap tier_send_cap recv_mem_cap send_mem_cap
  local recv_min send_min user_cap_bytes shape_auto cpu_shape_cap qdisc_mem_cap tsq_target tsq_min tsq_max _cap_var
  # 向导/应用可能重复计算；不能残留上一次 adapt 模式。
  ADAPT=0
  FQ_MAXRATE_KBIT=""
  bottleneck=$(min "$LOCAL_MBPS" "$SERVER_MBPS")
  BDP_BYTES=$((bottleneck * RTT_MS * 125))

  # 按场景与 curve（CURVE_PCT=10..100，默认 80）分别推导接收与发送 BDP 倍率（百分比）：
  # 现代内核（Linux 6.6+ 动态比例 ~75%，旧内核 50%）下 2.0×~2.4×BDP 的 tcp_rmem 已足够支撑满速窗口；
  # 发送侧 sk_sndbuf 无 50% 折算且直接控制本机向限速端口（如 DMIT/运营商 Policer）的突发注入上限，
  # 将发送缓冲控制在 ~1.5×-1.85×BDP 可有效抑制 BBRv1 Startup / extra_acked 超发引起的高重传风暴。
  case "$PROFILE" in
    latency)
      recv_factor=$((120 + CURVE_PCT / 2))
      send_factor=$((100 + CURVE_PCT / 2))
      profile_backlog=6
      profile_recv_cap=$((16 * 1048576))
      profile_send_cap=$((16 * 1048576))
      socket_floor=$((1 * 1048576))
      ;;
    balanced)
      recv_factor=$((130 + CURVE_PCT * 3 / 4))
      send_factor=$((110 + CURVE_PCT / 2))
      profile_backlog=8
      profile_recv_cap=$((32 * 1048576))
      profile_send_cap=$((32 * 1048576))
      socket_floor=$((2 * 1048576))
      ;;
    streaming)
      recv_factor=$((140 + CURVE_PCT))
      send_factor=$((110 + CURVE_PCT * 3 / 4))
      profile_backlog=12
      profile_recv_cap=$((64 * 1048576))
      profile_send_cap=$((48 * 1048576))
      socket_floor=$((4 * 1048576))
      ;;
    bulk)
      recv_factor=$((160 + CURVE_PCT * 5 / 4))
      send_factor=$((125 + CURVE_PCT))
      profile_backlog=18
      profile_recv_cap=$((96 * 1048576))
      profile_send_cap=$((64 * 1048576))
      socket_floor=$((4 * 1048576))
      ;;
  esac

  RECV_TARGET_BYTES=$((BDP_BYTES * recv_factor / 100))
  SEND_TARGET_BYTES=$((BDP_BYTES * send_factor / 100))

  # ── 内存分档与全局 tcp_mem 模型 ───────────────────────────────
  if (( MEMORY_MIB < 768 )); then
    tier_recv_cap=$((16 * 1048576)); tier_send_cap=$((12 * 1048576))
  elif (( MEMORY_MIB < 1536 )); then
    tier_recv_cap=$((32 * 1048576)); tier_send_cap=$((24 * 1048576))
  elif (( MEMORY_MIB < 3072 )); then
    tier_recv_cap=$((48 * 1048576)); tier_send_cap=$((36 * 1048576))
  elif (( MEMORY_MIB < 6144 )); then
    tier_recv_cap=$((64 * 1048576)); tier_send_cap=$((48 * 1048576))
  else
    tier_recv_cap=$((96 * 1048576)); tier_send_cap=$((64 * 1048576))
  fi

  if [[ "$PROFILE" == streaming || "$PROFILE" == bulk ]]; then
    if (( MEMORY_MIB <= 4096 )); then
      TCP_MEM_MAX_BYTES=$((MEMORY_MIB * 1048576 * 3 / 16))
    else
      TCP_MEM_MAX_BYTES=$((768 * 1048576 + (MEMORY_MIB - 4096) * 1048576 / 12))
    fi
    TCP_MEM_MAX_BYTES=$(clamp "$(align_down "$TCP_MEM_MAX_BYTES" 1048576)" "$((12 * 1048576))" "$((4096 * 1048576))")
    TCP_MEM_HIGH_BYTES=$(align_down "$((TCP_MEM_MAX_BYTES * 3 / 4))" 1048576)
    TCP_MEM_LOW_BYTES=$(align_down "$((TCP_MEM_MAX_BYTES / 2))" 1048576)
  else
    if (( MEMORY_MIB <= 4096 )); then
      TCP_MEM_MAX_BYTES=$((MEMORY_MIB * 1048576 / 8))
    else
      TCP_MEM_MAX_BYTES=$((512 * 1048576 + (MEMORY_MIB - 4096) * 1048576 / 16))
    fi
    TCP_MEM_MAX_BYTES=$(clamp "$(align_down "$TCP_MEM_MAX_BYTES" 1048576)" "$((8 * 1048576))" "$((2048 * 1048576))")
    TCP_MEM_HIGH_BYTES=$(align_down "$((TCP_MEM_MAX_BYTES * 3 / 4))" 1048576)
    TCP_MEM_LOW_BYTES=$(align_down "$((TCP_MEM_MAX_BYTES / 2))" 1048576)
  fi

  if [[ -n "$MAX_BUFFER_MIB" ]]; then
    user_cap_bytes=$((MAX_BUFFER_MIB * 1048576))
    recv_mem_cap=$(min "$((TCP_MEM_HIGH_BYTES / 3))" "$user_cap_bytes")
    send_mem_cap=$(min "$((TCP_MEM_HIGH_BYTES / 4))" "$user_cap_bytes")
  else
    recv_mem_cap=$(min "$((TCP_MEM_HIGH_BYTES / 3))" "$(min "$profile_recv_cap" "$tier_recv_cap")")
    send_mem_cap=$(min "$((TCP_MEM_HIGH_BYTES / 4))" "$(min "$profile_send_cap" "$tier_send_cap")")
  fi
  for _cap_var in recv_mem_cap send_mem_cap; do
    if (( ${!_cap_var} >= 1048576 )); then
      printf -v "$_cap_var" '%s' "$(align_down "${!_cap_var}" 1048576)"
    else
      printf -v "$_cap_var" '%s' "$(align_down "${!_cap_var}" 262144)"
      if (( ${!_cap_var} < 262144 )); then printf -v "$_cap_var" '%s' 262144; fi
    fi
  done

  PAGE_SIZE=$(getconf PAGESIZE 2>/dev/null || say 4096)
  is_uint "$PAGE_SIZE" || PAGE_SIZE=4096
  TCP_MEM_PAGES="$((TCP_MEM_LOW_BYTES / PAGE_SIZE)) $((TCP_MEM_HIGH_BYTES / PAGE_SIZE)) $((TCP_MEM_MAX_BYTES / PAGE_SIZE))"

  recv_min=$(min "$socket_floor" "$recv_mem_cap")
  send_min=$(min "$socket_floor" "$send_mem_cap")
  if (( recv_mem_cap >= 1048576 )); then
    RECV_BUFFER_BYTES=$(align_up "$RECV_TARGET_BYTES" 1048576)
  else
    RECV_BUFFER_BYTES=$(align_up "$RECV_TARGET_BYTES" 262144)
  fi
  if (( send_mem_cap >= 1048576 )); then
    SEND_BUFFER_BYTES=$(align_up "$SEND_TARGET_BYTES" 1048576)
  else
    SEND_BUFFER_BYTES=$(align_up "$SEND_TARGET_BYTES" 262144)
  fi
  RECV_BUFFER_BYTES=$(clamp "$RECV_BUFFER_BYTES" "$recv_min" "$recv_mem_cap")
  SEND_BUFFER_BYTES=$(clamp "$SEND_BUFFER_BYTES" "$send_min" "$send_mem_cap")
  SEND_BUFFER_BYTES=$(min "$SEND_BUFFER_BYTES" "$RECV_BUFFER_BYTES")

  # 初始 TCP 缓冲（tcp_rmem/tcp_wmem 中间值）按内存与场景保守分档：
  # 保留 tcp_moderate_rcvbuf=1 自动调节，避免初始缓冲过大引起新建连接突发或高并发内存压力。
  case "$PROFILE" in
    latency)
      RECV_DEFAULT_BYTES=131072
      SEND_DEFAULT_BYTES=16384
      ;;
    balanced)
      RECV_DEFAULT_BYTES=131072
      SEND_DEFAULT_BYTES=32768
      ;;
    streaming)
      if (( MEMORY_MIB < 1536 )); then
        RECV_DEFAULT_BYTES=131072
        SEND_DEFAULT_BYTES=32768
      else
        RECV_DEFAULT_BYTES=262144
        SEND_DEFAULT_BYTES=65536
      fi
      ;;
    bulk)
      if (( MEMORY_MIB < 1536 )); then
        RECV_DEFAULT_BYTES=131072
        SEND_DEFAULT_BYTES=32768
      elif (( MEMORY_MIB < 4096 )); then
        RECV_DEFAULT_BYTES=262144
        SEND_DEFAULT_BYTES=65536
      else
        RECV_DEFAULT_BYTES=524288
        SEND_DEFAULT_BYTES=131072
      fi
      ;;
  esac
  RECV_DEFAULT_BYTES=$(align_down "$(clamp "$RECV_DEFAULT_BYTES" 131072 "$((RECV_BUFFER_BYTES / 4))")" 4096)
  SEND_DEFAULT_BYTES=$(align_down "$(clamp "$SEND_DEFAULT_BYTES" 16384 "$((SEND_BUFFER_BYTES / 8))")" 4096)
  if (( RECV_DEFAULT_BYTES < 4096 )); then RECV_DEFAULT_BYTES=4096; fi
  if (( SEND_DEFAULT_BYTES < 4096 )); then SEND_DEFAULT_BYTES=4096; fi
  OPTMEM_MAX=$(clamp "$(align_up "$((RECV_BUFFER_BYTES / 64))" 65536)" 65536 262144)

  BACKLOG=$((bottleneck * profile_backlog))
  local backlog_cap=65536
  ((MEMORY_MIB < 1024)) && backlog_cap=8192
  ((MEMORY_MIB >= 1024 && MEMORY_MIB < 4096)) && backlog_cap=32768
  BACKLOG=$(clamp "$BACKLOG" 4096 "$backlog_cap")
  SOMAXCONN=$(clamp "$((BACKLOG / 2))" 4096 32768)
  NETDEV_BUDGET=$((300 + CURVE_STEP * 150))
  NETDEV_BUDGET_USECS=$((3000 + CURVE_STEP * 700))
  FQ_LIMIT=$(clamp "$((BDP_BYTES / MTU + 2048))" 4096 32768)
  FQ_FLOW_LIMIT=$((100 + CURVE_STEP * 20))
  FQ_QUANTUM=$((MTU * 2))
  FQ_INITIAL_QUANTUM=$((MTU * (10 + CURVE_STEP / 3)))
  # fq 默认只有 1024 个哈希桶；晚高峰/代理节点并发流多时碰撞会让多个 socket
  # 共享同一个 pacing 流状态。按连接队列规模放大到 2 的幂（上限 16384）。
  FQ_BUCKETS=1024
  while (( FQ_BUCKETS < BACKLOG && FQ_BUCKETS < 16384 )); do FQ_BUCKETS=$((FQ_BUCKETS * 2)); done
  # FQ-PIE 流表：旧版固定 1024，实测高并发代理下几乎每个包都在新建流（刷表），
  # 使每流状态（target/deficit）被反复重建，PIE 的公平性与抑抖基本失效。
  if [[ "$FQ_PIE_FLOWS_REQUEST" == auto ]]; then
    FQ_PIE_FLOWS=$(clamp "$BACKLOG" 1024 16384)
  else
    FQ_PIE_FLOWS=$(clamp "$FQ_PIE_FLOWS_REQUEST" 256 65536)
  fi
  PIE_TARGET_MS=$(clamp "$((RTT_MS * (5 + CURVE_STEP) / 100))" 5 30)
  qdisc_mem_cap=$(min "$(align_down "$((MEMORY_MIB * 1048576 / 16))" 1048576)" "$((64 * 1048576))")
  if (( qdisc_mem_cap < 4 * 1048576 )); then qdisc_mem_cap=$((4 * 1048576)); fi
  QDISC_MEMORY=$(clamp "$(align_up "$((SEND_BUFFER_BYTES / 2))" 1048576)" "$((4 * 1048576))" "$qdisc_mem_cap")
  # ── 出口整形 ──────────────────────────────────────────────────
  # 只用 cake 整形：实测 Debian 6.1 内核上 `tc qdisc ... fq maxrate` 会被接受
  # 但完全不执行（配 650mbit 仍跑出 858 Mbps），不能作为整形手段。
  case "$SHAPE_REQUEST" in
    off)   SHAPE_MBPS=""; shape_auto=0 ;;
    auto)  SHAPE_MBPS=$bottleneck; shape_auto=1 ;;
    adapt) SHAPE_MBPS=$bottleneck; shape_auto=1; ADAPT=1 ;;
    *)     SHAPE_MBPS=$SHAPE_REQUEST; shape_auto=0 ;;
  esac
  if [[ -n "$SHAPE_MBPS" ]]; then
    # ── CPU 上限 ───────────────────────────────────────────────
    # 实测 cake 开销约 0.8~1 核/Gbps。单核节点如果按声明的 1000 Mbps 整形，
    # 会把唯一的核心吃满、反而拖垮代理，所以给每核留一半余量（≈500 Mbps/核）。
    # 自动模式直接降速；显式 --shape N 只告警，尊重用户意图。
    cpu_shape_cap=$(( CPU_COUNT * 500 ))
    (( cpu_shape_cap < 100 )) && cpu_shape_cap=100
    if (( SHAPE_MBPS > cpu_shape_cap )); then
      if (( shape_auto )); then
        warn "自动整形速率 ${SHAPE_MBPS} Mbps 超出本机 ${CPU_COUNT} 核能力，已下调为 ${cpu_shape_cap} Mbps（如需强制：--shape N）"
        SHAPE_MBPS=$cpu_shape_cap
      else
        warn "整形速率 ${SHAPE_MBPS} Mbps 对 ${CPU_COUNT} 核可能过高（建议 ≤ ${cpu_shape_cap} Mbps）"
      fi
    fi
    SHAPE_KBIT=$((SHAPE_MBPS * 1000))
    if (( ADAPT )); then
      SHAPE_SOURCE="adapt = 上限 ${SHAPE_MBPS} Mbps，按实测重传率自动升降"
    elif (( shape_auto )); then
      SHAPE_SOURCE="auto = 瓶颈带宽 ${bottleneck} Mbps"
      (( SHAPE_MBPS != bottleneck )) && SHAPE_SOURCE="${SHAPE_SOURCE}（CPU 上限下调至 ${SHAPE_MBPS}）" || true
    elif [[ -n "$CAKE_RATE_MBPS" ]]; then
      SHAPE_SOURCE="--cake-rate-mbps ${CAKE_RATE_MBPS}"
    else
      SHAPE_SOURCE="--shape ${SHAPE_REQUEST}"
    fi
  else
    SHAPE_KBIT=""; SHAPE_SOURCE=""
  fi
  # cake 实际生效的速率：与 SHAPE_KBIT 一致；关闭整形时不设 bandwidth（显式 unlimited）。
  CAKE_RATE_KBIT=$SHAPE_KBIT
  if [[ -n "$CAKE_RATE_KBIT" ]]; then
    SHAPE_CPU_X10=$((CAKE_RATE_KBIT / 1000 * 8 / 1000))
  else
    SHAPE_CPU_X10=0
  fi
  RPS_ENTRIES=$(clamp "$((CPU_COUNT * 8192))" 32768 262144)
  RPS_FLOW_PER_QUEUE=$((RPS_ENTRIES / RX_QUEUES))
  # TSQ（TCP Small Queues）：限制单连接在本机 qdisc/网卡发送队列中的积压字节，
  # 仅与本机瓶颈线速（约 1–2ms）相关，不随远端 RTT 放大，避免本机缓冲膨胀。
  case "$PROFILE" in
    latency)
      tsq_target=$(align_up "$((bottleneck * 125))" 65536)
      tsq_min=131072; tsq_max=262144 ;;
    balanced)
      tsq_target=$(align_up "$((bottleneck * 250))" 65536)
      tsq_min=262144; tsq_max=524288 ;;
    streaming|bulk)
      tsq_target=$(align_up "$((bottleneck * 250))" 65536)
      tsq_min=262144; tsq_max=1048576 ;;
  esac
  tsq_max=$(min "$tsq_max" "$((SEND_BUFFER_BYTES / 4))")
  TCP_LIMIT_OUTPUT_BYTES=$(align_down "$(clamp "$tsq_target" "$tsq_min" "$tsq_max")" 4096)
  if (( TCP_LIMIT_OUTPUT_BYTES < 131072 )); then TCP_LIMIT_OUTPUT_BYTES=131072; fi
  select_congestion_control
  select_qdisc
  # fq 的 maxrate 是“每流”pacing 上限，不是整机整形：BBR 在 Startup/探测阶段
  # 会按 2.77× / 1.25× 估计带宽发送，若超过端口/云厂商 policer 硬上限就会被丢包
  # 并触发重传。把它压到瓶颈带宽的 96%，用本机 fq 排队替代外部随机丢包。
  if [[ "$QDISC" == fq && "$FQ_MAXRATE_REQUEST" != off ]] \
    && { [[ "$CC" == bbr ]] || [[ "$FQ_MAXRATE_REQUEST" != auto ]]; }; then
    if [[ "$FQ_MAXRATE_REQUEST" == auto ]]; then
      FQ_MAXRATE_KBIT=$((bottleneck * 960))
    else
      FQ_MAXRATE_KBIT=$((FQ_MAXRATE_REQUEST * 1000))
    fi
    # TCA_FQ_FLOW_MAX_RATE 是 u32 字节/秒（约 34.36 Gbps）；更高会被截断。
    local fq_max_kbit=34359738
    if (( FQ_MAXRATE_KBIT > fq_max_kbit )); then FQ_MAXRATE_KBIT=$fq_max_kbit; fi
  fi
}

adapt_netdev_budget_usecs() {
  local key="net.core.netdev_budget_usecs" current candidate
  candidate=$NETDEV_BUDGET_USECS
  current=$(sysctl -n "$key" 2>/dev/null || true)
  [[ "$current" =~ ^[0-9]+$ ]] || return 0
  [[ "$candidate" != "$current" ]] || return 0

  # Recent kernels may enforce a clock-dependent minimum for this value.
  # Probe the exact candidate, then immediately restore the previous live
  # value so validation itself has no lasting effect.
  if sysctl -q -w "$key=$candidate" >/dev/null 2>&1; then
    if ! sysctl -q -w "$key=$current" >/dev/null 2>&1; then
      die "验证 $key 后无法恢复原值 $current；已停止应用"
    fi
    return 0
  fi

  NETDEV_BUDGET_USECS=$current
  warn "$key=$candidate 被当前内核拒绝；已自动采用内核当前有效值 $current"
}

human_bytes() {
  local n=${1:-0}
  if ((n >= 1073741824)); then printf '%d.%02d GiB' "$((n/1073741824))" "$(((n%1073741824)*100/1073741824))"
  elif ((n >= 1048576)); then printf '%d.%02d MiB' "$((n/1048576))" "$(((n%1048576)*100/1048576))"
  elif ((n >= 1024)); then printf '%d KiB' "$((n/1024))"
  else printf '%d B' "$n"; fi
}

should_enable_rps() {
  [[ "$TUNE_RPS" == on ]] || [[ "$TUNE_RPS" == auto && "$CPU_COUNT" -gt 1 && "$RX_QUEUES" -le 1 ]]
}

cpu_mask() {
  local remaining=$CPU_COUNT rem groups=()
  rem=$((remaining % 32))
  if ((rem)); then groups+=("$(printf '%x' "$(((1 << rem) - 1))")"); fi
  remaining=$((remaining / 32))
  while ((remaining-- > 0)); do groups+=(ffffffff); done
  local joined="" group
  for group in "${groups[@]}"; do joined+="${joined:+,}$group"; done
  printf '%s' "$joined"
}

build_qdisc_args() {
  case "$QDISC" in
    fq)
      # fq maxrate 是「每流」pacing 上限，不是整机整形。auto 默认压到瓶颈 96%，
      # 让 BBR 的 2.77×/1.25× 探测突发先在本机 fq 排队，避免撞端口/云厂商 policer
      # 被随机丢包；off 时写 UINT32_MAX 哨兵（也是 tc 的 unlimited 表示）。
      local fq_maxrate="34359738360bit"
      [[ -z "$FQ_MAXRATE_KBIT" ]] || fq_maxrate="${FQ_MAXRATE_KBIT}kbit"
      QDISC_ARGS=(fq limit "$FQ_LIMIT" flow_limit "$FQ_FLOW_LIMIT" quantum "$FQ_QUANTUM" initial_quantum "$FQ_INITIAL_QUANTUM" buckets "$FQ_BUCKETS" pacing maxrate "$fq_maxrate")
      ;;
    fq_pie)
      # flows 无法用 replace 修改（实测报 "Number of flows cannot be changed"），
      # 因此 apply 时先试 replace，失败再 del+add 重建。
      QDISC_ARGS=(fq_pie limit "$FQ_LIMIT" flows "$FQ_PIE_FLOWS" target "${PIE_TARGET_MS}ms" tupdate "${PIE_TARGET_MS}ms" quantum "$MTU" memory_limit "$QDISC_MEMORY" ecn dq_rate_estimator)
      ;;
    cake)
      # CAKE_RATE_KBIT 为空时显式 unlimited，清除上次 bandwidth（--shape off）。
      QDISC_ARGS=(cake)
      if [[ -n "$CAKE_RATE_KBIT" ]]; then
        QDISC_ARGS+=(bandwidth "${CAKE_RATE_KBIT}Kbit")
      else
        # 同一种 cake 实例 replace 时，省略 bandwidth 会保留旧速率。
        QDISC_ARGS+=(unlimited)
      fi
      QDISC_ARGS+=(besteffort flows nonat nowash no-ack-filter rtt "${RTT_MS}ms")
      if [[ -n "$CAKE_RATE_KBIT" ]] && (( CAKE_RATE_KBIT >= 10000000 )); then
        QDISC_ARGS+=(no-split-gso)
      fi
      ;;
  esac
}

print_qdisc_command() {
  local item
  printf 'tc qdisc replace dev %q root' "$IFACE"
  for item in "${QDISC_ARGS[@]}"; do printf ' %q' "$item"; done
  say
}

emit_config() {
  cat <<EOF
# Managed by tcp-tune.sh v${VERSION}
# Inputs: local=${LOCAL_MBPS}Mbps server=${SERVER_MBPS}Mbps rtt=${RTT_MS}ms memory=${MEMORY_MIB}MiB
# RTT source: ${RTT_SOURCE}; target=${RTT_HOST:-manual}; average=${RTT_AVG_MS:-n/a}${RTT_AVG_MS:+ms}
# Profile: ${PROFILE}; buffer/queue factor=${CURVE}; qdisc=${QDISC}; calculated BDP=${BDP_BYTES} bytes

# Queue discipline and congestion control
EOF
  emit_setting net.core.default_qdisc "$QDISC"
  emit_setting net.ipv4.tcp_congestion_control "$CC"
  say
  say "# BDP-aware socket ceilings; restrained send cap curbs BBR overshoot & high retransmissions"
  emit_setting net.core.rmem_max "$RECV_BUFFER_BYTES"
  emit_setting net.core.wmem_max "$SEND_BUFFER_BYTES"
  emit_setting net.ipv4.tcp_rmem "4096 $RECV_DEFAULT_BYTES $RECV_BUFFER_BYTES"
  emit_setting net.ipv4.tcp_wmem "4096 $SEND_DEFAULT_BYTES $SEND_BUFFER_BYTES"
  emit_setting net.ipv4.tcp_moderate_rcvbuf 1
  emit_setting net.ipv4.tcp_window_scaling 1
  emit_setting net.ipv4.tcp_limit_output_bytes "$TCP_LIMIT_OUTPUT_BYTES"
  say
  say "# 全局 TCP 内存水位（单位：页）；让单 socket 上限与全局上限自洽"
  emit_setting net.ipv4.tcp_mem "$TCP_MEM_PAGES"
  emit_setting net.core.optmem_max "$OPTMEM_MAX"
  say
  say "# Burst and connection queues"
  emit_setting net.core.netdev_max_backlog "$BACKLOG"
  emit_setting net.core.netdev_budget "$NETDEV_BUDGET"
  emit_setting net.core.netdev_budget_usecs "$NETDEV_BUDGET_USECS"
  emit_setting net.core.somaxconn "$SOMAXCONN"
  emit_setting net.ipv4.tcp_max_syn_backlog "$SOMAXCONN"
  if should_enable_rps; then emit_setting net.core.rps_sock_flow_entries "$RPS_ENTRIES"; else emit_setting net.core.rps_sock_flow_entries 0; fi
  say
  say "# Resilience for tunnels, proxies and long-lived connections"
  emit_setting net.ipv4.tcp_mtu_probing 1
  emit_setting net.ipv4.tcp_fastopen 3
  emit_setting net.ipv4.tcp_sack 1
  emit_setting net.ipv4.tcp_keepalive_time 600
  emit_setting net.ipv4.tcp_keepalive_intvl 30
  emit_setting net.ipv4.tcp_keepalive_probes 5
  emit_setting net.ipv4.tcp_fin_timeout 30
  if [[ "$PROFILE" == streaming || "$PROFILE" == bulk ]]; then
    emit_setting net.ipv4.tcp_slow_start_after_idle 0
  else
    emit_setting net.ipv4.tcp_slow_start_after_idle 1
  fi
  if ((${#ORPHAN_LINES[@]})); then
    say
    say "# ── 非本工具管理的键（上一次 apply 遗留 / --absorb-orphans 继承）──"
    printf '%s\n' "${ORPHAN_LINES[@]}"
  fi
}

emit_setting() {
  local key=$1 value=$2 proc_path="/proc/sys/${1//./\/}"
  if [[ -e "$proc_path" ]]; then
    printf '%s = %s\n' "$key" "$value"
  else
    printf '# unsupported by this kernel: %s\n' "$key"
  fi
}

preview_config() {
  build_qdisc_args
  local shape_text rps_text bottleneck
  bottleneck=$(min "$LOCAL_MBPS" "$SERVER_MBPS")
  should_enable_rps && rps_text="开（$RPS_ENTRIES 流）" || rps_text="关"
  if [[ "$QDISC" != cake ]]; then
    shape_text="关闭（$QDISC 不整形）"
  elif [[ -n "$CAKE_RATE_KBIT" ]]; then
    if (( ADAPT )); then
      shape_text="自适应，当前/上限 $((CAKE_RATE_KBIT / 1000)) Mbps，允许少量重传"
    else
      shape_text="固定 $((CAKE_RATE_KBIT / 1000)) Mbps"
    fi
  else
    shape_text="关闭（CAKE 不限速）"
  fi

  say
  say "${C_BOLD}优化方案${C_RESET}"
  say "  • 链路：$bottleneck Mbps，RTT ${RTT_MS} ms，BDP $(human_bytes "$BDP_BYTES")"
  if [[ "$RTT_SOURCE" == ping ]]; then
    say "  • RTT 来源：$(rtt_target_label)，平均 ${RTT_AVG_MS} ms，抖动 ${RTT_JITTER_MS} ms，成功 ${RTT_RECEIVED}/5，丢包 ${RTT_LOSS_PCT}%"
  elif [[ "$RTT_SOURCE" == saved ]]; then
    say "  • RTT 来源：复用上次保存的 ${RTT_MS} ms"
  elif [[ "$RTT_SOURCE" == default ]]; then
    say "  • RTT 来源：非交互默认回退值 ${RTT_MS} ms（ICMP 不可达，可用 --rtt-ms 实测值微调）"
  else
    say "  • RTT 来源：手动输入（跳过 ICMP 测试）"
  fi
  say "  • 算法：$CC + $QDISC（$PROFILE，缓冲/队列倍率 $CURVE）"
  say "  • 整形：$shape_text"
  if [[ "$QDISC" == fq ]]; then
    if [[ -n "$FQ_MAXRATE_KBIT" ]]; then
      local fq_cap_pct=$(( FQ_MAXRATE_KBIT * 100 / (bottleneck * 1000) ))
      if (( FQ_MAXRATE_KBIT > bottleneck * 1000 )); then
        say "  • FQ 每流 pacing 上限：$((FQ_MAXRATE_KBIT / 1000)) Mbps（瓶颈的 ${fq_cap_pct}%，高于瓶颈，不能抑制 policer 过冲）"
      else
        say "  • FQ 每流 pacing 上限：$((FQ_MAXRATE_KBIT / 1000)) Mbps（瓶颈的 ${fq_cap_pct}%，$FQ_BUCKETS 桶；在本机平滑 BBR 突发，避免撞 policer）"
      fi
    elif [[ "$CC" != bbr && "$FQ_MAXRATE_REQUEST" == auto ]]; then
      say "  • FQ 每流 pacing 上限：未启用（auto 仅在 BBR 下生效，当前 $CC；$FQ_BUCKETS 桶）"
    else
      say "  • FQ 每流 pacing 上限：off（unlimited，$FQ_BUCKETS 桶）"
    fi
  fi
  say "  • 缓冲上限：接收 $(human_bytes "$RECV_BUFFER_BYTES") / 发送 $(human_bytes "$SEND_BUFFER_BYTES")（初始 $(human_bytes "$RECV_DEFAULT_BYTES") / $(human_bytes "$SEND_DEFAULT_BYTES")，TSQ $(human_bytes "$TCP_LIMIT_OUTPUT_BYTES")）"
  say "  • 全局 tcp_mem：低 $(human_bytes "$TCP_MEM_LOW_BYTES") / 压力 $(human_bytes "$TCP_MEM_HIGH_BYTES") / 上限 $(human_bytes "$TCP_MEM_MAX_BYTES")"
  if (( RECV_BUFFER_BYTES < RECV_TARGET_BYTES && BDP_BYTES > 0 )); then
    local actual_bdp_ratio
    actual_bdp_ratio=$(LC_ALL=C awk -v buf="$RECV_BUFFER_BYTES" -v bdp="$BDP_BYTES" 'BEGIN{printf "%.1f", buf/bdp}')
    info "接收缓冲上限已按内存/场景安全边界收敛至 $(human_bytes "$RECV_BUFFER_BYTES")（约 ${actual_bdp_ratio}×BDP），避免过度放大窗口引发突发重传"
    if (( RECV_BUFFER_BYTES < BDP_BYTES * 3 / 2 )); then
      warn "当前接收上限低于 1.5×BDP，高延迟单流可能受窗口约束；可检查带宽/RTT 输入或用 --max-buffer-mib 调整"
    fi
  fi
  if [[ "$PROFILE" == streaming || "$PROFILE" == bulk ]]; then
    info "缓冲采用克制上限（发送侧略严于接收侧）以抑制限速端口突发丢包与高重传；仍偏高时可用 --max-buffer-mib N（如 24 或 32）进一步收紧"
  fi
  say "  • 设备：$IFACE，$CPU_COUNT 核 / ${MEMORY_MIB} MiB，RPS $rps_text"
  [[ "$QDISC" == fq_pie ]] && say "  • FQ-PIE：$FQ_PIE_FLOWS 个流"
  if (( ADAPT )); then
    if [[ "$RETRANS_POLICY" == throughput ]]; then
      say "  • 调速：吞吐优先，≤1% 快速回升；1%-3% 探测；持续 >3% 降 6%；>8% 降 15%"
    else
      say "  • 调速：均衡，≤0.3% 两窗回升；2%~5% 降 8%；>5% 降 15%"
    fi
  fi

  if [[ -n "$CAKE_RATE_KBIT" ]] && (( SHAPE_CPU_X10 > CPU_COUNT * 5 )); then
    warn "CAKE 预计占用约 $((SHAPE_CPU_X10 / 10)).$((SHAPE_CPU_X10 % 10)) 核，繁忙时请留意 CPU。"
  fi
  if (( VERBOSE )); then
    say
    say "${C_BOLD}执行命令${C_RESET}"
    print_qdisc_command
    say
    say "${C_BOLD}完整 sysctl 配置${C_RESET}"
    emit_config
  else
    info "以上为摘要；添加 --verbose 可查看完整 tc 命令和 sysctl 配置"
  fi
}

generated_keys() { printf '%s\n' "${MANAGED_KEYS[@]}"; }

normalize_sysctl_key() {
  local key=$1
  key=${key//[[:space:]]/}
  key=${key#-}
  printf '%s' "${key//\//.}"
}

# 优先使用 systemd 给出的文件清单；回退时按同名文件遮蔽与文件名排序处理。
# /etc/sysctl.conf 也可能通过 sysctl.d 内的符号链接加载，不能直接认定无效。
applied_sysctl_files() {
  local f dir name loader="" real
  local -A selected=()
  if systemd_available; then
    loader=$(command -v systemd-sysctl 2>/dev/null || true)
    [[ -n "$loader" ]] || { [[ ! -x /usr/lib/systemd/systemd-sysctl ]] || loader=/usr/lib/systemd/systemd-sysctl; }
    [[ -n "$loader" ]] || { [[ ! -x /lib/systemd/systemd-sysctl ]] || loader=/lib/systemd/systemd-sysctl; }
    if [[ -n "$loader" ]] && "$loader" --cat-config >/dev/null 2>&1; then
      "$loader" --cat-config 2>/dev/null | sed -n 's|^# \(/.*\)$|\1|p' | while IFS= read -r f; do
        [[ ! -f "$f" ]] || printf '%s\n' "$f"
      done
      return 0
    fi
  fi
  for dir in /usr/lib/sysctl.d /usr/local/lib/sysctl.d /run/sysctl.d /etc/sysctl.d; do
    for f in "$dir"/*.conf; do
      [[ -e "$f" || -L "$f" ]] || continue
      name=${f##*/}; selected[$name]=$f
    done
  done
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    f=${selected[$name]}; real=$(readlink -f -- "$f" 2>/dev/null || true)
    [[ "$real" == /dev/null || ! -f "$f" ]] || printf '%s\n' "$f"
  done < <(printf '%s\n' "${!selected[@]}" | sort)
  if ! systemd_available && [[ -f /etc/sysctl.conf ]]; then printf '%s\n' /etc/sysctl.conf; fi
}

# 扫描开机生效的 sysctl 文件与真正的孤儿文件（不把被高优先级同名文件遮蔽的系统文件误报为孤儿）
scan_sysctl_files() {
  local f cand real_cand real_f name dir masked
  local -A applied_reals=() applied_names=()
  APPLIED_FILES=(); ORPHAN_FILES=()
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    APPLIED_FILES+=("$f")
    real_f=$(readlink -f -- "$f" 2>/dev/null || printf '%s' "$f")
    applied_reals["$real_f"]=1
    [[ "$f" == /etc/sysctl.conf ]] || applied_names["${f##*/}"]=1
  done < <(applied_sysctl_files 2>/dev/null)

  for cand in /etc/sysctl.conf /etc/sysctl.d/*.conf /run/sysctl.d/*.conf /usr/local/lib/sysctl.d/*.conf /usr/lib/sysctl.d/*.conf; do
    [[ -f "$cand" ]] || continue
    real_cand=$(readlink -f -- "$cand" 2>/dev/null || printf '%s' "$cand")
    [[ -n "${applied_reals[$real_cand]:-}" ]] && continue
    if [[ "$cand" != /etc/sysctl.conf ]]; then
      name=${cand##*/}
      # 同名文件已被高优先级目录覆盖或用 /dev/null 显式屏蔽，属于正常的 systemd 覆盖而非孤儿
      [[ -n "${applied_names[$name]:-}" ]] && continue
      masked=0
      for dir in /etc/sysctl.d /run/sysctl.d /usr/local/lib/sysctl.d; do
        [[ -L "$dir/$name" && "$(readlink -f -- "$dir/$name" 2>/dev/null || true)" == /dev/null ]] && { masked=1; break; }
      done
      (( masked )) && continue
    fi
    ORPHAN_FILES+=("$cand")
  done
}

is_ascii_gt() {
  local LC_ALL=C
  [[ "$1" > "$2" ]]
}

# 判断系统目录中的 sysctl.d 文件是否已被更高优先级目录中的同名文件遮蔽
shadowing_sysctl_file() {
  local file=$1 base dir
  base=$(basename "$file")
  case "$file" in
    /usr/lib/sysctl.d/*)
      for dir in /etc/sysctl.d /run/sysctl.d /usr/local/lib/sysctl.d; do
        if [[ -e "$dir/$base" || -L "$dir/$base" ]]; then printf '%s' "$dir/$base"; return 0; fi
      done ;;
    /usr/local/lib/sysctl.d/*)
      for dir in /etc/sysctl.d /run/sysctl.d; do
        if [[ -e "$dir/$base" || -L "$dir/$base" ]]; then printf '%s' "$dir/$base"; return 0; fi
      done ;;
    /run/sysctl.d/*)
      if [[ -e "/etc/sysctl.d/$base" || -L "/etc/sysctl.d/$base" ]]; then printf '%s' "/etc/sysctl.d/$base"; return 0; fi ;;
  esac
  return 1
}

# 审计生效源：报告哪些文件存在却不会开机生效（含高风险键提醒）
audit_sysctl_sources() {
  local f n own_name
  own_name=$(basename "$CONFIG_FILE")
  CARRY_FILES=()
  # 已存在的本工具配置：二次 apply 时必须把其中“非本工具管理”的键带下去，
  # 否则用不同参数再 apply 一次，上次 --absorb-orphans 继承来的键就丢了。
  [[ -f "$CONFIG_FILE" ]] && CARRY_FILES=("$CONFIG_FILE")
  scan_sysctl_files
  if (( VERBOSE )); then
    say "${C_BOLD}生效源审计${C_RESET}"
    say "  开机加载：${#APPLIED_FILES[@]} 个 sysctl 文件"
    for f in "${APPLIED_FILES[@]}"; do say "    - $f"; done
  else
    info "配置审计：${#APPLIED_FILES[@]} 个 sysctl 文件开机生效"
  fi
  if ((${#ORPHAN_FILES[@]})); then
    warn "以下文件存在但【开机不会生效】，其中的设置重启后会静默丢失："
    for f in "${ORPHAN_FILES[@]}"; do
      n=$(grep -cE '^[[:space:]]*-?[a-zA-Z0-9_./-]+[[:space:]]*=' "$f" 2>/dev/null || true)
      warn "    - $f（${n:-0} 个键）"
    done
    ((ABSORB_ORPHANS)) || warn "  用 --absorb-orphans 可把它们并入本工具配置（预览会先展示全部内容）"
  else
    ok "未发现「存在但不会生效」的 sysctl 文件"
  fi
  if ((${#CONFLICTS[@]})); then
    local entry cfile cbase after_own=0
    local -A seen_cfiles=()
    local cfiles=()
    for entry in "${CONFLICTS[@]}"; do
      cfile=${entry%%:*}
      [[ -n "$cfile" && -z "${seen_cfiles[$cfile]:-}" ]] || continue
      seen_cfiles["$cfile"]=1
      cfiles+=("$cfile")
      cbase=$(basename "$cfile")
      if [[ "$cfile" != /etc/sysctl.conf ]] && is_ascii_gt "$cbase" "$own_name"; then after_own=1; fi
    done
    if (( ! RESOLVE_CONFLICTS )); then
      warn "发现 ${#CONFLICTS[@]} 条冲突 TCP 参数，位于：$(join_by_space "${cfiles[@]}")"
      if (( after_own )); then
        warn "其中存在排序晚于 $own_name 的后置文件，重启后可能覆盖本工具配置；建议加 --resolve-conflicts 备份并接管"
      else
        warn "建议加 --resolve-conflicts 备份并接管这些旧配置文件"
      fi
    fi
  fi
  if ((${#READONLY_CONFLICTS[@]})); then
    local entry rfile rest rlineno rraw rkey rval rbase shadow
    local ro_overridden=() ro_blocking=()
    local -A seen_blocking_files=()
    local blocking_bases=()
    for entry in "${READONLY_CONFLICTS[@]}"; do
      rfile=${entry%%:*}
      rest=${entry#*:}
      rlineno=${rest%%:*}
      rraw=${rest#*:}
      rkey=$(normalize_sysctl_key "${rraw%%=*}")
      rval=${rraw#*=}
      rval=${rval%%#*}
      rval=${rval#"${rval%%[![:space:]]*}"}
      rval=${rval%"${rval##*[![:space:]]}"}
      rbase=$(basename "$rfile")
      if shadow=$(shadowing_sysctl_file "$rfile"); then
        ro_overridden+=("${rfile}:${rlineno}  ${rkey} = ${rval}  → 已被 ${shadow} 遮蔽（不生效，无需处理）")
      elif [[ "$rbase" == "$own_name" ]]; then
        ro_overridden+=("${rfile}:${rlineno}  ${rkey} = ${rval}  → 会被 /etc/sysctl.d/${own_name} 同名遮蔽（无需处理）")
      elif is_ascii_gt "$rbase" "$own_name"; then
        ro_blocking+=("${rfile}:${rlineno}  ${rkey} = ${rval}  → 排序晚于 ${own_name}，重启后会覆盖本工具配置！")
        if [[ -z "${seen_blocking_files[$rbase]:-}" ]]; then
          seen_blocking_files["$rbase"]=1
          blocking_bases+=("$rbase")
        fi
      else
        ro_overridden+=("${rfile}:${rlineno}  ${rkey} = ${rval}  → 会被 ${own_name} 覆盖（正常系统默认，无需处理）")
      fi
    done
    if ((${#ro_overridden[@]})); then
      info "系统目录中发现 ${#ro_overridden[@]} 条同类键（不删包文件，均会被 ${own_name} 覆盖或已遮蔽）："
      for entry in "${ro_overridden[@]}"; do say "    - $entry"; done
    fi
    if ((${#ro_blocking[@]})); then
      warn "系统目录中发现 ${#ro_blocking[@]} 条高优先级同类键（不会自动删包文件，重启后会覆盖 ${own_name}）："
      for entry in "${ro_blocking[@]}"; do warn "    - $entry"; done
      warn "  处理建议：若需屏蔽，可用同名空链接覆盖，例如：sudo ln -s /dev/null /etc/sysctl.d/${blocking_bases[0]}"
    fi
  fi
}

# 把孤儿/冲突文件中“不归本工具管理”的键收集起来
collect_orphans() {
  ORPHAN_LINES=(); ORPHAN_SKIPPED=()
  local srcs=() entry f line k keys real_f
  local -A seen_srcs=() inherited=()
  local order=()
  if ((ABSORB_ORPHANS)) && ((${#ORPHAN_FILES[@]})); then srcs+=("${ORPHAN_FILES[@]}"); fi
  if (( RESOLVE_CONFLICTS )) && ((${#CONFLICTS[@]})); then
    for entry in "${CONFLICTS[@]}"; do [[ -z "$entry" ]] || srcs+=("${entry%%:*}"); done
  fi
  if ((${#CARRY_FILES[@]})); then srcs+=("${CARRY_FILES[@]}"); fi
  ((${#srcs[@]})) || return 0
  keys="|$(generated_keys | tr '\n' '|')"
  for f in "${srcs[@]}"; do
    [[ -n "$f" && -f "$f" && -r "$f" ]] || continue
    real_f=$(readlink -f -- "$f" 2>/dev/null || printf '%s' "$f")
    [[ -z "${seen_srcs[$real_f]:-}" ]] || continue
    seen_srcs["$real_f"]=1
    while IFS= read -r line || [[ -n "$line" ]]; do
      [[ "$line" =~ ^[[:space:]]*# ]] && continue
      [[ "$line" =~ ^[[:space:]]*-?[a-zA-Z0-9_./-]+[[:space:]]*=[[:space:]]*[^[:space:]] ]] || continue
      k=$(normalize_sysctl_key "${line%%=*}")
      [[ "$keys" == *"|$k|"* ]] && continue
      # 内置拒绝表：这两类键在代理节点上风险远大于收益（OOM 直接 panic 重启 /
      # 无限制 overcommit），不自动继承，需要时请手动写进配置文件
      case "$k" in
        vm.panic_on_oom|vm.overcommit_memory)
          ORPHAN_SKIPPED+=("$k"); keys="${keys}${k}|"; continue ;;
      esac
      # 用参数展开判断关联数组键是否存在（不依赖 Bash 4.2 才有的 [[ -v ]]）。
      if [[ -z "${inherited[$k]+_}" ]]; then order+=("$k"); fi
      inherited[$k]=$line
    done < "$f"
  done
  for k in "${order[@]}"; do ORPHAN_LINES+=("${inherited[$k]}"); done
  if ((${#ORPHAN_SKIPPED[@]})); then
    warn "已跳过高风险键（不自动继承）：${ORPHAN_SKIPPED[*]}；如确实需要请手动写入配置文件"
  fi
  ((${#ORPHAN_LINES[@]})) && info "已保留/继承 ${#ORPHAN_LINES[@]} 个非本工具管理的键"
  return 0
}

# 列出某文件中不归本工具管理的键（删除前提示，避免静默丢失无关设置）
unmanaged_keys_in() {
  local file=$1 line k keys
  [[ -r "$file" ]] || return 0
  keys="|$(generated_keys | tr '\n' '|')"
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ "$line" =~ ^[[:space:]]*-?[a-zA-Z0-9_./-]+[[:space:]]*=[[:space:]]*[^[:space:]] ]] || continue
    k=$(normalize_sysctl_key "${line%%=*}")
    [[ "$keys" == *"|$k|"* ]] && continue
    printf '%s\n' "$line"
  done < "$file"
}

find_conflicts() {
  local key file line regex
  CONFLICTS=(); READONLY_CONFLICTS=()
  while IFS= read -r key; do
    regex="^[[:space:]]*-?${key//./[./]}[[:space:]]*="
    # 可接管的：/etc 下属于我们管辖范围的文件
    for file in /etc/sysctl.conf /etc/sysctl.d/*.conf; do
      [[ -f "$file" && "$file" != "$CONFIG_FILE" ]] || continue
      while IFS= read -r line; do
        [[ -n "$line" ]] && CONFLICTS+=("$file:$line")
      done < <(grep -nE "$regex" "$file" 2>/dev/null || true)
    done
    # 只报告的：系统包自带/运行时目录（不删，本工具的 99- 文件优先级更高）
    for file in /run/sysctl.d/*.conf /usr/local/lib/sysctl.d/*.conf /usr/lib/sysctl.d/*.conf; do
      [[ -f "$file" ]] || continue
      while IFS= read -r line; do
        [[ -n "$line" ]] && READONLY_CONFLICTS+=("$file:$line")
      done < <(grep -nE "$regex" "$file" 2>/dev/null || true)
    done
  done < <(generated_keys)
}

acquire_mutation_lock() {
  command -v flock >/dev/null 2>&1 || die "缺少 flock（util-linux）；无法保证切换与调速不并发"
  install -d -m 0755 "$(dirname "$MUTATION_LOCK_FILE")"
  exec 9>"$MUTATION_LOCK_FILE"
  flock -n 9 || die "另一个调优/调速操作正在运行，请稍后重试"
}

managed_paths() {
  printf '%s\n' "$CONFIG_FILE" "$MODULE_FILE" "$LEGACY_RUNTIME_FILE" "$LEGACY_SERVICE_FILE" \
    "$QDISC_RUNTIME_FILE" "$QDISC_SERVICE_FILE" "$ADAPT_RUNTIME_FILE" "$ADAPT_SERVICE_FILE" \
    "$ADAPT_TIMER_FILE" "$ADAPT_STATE_FILE" "$INPUT_STATE_FILE" \
    "$BACKUP_ROOT/latest" "$BACKUP_ROOT/baseline"
}

backup_file() {
  local source=$1 backup_dir=$2 destination
  if ! grep -Fxq -- "$source" "$backup_dir/files.list" 2>/dev/null; then
    printf '%s\n' "$source" >> "$backup_dir/files.list"
  fi
  [[ -e "$source" || -L "$source" ]] || return 0
  destination="$backup_dir$source"
  mkdir -p "$(dirname "$destination")"
  cp -a -- "$source" "$destination"
}

capture_service_state() {
  local backup_dir=$1 unit enabled active
  : > "$backup_dir/services.tsv"
  systemd_available || return 0
  for unit in "$QDISC_SERVICE_NAME" "$ADAPT_TIMER_NAME" "$ADAPT_SERVICE_NAME" tcp-tune-runtime.service; do
    enabled=$(systemctl is-enabled "$unit" 2>/dev/null || true)
    active=$(systemctl is-active "$unit" 2>/dev/null || true)
    printf '%s\t%s\t%s\n' "$unit" "${enabled:-disabled}" "${active:-inactive}" >> "$backup_dir/services.tsv"
  done
}

stop_managed_services() {
  systemd_available || return 0
  # 持有 flock 后停止旧定时器及正在运行的调速服务，不能只删文件。
  systemctl disable --now "$ADAPT_TIMER_NAME" >/dev/null 2>&1 || true
  systemctl stop "$ADAPT_SERVICE_NAME" "$QDISC_SERVICE_NAME" tcp-tune-runtime.service >/dev/null 2>&1 || true
}

stop_and_disable_managed_services() {
  local unit link
  if systemd_available; then
    for unit in "${MANAGED_UNITS[@]}"; do
      systemctl disable --now "$unit" >/dev/null 2>&1 || true
      systemctl stop "$unit" >/dev/null 2>&1 || true
    done
  fi
  # 删除可能残留的启用符号链接（例如旧版直接删 unit 文件后遗留的断链）。
  for unit in "${MANAGED_UNITS[@]}"; do
    for link in /etc/systemd/system/*.wants/"$unit" /etc/systemd/system/*.requires/"$unit" \
      /run/systemd/system/*.wants/"$unit" /run/systemd/system/*.requires/"$unit"; do
      [[ -L "$link" ]] && rm -f -- "$link" || true
    done
  done
}

is_managed_cli_file() {
  [[ -f "$CLI_FILE" && ! -L "$CLI_FILE" ]] \
    && grep -Fxq '# tcp-tune.sh - throughput-oriented Linux TCP/qdisc tuning assistant' "$CLI_FILE" 2>/dev/null
}

is_managed_sysctl_file() {
  local file=$1
  [[ -r "$file" ]] && grep -Eq '^# Managed by tcp-tune\.sh' "$file" 2>/dev/null
}

is_managed_path() {
  local candidate=$1 path
  while IFS= read -r path; do
    [[ "$candidate" == "$path" ]] && return 0
  done < <(managed_paths)
  return 1
}

preserve_unmanaged_sysctl_keys() {
  local src_file=$1 unmanaged retained_file
  [[ -r "$src_file" ]] || return 0
  unmanaged=$(unmanaged_keys_in "$src_file" || true)
  [[ -n "$unmanaged" ]] || return 0
  retained_file="/etc/sysctl.d/90-pre-tcp-tune-retained.conf"
  if [[ -e "$retained_file" ]]; then
    retained_file="/etc/sysctl.d/90-pre-tcp-tune-retained-$(date +%Y%m%d-%H%M%S).conf"
  fi
  {
    printf '# Retained non-tcp-tune sysctl settings extracted during tcp-tune uninstall\n'
    printf '# Source: %s\n' "$src_file"
    printf '%s\n' "$unmanaged"
  } | atomic_write "$retained_file" 0644
  ok "已将原配置中的非调优参数保留到：$retained_file"
}

apply_sysctl_live_file() {
  local live_file=$1 line key value failed=0
  [[ -r "$live_file" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*# || "$line" =~ ^[[:space:]]*$ ]] && continue
    [[ "$line" == *=* ]] || continue
    key=$(normalize_sysctl_key "${line%%=*}")
    value=${line#*=}
    value=${value//$'\t'/ }
    value=${value#"${value%%[![:space:]]*}"}
    value=${value%"${value##*[![:space:]]}"}
    [[ -n "$key" && -n "$value" ]] || continue
    if command -v modprobe >/dev/null 2>&1; then
      if [[ "$key" == net.ipv4.tcp_congestion_control && "$value" == bbr ]]; then
        modprobe tcp_bbr 2>/dev/null || true
      elif [[ "$key" == net.core.default_qdisc && "$value" =~ ^[a-zA-Z0-9_]+$ ]]; then
        modprobe "sch_${value}" 2>/dev/null || true
      fi
    fi
    if ! sysctl -q -w "$key=$value" >/dev/null 2>&1; then
      warn "无法恢复 sysctl：$key = $value"
      failed=1
    fi
  done < "$live_file"
  (( failed == 0 ))
}

# 沿 latest -> parent-backup 链回溯到 baseline，找出后续 --resolve-conflicts 删除但未在 baseline 记录的旧配置文件。
collect_intermediate_removed_files() {
  local baseline_dir=$1 current_dir hop=0 path
  local -A baseline_paths=() seen_dirs=()
  INTERMEDIATE_FILES=()
  INTERMEDIATE_SOURCES=()
  [[ -r "$baseline_dir/files.list" ]] || return 0
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    baseline_paths["$path"]=1
  done < "$baseline_dir/files.list"
  current_dir=$(validated_backup_pointer "$BACKUP_ROOT/latest" 2>/dev/null || true)
  local -A earliest_src=()
  while [[ -n "$current_dir" && "$current_dir" != "$baseline_dir" ]] && (( hop < 200 )); do
    [[ -z "${seen_dirs[$current_dir]:-}" ]] || break
    seen_dirs["$current_dir"]=1
    hop=$((hop + 1))
    if [[ -r "$current_dir/files.list" ]]; then
      while IFS= read -r path; do
        [[ "$path" == /* && "$path" != / && "$path" != *'/../'* ]] || continue
        [[ -z "${baseline_paths[$path]:-}" ]] || continue
        is_managed_path "$path" && continue
        if [[ -e "$current_dir$path" || -L "$current_dir$path" ]]; then
          earliest_src["$path"]=$current_dir
        fi
      done < "$current_dir/files.list"
    fi
    if [[ -r "$current_dir/parent-backup" ]]; then
      current_dir=$(validated_backup_pointer "$current_dir/parent-backup" 2>/dev/null || true)
    else
      break
    fi
  done
  for path in "${!earliest_src[@]}"; do
    INTERMEDIATE_FILES+=("$path")
    INTERMEDIATE_SOURCES+=("${earliest_src[$path]}")
  done
}

capture_live_state() {
  local backup_dir=$1 key value path
  : > "$backup_dir/sysctl.live"
  while IFS= read -r key; do
    [[ -n "$key" ]] || continue
    value=$(sysctl -n "$key" 2>/dev/null || true)
    [[ -z "$value" ]] || printf '%s = %s\n' "$key" "$value" >> "$backup_dir/sysctl.live"
  done < <({
    generated_keys
    if ((${#ORPHAN_LINES[@]})); then
      printf '%s\n' "${ORPHAN_LINES[@]}" | awk -F= '/^[[:space:]]*-?[a-zA-Z0-9_./-]+[[:space:]]*=/ {
        k=$1; gsub(/[[:space:]]/, "", k); sub(/^-/, "", k); gsub(/\//, ".", k); print k
      }'
    fi
  } | sort -u)
  : > "$backup_dir/rps.tsv"
  for path in "$SYS_NET_DIR/$IFACE/queues"/rx-*/rps_cpus "$SYS_NET_DIR/$IFACE/queues"/rx-*/rps_flow_cnt; do
    [[ -r "$path" ]] || continue
    printf '%s\t%s\n' "$path" "$(<"$path")" >> "$backup_dir/rps.tsv"
  done
  printf '%s\n' "$IFACE" > "$backup_dir/offload.iface"
  if command -v ethtool >/dev/null 2>&1; then
    ethtool -k "$IFACE" > "$backup_dir/offload.txt" 2>/dev/null || true
  fi
}

restore_offloads() {
  local backup_dir=$1 iface feature value failed=0
  [[ -r "$backup_dir/offload.txt" && -r "$backup_dir/offload.iface" ]] || return 0
  command -v ethtool >/dev/null 2>&1 || return 0
  iface=$(<"$backup_dir/offload.iface")
  while IFS=$'\t' read -r feature value; do
    ethtool -K "$iface" "$feature" "$value" >/dev/null 2>&1 || failed=1
  done < <(awk '/^(generic-receive-offload|generic-segmentation-offload|tcp-segmentation-offload|rx-checksumming|tx-checksumming):/ && !/\[fixed\]/ {sub(/:$/, "", $1); printf "%s\t%s\n",$1,$2}' "$backup_dir/offload.txt")
  ((failed == 0)) || warn "部分 offload 无法恢复，请检查网卡驱动"
  return 0
}

qdisc_restore_options() {
  # tc show 的元数据（refcnt 等）与展示后缀（limit 10240p、quantum 3028b、cake bandwidth unlimited）
  # 需要归一化为 tc replace 可接受的语法；只接收白名单参数，绝不 eval。
  local kind=$1 text=$2 token value count i vals_str
  local words=() result=()
  IFS=' ' read -r -a words <<< "$text"
  while ((${#words[@]})); do
    token=${words[0]}; words=("${words[@]:1}")
    if [[ "$kind" == cake && "$token" == flows ]]; then result+=(flows); continue; fi
    # sch_fq 的默认 bands 3 priomap 1 2 2 2 1 2 0 0 1 1 1 1 1 1 1 1 在 Linux 6.6+ 默认自带，
    # 省略内核默认值可提升跨 iproute2 版本回放兼容性。
    if [[ "$kind" == fq && "$token" == bands && "${words[0]:-}" == 3 && "${words[1]:-}" == priomap && ${#words[@]} -ge 18 ]]; then
      vals_str=$(join_by_space "${words[@]:2:16}")
      if [[ "$vals_str" == "1 2 2 2 1 2 0 0 1 1 1 1 1 1 1 1" ]]; then
        words=("${words[@]:18}")
        continue
      fi
    fi
    case "$token" in
      refcnt) ((${#words[@]})) || return 1; words=("${words[@]:1}") ;;
      priomap|weights)
        [[ "$token" != priomap ]] && count=3 || count=16
        ((${#words[@]} >= count)) || return 1
        for ((i=0; i<count; i++)); do
          [[ "${words[$i]}" =~ ^[0-9]+$ ]] || return 1
        done
        # Debian 13 (iproute2-6.15) 解析 fq weights W1 W2 W3 存在计数缺陷，
        # 对内核默认权重 589824 196608 65536 直接省略，恢复后内核自动采用相同默认值。
        if [[ "$kind" == fq && "$token" == weights \
          && "${words[0]}" == 589824 && "${words[1]}" == 196608 && "${words[2]}" == 65536 ]]; then
          words=("${words[@]:count}")
          continue
        fi
        result+=("$token")
        for ((i=0; i<count; i++)); do
          result+=("${words[$i]}")
        done
        words=("${words[@]:count}") ;;
      bandwidth)
        ((${#words[@]})) || return 1
        value=${words[0]}; words=("${words[@]:1}")
        if [[ "$kind" == cake && "$value" == unlimited ]]; then
          # tc show 打印 "bandwidth unlimited"，但 cake 解析器只接受独立的 unlimited。
          result+=(unlimited)
        else
          [[ "$value" =~ ^[a-zA-Z0-9.,/%:-]+$ ]] || return 1
          result+=(bandwidth "$value")
        fi ;;
      limit|flow_limit)
        ((${#words[@]})) || return 1
        value=${words[0]}; words=("${words[@]:1}")
        # tc show 对包数上限附加 'p' 后缀，而 fq/fq_codel/fq_pie 的 get_u32 仅接收纯整数。
        [[ "$value" =~ ^[0-9]+p?$ ]] || return 1
        result+=("$token" "${value%p}") ;;
      quantum|initial_quantum)
        ((${#words[@]})) || return 1
        value=${words[0]}; words=("${words[@]:1}")
        # tc show 对量子附加 'b' 后缀；纯整数字节值兼容所有队列解析器。
        [[ "$value" =~ ^[0-9]+b?$ ]] || return 1
        result+=("$token" "${value%b}") ;;
      buckets|bands|orphan_mask|low_rate_threshold|refill_delay|timer_slack|maxrate|horizon|offload_horizon|ce_threshold|ce_threshold_selector|flows|target|interval|memory_limit|drop_batch|tupdate|alpha|beta|ecn_prob|rtt|overhead|mpu|memlimit|fwmark)
        ((${#words[@]})) || return 1
        value=${words[0]}; words=("${words[@]:1}")
        [[ "$value" =~ ^[a-zA-Z0-9.,/%:-]+$ ]] || return 1
        result+=("$token" "$value") ;;
      pacing|nopacing|horizon_drop|horizon_cap|ecn|noecn|bytemode|nobytemode|dq_rate_estimator|no_dq_rate_estimator|unlimited|autorate-ingress|besteffort|diffserv3|diffserv4|diffserv8|flowblind|srchost|dsthost|hosts|dual-srchost|dual-dsthost|triple-isolate|nat|nonat|wash|nowash|ack-filter|ack-filter-aggressive|no-ack-filter|split-gso|no-split-gso|raw|atm|noatm|ptm|conservative|ingress|egress|ethernet|via-ethernet)
        result+=("$token") ;;
      *) return 1 ;;
    esac
  done
  QDISC_RESTORE_ARGS=("$kind" "${result[@]}")
}

generate_qdisc_replay_script() {
  local backup_dir=$1 iface=$2 replay=$3
  local line kind handle placement location tail complete=1
  [[ -r "$backup_dir/qdisc.txt" ]] || return 1
  printf '#!/bin/bash\nset -e\n' > "$replay"
  printf 'tc qdisc del dev %q root 2>/dev/null || true\n' "$iface" >> "$replay"
  while IFS= read -r line; do
    [[ "$line" == qdisc* ]] || continue
    # 忽略 ingress/clsact；替换 root 不删除这些入口规则。
    [[ "$line" != *' ingress '* && "$line" != *' clsact '* ]] || continue
    IFS=' ' read -r _ kind handle placement tail <<< "$line"
    location=root
    if [[ "$placement" == parent ]]; then
      IFS=' ' read -r location tail <<< "$tail"
    elif [[ "$placement" != root ]]; then
      complete=0; continue
    fi
    case "$kind" in
      noqueue) printf 'tc qdisc del dev %q root 2>/dev/null || true\n' "$iface" >> "$replay"; continue ;;
      mq)
        # 默认 mq 0: 会在 tc qdisc del root 后由内核自动重建并保留 :1/:2 子槽位；
        # 若手工 replace root mq 会分配新的非零句柄（如 8001:），导致后续 parent :1 失败。
        if [[ "$location" == root && "$handle" == 0: ]]; then
          continue
        fi
        QDISC_RESTORE_ARGS=("$kind") ;;
      pfifo_fast)
        # pfifo_fast 的 bands/priomap 是显示字段，恢复其内核默认即可。
        QDISC_RESTORE_ARGS=("$kind") ;;
      fq|fq_codel|fq_pie|cake)
        qdisc_restore_options "$kind" "$tail" || { complete=0; continue; }
        ;;
      *) complete=0; continue ;;
    esac
    printf 'tc qdisc replace dev %q ' "$iface" >> "$replay"
    if [[ "$location" == root ]]; then
      printf 'root ' >> "$replay"
      [[ "$handle" == 0: ]] || printf 'handle %q ' "$handle" >> "$replay"
    else
      printf 'parent %q ' "$location" >> "$replay"
    fi
    printf '%q ' "${QDISC_RESTORE_ARGS[@]}" >> "$replay"
    printf '\n' >> "$replay"
  done < "$backup_dir/qdisc.txt"
  if [[ -r "$backup_dir/classes.txt" ]] && grep -qE '^class (htb|hfsc|cbq|drr|qfq)' "$backup_dir/classes.txt"; then complete=0; fi
  if [[ -s "$backup_dir/filters.txt" ]]; then complete=0; fi
  (( complete == 1 ))
}

remember_live_qdisc() {
  local backup_dir=$1 complete=1
  local replay="$backup_dir/qdisc.restore.sh"
  tc qdisc show dev "$IFACE" > "$backup_dir/qdisc.txt" || return 1
  tc -j -d qdisc show dev "$IFACE" > "$backup_dir/qdisc.json" 2>/dev/null || true
  tc class show dev "$IFACE" > "$backup_dir/classes.txt" 2>/dev/null || true
  tc filter show dev "$IFACE" > "$backup_dir/filters.txt" 2>/dev/null || true
  printf '%s\n' "$IFACE" > "$backup_dir/qdisc.iface"
  if ! generate_qdisc_replay_script "$backup_dir" "$IFACE" "$replay"; then
    complete=0
  fi
  printf '%s\n' "$complete" > "$backup_dir/qdisc.complete"
  if (( complete == 0 )); then
    die "现有出口队列含无法完整回放的自定义参数/class/filter；原始信息已备份到 $backup_dir。请先由原管理工具移除该自定义树。CAKE 的内部 class 不受此限制"
  fi
}

restore_from() {
  local backup_dir=$1 mode=${2:-restore} path value unit enabled active failed=0
  local i src_dir qdisc_iface=""
  # 先停用并取消启用所有受管 systemd 单元，再删 unit 文件，避免残留断链。
  stop_and_disable_managed_services
  [[ -r "$backup_dir/files.list" ]] || { warn "旧版本备份缺少完整清单，无法自动恢复；请使用原版本的 restore"; return 1; }
  while IFS= read -r path; do
    [[ "$path" == /* && "$path" != / && "$path" != *'/../'* ]] || { failed=1; continue; }
    if [[ "$mode" == uninstall ]] && is_managed_path "$path"; then
      if [[ "$path" == "$BACKUP_ROOT/latest" || "$path" == "$BACKUP_ROOT/baseline" ]]; then
        continue
      fi
      # 卸载模式下绝不还原旧版本 tcp-tune 自身的单元、脚本或受管配置；
      # 若基线中已存在非本工具创建的同名配置文件，则保留恢复；若为旧版 tcp-tune 配置，先提取其中的非调优键再清理。
      if [[ "$path" == "$CONFIG_FILE" && ( -e "$backup_dir$path" || -L "$backup_dir$path" ) ]]; then
        if is_managed_sysctl_file "$backup_dir$path"; then
          warn "检测到基线中已包含旧版 tcp-tune 配置，卸载时不再还原该受管配置"
          preserve_unmanaged_sysctl_keys "$backup_dir$path" || failed=1
          rm -f -- "$path" || failed=1
          continue
        fi
        mkdir -p "$(dirname "$path")" || { failed=1; continue; }
        rm -f -- "$path" || { failed=1; continue; }
        cp -a -- "$backup_dir$path" "$path" || failed=1
      else
        rm -f -- "$path" || failed=1
      fi
      continue
    fi
    if [[ -e "$backup_dir$path" || -L "$backup_dir$path" ]]; then
      mkdir -p "$(dirname "$path")" || { failed=1; continue; }
      rm -f -- "$path" || { failed=1; continue; }
      cp -a -- "$backup_dir$path" "$path" || failed=1
    else
      rm -f -- "$path" || failed=1
    fi
  done < "$backup_dir/files.list"

  if [[ "$mode" == uninstall ]]; then
    # 额外确保所有受管文件均已清除（兼容旧基线 files.list 缺少新路径的情况）。
    for path in "$MODULE_FILE" "$LEGACY_RUNTIME_FILE" "$LEGACY_SERVICE_FILE" \
      "$QDISC_RUNTIME_FILE" "$QDISC_SERVICE_FILE" "$ADAPT_RUNTIME_FILE" \
      "$ADAPT_SERVICE_FILE" "$ADAPT_TIMER_FILE" "$ADAPT_STATE_FILE" "$INPUT_STATE_FILE"; do
      rm -f -- "$path" || failed=1
    done
    # 恢复首次建基线之后在后续 apply 中被 --resolve-conflicts 删除的旧配置文件。
    collect_intermediate_removed_files "$backup_dir"
    for i in "${!INTERMEDIATE_FILES[@]}"; do
      path=${INTERMEDIATE_FILES[$i]}
      src_dir=${INTERMEDIATE_SOURCES[$i]}
      if [[ ! -e "$path" && ! -L "$path" && ( -e "$src_dir$path" || -L "$src_dir$path" ) ]]; then
        mkdir -p "$(dirname "$path")" || { failed=1; continue; }
        if cp -a -- "$src_dir$path" "$path"; then
          info "已恢复后续冲突清理移走的旧配置：$path"
        else
          warn "无法恢复后续冲突清理移走的旧配置：$path"
          failed=1
        fi
      fi
    done
  fi

  if [[ -r "$backup_dir/sysctl.live" ]]; then
    apply_sysctl_live_file "$backup_dir/sysctl.live" || failed=1
  fi
  if [[ -r "$backup_dir/qdisc.restore.sh" || -r "$backup_dir/qdisc.txt" ]]; then
    if [[ -r "$backup_dir/qdisc.iface" ]]; then qdisc_iface=$(<"$backup_dir/qdisc.iface"); fi
    if [[ -n "$qdisc_iface" && ! -d "$SYS_NET_DIR/$qdisc_iface" ]]; then
      warn "备份中的网卡 $qdisc_iface 当前不存在，已跳过队列恢复"
    else
      local replay_script="" replay_tmp=""
      if [[ -n "$qdisc_iface" && -r "$backup_dir/qdisc.txt" ]]; then
        replay_tmp=$(mktemp)
        if generate_qdisc_replay_script "$backup_dir" "$qdisc_iface" "$replay_tmp"; then
          replay_script=$replay_tmp
        else
          rm -f -- "$replay_tmp"; replay_tmp=""
        fi
      fi
      [[ -n "$replay_script" || ! -r "$backup_dir/qdisc.restore.sh" ]] || replay_script="$backup_dir/qdisc.restore.sh"
      if [[ -n "$replay_script" ]]; then
        bash "$replay_script" || { warn "队列回放失败，请检查 $backup_dir/qdisc.restore.sh"; failed=1; }
      fi
      [[ -z "$replay_tmp" ]] || rm -f -- "$replay_tmp"
    fi
  fi
  if [[ -r "$backup_dir/rps.tsv" ]]; then
    while IFS=$'\t' read -r path value; do
      [[ -w "$path" ]] || continue
      printf '%s' "$value" > "$path" || failed=1
    done < "$backup_dir/rps.tsv"
  fi
  restore_offloads "$backup_dir" || failed=1
  if systemd_available; then
    systemctl daemon-reload || failed=1
    if [[ "$mode" == uninstall ]]; then
      for unit in "${MANAGED_UNITS[@]}"; do
        systemctl reset-failed "$unit" >/dev/null 2>&1 || true
      done
    elif [[ -r "$backup_dir/services.tsv" ]]; then
      while IFS=$'\t' read -r unit enabled active; do
        case "$enabled" in
          enabled) systemctl enable "$unit" >/dev/null 2>&1 || failed=1 ;;
          enabled-runtime) systemctl enable --runtime "$unit" >/dev/null 2>&1 || failed=1 ;;
          *) systemctl disable "$unit" >/dev/null 2>&1 || true ;;
        esac
        # qdisc 已由回放脚本恢复；只重新启动定时器，避免重置恢复的动态速率。
        if [[ "$unit" == "$ADAPT_TIMER_NAME" && "$active" == active ]]; then
          systemctl start "$unit" >/dev/null 2>&1 || failed=1
        fi
      done < "$backup_dir/services.tsv"
    fi
  fi
  (( failed == 0 ))
}

transaction_failed() {
  local status=${1:-1}
  trap - ERR INT TERM HUP
  TRANSACTION_ACTIVE=0
  set +e
  warn "操作失败/中断，正在恢复本次修改前的文件、内核参数和队列"
  if restore_from "$CURRENT_BACKUP_DIR"; then
    warn "已回滚；故障备份：$CURRENT_BACKUP_DIR"
  else
    warn "部分项目恢复失败，请检查：$CURRENT_BACKUP_DIR；未宣称完整回滚"
  fi
  exit "$status"
}

apply_rps() {
  local mask=0 count=0 queue failures=0
  if should_enable_rps; then mask=$(cpu_mask); count=$RPS_FLOW_PER_QUEUE; fi
  for queue in "$SYS_NET_DIR/$IFACE/queues"/rx-*; do
    [[ -d "$queue" ]] || continue
    if [[ -e "$queue/rps_cpus" ]]; then { printf '%s' "$mask" > "$queue/rps_cpus"; } 2>/dev/null || failures=$((failures + 1)); fi
    if [[ -e "$queue/rps_flow_cnt" ]]; then { printf '%s' "$count" > "$queue/rps_flow_cnt"; } 2>/dev/null || failures=$((failures + 1)); fi
  done
  ((failures == 0)) && ok "已更新 RPS/RFS（关闭模式会清零）" || warn "部分 RPS 队列不允许修改，已跳过"
  return 0
}

remove_conflict_files() {
  local backup_dir=$1 entry file real_f deleted_count lost
  local -A touched=() warned_real=()
  for entry in "${CONFLICTS[@]}"; do touched["${entry%%:*}"]=1; done
  deleted_count=${#touched[@]}
  # 先统一检查并备份所有待删路径，再执行删除；避免先删目标文件导致指向它的符号链接断链报错。
  for file in "${!touched[@]}"; do
    real_f=$(readlink -f -- "$file" 2>/dev/null || printf '%s' "$file")
    if [[ -z "${warned_real[$real_f]:-}" ]]; then
      warned_real["$real_f"]=1
      lost=$(unmanaged_keys_in "$file")
      if [[ -n "$lost" ]]; then
        warn "$file 中以下非调优参数已并入新配置（高风险拒绝项除外）："
        printf '  %s\n' "$lost" >&2
      fi
    fi
    backup_file "$file" "$backup_dir"
  done
  for file in "${!touched[@]}"; do
    rm -f -- "$file"
  done
  ok "已完整备份并删除 $deleted_count 个旧配置文件（包含 ${#CONFLICTS[@]} 条冲突参数）"
}

load_network_modules() {
  command -v modprobe >/dev/null 2>&1 || return 0
  modprobe "sch_${QDISC}" 2>/dev/null || true
  [[ "$CC" == bbr ]] && modprobe tcp_bbr 2>/dev/null || true
}

apply_live_qdisc() {
  command -v tc >/dev/null 2>&1 || { warn "缺少 tc；请安装 iproute2"; return 1; }
  build_qdisc_args
  if [[ "$QDISC" == fq_pie ]]; then
    # flows 未变化时 replace 零中断；需要改 flows 时才 del+add 重建。
    if tc qdisc replace dev "$IFACE" root "${QDISC_ARGS[@]}" 2>/dev/null; then
      ok "已将 fq_pie 实际挂载到 $IFACE（flows=$FQ_PIE_FLOWS）"
    else
      warn "现有 fq_pie 实例无法直接改 flows，改为 del+add 重建（瞬断可忽略）"
      tc qdisc del dev "$IFACE" root 2>/dev/null || true
      if tc qdisc add dev "$IFACE" root "${QDISC_ARGS[@]}"; then
        ok "已将 fq_pie 重建到 $IFACE（flows=$FQ_PIE_FLOWS）"
      else
        warn "fq_pie 无法挂载；可能是内核不支持或参数与当前版本不兼容"
        return 1
      fi
    fi
  elif ! tc qdisc replace dev "$IFACE" root "${QDISC_ARGS[@]}"; then
    warn "qdisc $QDISC 无法挂载；可能是内核不支持或参数与当前版本不兼容"
    return 1
  else
    ok "已将 $QDISC 实际挂载到 $IFACE"
  fi
}

tune_nic_offloads() {
  if (( NIC_TUNE == 0 )); then
    local baseline_dir
    if baseline_dir=$(validated_backup_pointer "$BACKUP_ROOT/baseline"); then restore_offloads "$baseline_dir"; fi
    return 0
  fi
  command -v ethtool >/dev/null 2>&1 || { warn "未安装 ethtool，跳过 NIC offload"; return; }
  ethtool -K "$IFACE" gro on gso on tso on rx on tx on >/dev/null 2>&1 || warn "网卡不支持修改全部 offload，已保留驱动允许的状态"
}

remove_legacy_runtime() {
  local found=0
  [[ -e "$LEGACY_RUNTIME_FILE" || -e "$LEGACY_SERVICE_FILE" ]] && found=1
  if command -v systemctl >/dev/null 2>&1; then
    systemctl disable --now tcp-tune-runtime.service >/dev/null 2>&1 || true
  fi
  rm -f "$LEGACY_RUNTIME_FILE" "$LEGACY_SERVICE_FILE"
  if systemd_available; then
    systemctl daemon-reload >/dev/null 2>&1 || true
  fi
  ((found)) && ok "已移除旧版本 runtime 和 systemd 服务" || true
}

# 把 qdisc/整形/RPS/offload 落成一个 oneshot 单元，重启后自动重放。
# （sysctl 部分由 systemd-sysctl 读 /etc/sysctl.d 负责，无需在此处理）
install_qdisc_persistence() {
  local tmp ethtool_path mask=0 count=0
  ethtool_path=$(command -v ethtool 2>/dev/null || true)
  build_qdisc_args
  should_enable_rps && { mask=$(cpu_mask); count=$RPS_FLOW_PER_QUEUE; }
  install -d -m 0755 "$(dirname "$QDISC_RUNTIME_FILE")"
  tmp=$(mktemp "${QDISC_RUNTIME_FILE}.XXXXXX")
  {
    printf '#!/bin/bash\n# Managed by tcp-tune.sh v%s\nset -euo pipefail\n' "$VERSION"
    printf 'IFACE=%q\nSYS_NET_DIR=%q\nLOCK_FILE=%q\nADAPT_STATE=%q\n' "$IFACE" "$SYS_NET_DIR" "$MUTATION_LOCK_FILE" "$ADAPT_STATE_FILE"
    cat <<'RUNTIME_EOF'
command -v flock >/dev/null 2>&1 || exit 1
mkdir -p "$(dirname "$LOCK_FILE")"
exec 9>"$LOCK_FILE"
flock -w 30 9 || exit 1
for _i in $(seq 1 30); do [[ -d "$SYS_NET_DIR/$IFACE" ]] && break; sleep 1; done
[[ -d "$SYS_NET_DIR/$IFACE" ]] || exit 1
command -v tc >/dev/null 2>&1 || exit 1
RUNTIME_EOF
    if [[ "$QDISC" == fq_pie ]]; then
      printf 'if ! tc qdisc replace dev "$IFACE" root %s; then\n' "$(printf '%q ' "${QDISC_ARGS[@]}")"
      printf '  tc qdisc del dev "$IFACE" root 2>/dev/null || true\n'
      printf '  tc qdisc add dev "$IFACE" root %s\nfi\n' "$(printf '%q ' "${QDISC_ARGS[@]}")"
    else
      printf 'tc qdisc replace dev "$IFACE" root %s\n' "$(printf '%q ' "${QDISC_ARGS[@]}")"
    fi
    if (( ADAPT )); then
      printf 'if [[ -f "$ADAPT_STATE" ]]; then\n'
      printf '  _tmp=$(mktemp "${ADAPT_STATE}.XXXXXX")\n'
      printf '  sed -e "s/^CUR_KBIT=.*/CUR_KBIT=%s/" -e "s/^LAST_OUT=.*/LAST_OUT=0/" -e "s/^LAST_RETR=.*/LAST_RETR=0/" -e "s/^LAST_TS=.*/LAST_TS=0/" -e "s/^OK_COUNT=.*/OK_COUNT=0/" -e "s/^HIGH_COUNT=.*/HIGH_COUNT=0/" -e "s/^LAST_DROP_TS=.*/LAST_DROP_TS=0/" -e "s/^LAST_CHANGE_TS=.*/LAST_CHANGE_TS=0/" "$ADAPT_STATE" > "$_tmp"\n' "$CAKE_RATE_KBIT"
      printf '  chmod 0644 "$_tmp" && mv -f -- "$_tmp" "$ADAPT_STATE"\n'
      printf 'fi\n'
    fi
    printf 'for q in "$SYS_NET_DIR/$IFACE/queues"/rx-*; do\n  [[ -d "$q" ]] || continue\n'
    printf '  [[ ! -w "$q/rps_cpus" ]] || printf %%s %q > "$q/rps_cpus"\n' "$mask"
    printf '  [[ ! -w "$q/rps_flow_cnt" ]] || printf %%s %q > "$q/rps_flow_cnt"\n' "$count"
    printf 'done\n'
    if ((NIC_TUNE)) && [[ -n "$ethtool_path" ]]; then
      printf '%q -K "$IFACE" gro on gso on tso on rx on tx on >/dev/null 2>&1 || true\n' "$ethtool_path"
    fi
  } > "$tmp"
  bash -n "$tmp"
  chmod 0755 "$tmp"
  mv -f -- "$tmp" "$QDISC_RUNTIME_FILE"
  if systemd_available; then
    atomic_write "$QDISC_SERVICE_FILE" 0644 <<EOF
[Unit]
Description=Re-apply tcp-tune qdisc/RPS/offload settings
Wants=network-online.target
After=network-online.target
ConditionPathExists=$QDISC_RUNTIME_FILE
[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=45
ExecStart=$QDISC_RUNTIME_FILE
[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "$QDISC_SERVICE_NAME" >/dev/null
    ok "已安装开机队列/RPS 重放单元 $QDISC_SERVICE_NAME"
  else
    warn "未检测到 systemd；队列/RPS 参数只在当前开机生效"
  fi
}

install_adaptive_shaping() {
  local adapt_floor_kbit tmp
  if (( ADAPT == 0 )); then
    if systemd_available; then
      systemctl disable --now "$ADAPT_TIMER_NAME" >/dev/null 2>&1 || true
      systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    rm -f "$ADAPT_RUNTIME_FILE" "$ADAPT_SERVICE_FILE" "$ADAPT_TIMER_FILE" "$ADAPT_STATE_FILE"
    return 0
  fi
  command -v tc >/dev/null 2>&1 || return 1
  systemd_available || { warn "自适应整形需要 systemd"; return 1; }
  [[ -n "$CAKE_RATE_KBIT" ]] || { warn "自适应整形需要 cake 速率；已跳过"; ADAPT=0; return 0; }
  install -d -m 0755 "$(dirname "$ADAPT_RUNTIME_FILE")" "$ADAPT_STATE_DIR"

  tmp=$(mktemp "${ADAPT_RUNTIME_FILE}.XXXXXX")
  {
    printf '#!/bin/bash\nSTATE=%q\nLOCK_FILE=%q\nSYS_NET_DIR=%q\n' "$ADAPT_STATE_FILE" "$MUTATION_LOCK_FILE" "$SYS_NET_DIR"
    cat <<'ADAPT_EOF'
# Managed by tcp-tune.sh — 自适应整形控制器
# 由 tcp-tune-adapt.timer 周期调用。吞吐优先：允许少量重传，只有持续明显
# 拥塞才退让；干净、灰区或低流量时更积极回升，避免长期停在低速。
set -u
command -v flock >/dev/null 2>&1 || exit 1
mkdir -p "$(dirname "$LOCK_FILE")"
exec 9>"$LOCK_FILE"
flock -n 9 || exit 0
[ -r "$STATE" ] || exit 0

IFACE=""
CEIL_KBIT=""
FLOOR_KBIT=""
CUR_KBIT=""
RETRANS_POLICY="balanced"
OK_COUNT="0"
HIGH_COUNT="0"
LAST_OUT="0"
LAST_RETR="0"
LAST_TS="0"
LAST_DROP_TS="0"
LAST_CHANGE_TS="0"
# 纯键值解析，不 source 状态文件，避免任意代码执行。
while IFS='=' read -r _k _v || [[ -n "$_k" ]]; do
  case "$_k" in
    IFACE|CEIL_KBIT|FLOOR_KBIT|CUR_KBIT|RETRANS_POLICY|OK_COUNT|HIGH_COUNT|LAST_OUT|LAST_RETR|LAST_TS|LAST_DROP_TS|LAST_CHANGE_TS)
      printf -v "$_k" '%s' "$_v" ;;
  esac
done < "$STATE"

case "$RETRANS_POLICY" in throughput|balanced) ;; *) echo "无效重传策略"; exit 1 ;; esac
for field in CEIL_KBIT FLOOR_KBIT CUR_KBIT OK_COUNT HIGH_COUNT LAST_OUT LAST_RETR LAST_TS LAST_DROP_TS LAST_CHANGE_TS; do
  [[ "${!field:-}" =~ ^[0-9]{1,18}$ ]] || { echo "无效的调速状态字段：$field"; exit 1; }
  # 状态文件可含前导零；统一十进制，避免 08/09 被解释为非法八进制。
  printf -v "$field" '%s' "$((10#${!field}))"
done
(( FLOOR_KBIT >= 1000 && FLOOR_KBIT <= CUR_KBIT && CUR_KBIT <= CEIL_KBIT && CEIL_KBIT <= 100000000 )) || exit 1
[[ "$IFACE" != -* && "$IFACE" =~ ^[a-zA-Z0-9_.:@-]+$ ]] || exit 1
command -v tc >/dev/null 2>&1 || exit 0
[ -d "$SYS_NET_DIR/$IFACE" ] || exit 0

# 只在自家挂的 cake 上动作，避免与运维手工改动打架
cur_q=$(tc qdisc show dev "$IFACE" 2>/dev/null | awk '$0 ~ / root / {print $2; exit}')
[ "$cur_q" = cake ] || { echo "当前 qdisc 是 $cur_q，非 cake，跳过"; exit 0; }

# 优先用 nstat；精简系统没有 nstat 时从 /proc/net/snmp 取同一组累计计数。
out= retr=
if command -v nstat >/dev/null 2>&1; then
  IFS=' ' read -r out retr < <(nstat -az 2>/dev/null | awk '
    $1=="TcpOutSegs"{o=$2} $1=="TcpRetransSegs"{r=$2}
    END{if (o ~ /^[0-9]+$/ && r ~ /^[0-9]+$/) printf "%s %s\n", o, r}') || true
fi
if ! [[ "${out:-}" =~ ^[0-9]+$ && "${retr:-}" =~ ^[0-9]+$ ]]; then
  IFS=' ' read -r out retr < <(awk '
    $1=="Tcp:" && !seen++ {for(i=2;i<=NF;i++) col[$i]=i; next}
    $1=="Tcp:" {if (col["OutSegs"] && col["RetransSegs"]) print $(col["OutSegs"]), $(col["RetransSegs"]); exit}' /proc/net/snmp 2>/dev/null) || true
fi
[[ "${out:-}" =~ ^[0-9]{1,18}$ && "${retr:-}" =~ ^[0-9]{1,18}$ ]] || { echo "无法读取 TCP 计数器"; exit 0; }
out=$((10#$out)); retr=$((10#$retr))
now=$(date +%s)

save_state() {
  local tmp
  tmp=$(mktemp "${STATE}.XXXXXX") || return 1
  {
    printf 'IFACE=%s\n' "$IFACE"
    printf 'CEIL_KBIT=%s\n' "$CEIL_KBIT"
    printf 'FLOOR_KBIT=%s\n' "$FLOOR_KBIT"
    printf 'CUR_KBIT=%s\n' "$CUR_KBIT"
    printf 'RETRANS_POLICY=%s\n' "$RETRANS_POLICY"
    printf 'OK_COUNT=%s\n' "$OK_COUNT"
    printf 'HIGH_COUNT=%s\n' "$HIGH_COUNT"
    printf 'LAST_OUT=%s\n' "$out"
    printf 'LAST_RETR=%s\n' "$retr"
    printf 'LAST_TS=%s\n' "$now"
    printf 'LAST_DROP_TS=%s\n' "$LAST_DROP_TS"
    printf 'LAST_CHANGE_TS=%s\n' "$LAST_CHANGE_TS"
  } > "$tmp" && chmod 0644 "$tmp" && mv -f -- "$tmp" "$STATE" || { rm -f -- "$tmp"; return 1; }
}

# 首次运行 / 计数器回绕 / 重启：只记基线。
if (( LAST_TS == 0 )) || (( out < LAST_OUT )) || (( retr < LAST_RETR )) || (( now < LAST_TS )); then
  LAST_DROP_TS=$now
  LAST_CHANGE_TS=$now
  OK_COUNT=0; HIGH_COUNT=0
  save_state
  echo "基线建立：out=$out retr=$retr"
  exit 0
fi
d_out=$(( out - LAST_OUT )); d_retr=$(( retr - LAST_RETR )); d_sec=$(( now - LAST_TS ))
(( d_sec > 0 )) || d_sec=1
old=$CUR_KBIT
reason=""

if (( d_out >= 2000 )); then
  ratio_ppm=$(LC_ALL=C awk -v r="$d_retr" -v o="$d_out" 'BEGIN {printf "%.0f", r*1000000/o}')
  # 启发式策略；统计来自整机本地 TCP 发送，不是每条连接/出口的可用带宽。
  if [[ "$RETRANS_POLICY" == throughput ]]; then
    raise_ppm=10000; drop_ppm=30000; severe_ppm=80000
    bad_windows=2; raise_windows=1; drop_keep=94; raise_pct=12; min_raise_pct=4
    probe_pct=4; probe_wait=90; stable_wait=90
  else
    raise_ppm=3000; drop_ppm=20000; severe_ppm=50000
    bad_windows=1; raise_windows=2; drop_keep=92; raise_pct=8; min_raise_pct=2
    probe_pct=2; probe_wait=120; stable_wait=300
  fi
  if (( ratio_ppm > severe_ppm )); then
    CUR_KBIT=$(( CUR_KBIT * 85 / 100 ))
    OK_COUNT=0; HIGH_COUNT=0
    LAST_DROP_TS=$now
    reason="严重重传"
  elif (( ratio_ppm > drop_ppm )); then
    HIGH_COUNT=$(( HIGH_COUNT + 1 ))
    OK_COUNT=0
    if (( HIGH_COUNT >= bad_windows )); then
      CUR_KBIT=$(( CUR_KBIT * drop_keep / 100 ))
      HIGH_COUNT=0; LAST_DROP_TS=$now
      reason="持续重传偏高"
    fi
  elif (( ratio_ppm <= raise_ppm )); then
    HIGH_COUNT=0
    OK_COUNT=$(( OK_COUNT + 1 ))
    if (( OK_COUNT >= raise_windows )); then
      if (( CUR_KBIT < CEIL_KBIT )); then
        step=$(( CUR_KBIT * raise_pct / 100 )); min_step=$(( CEIL_KBIT * min_raise_pct / 100 ))
        (( step < min_step )) && step=$min_step
        CUR_KBIT=$(( CUR_KBIT + step ))
        reason="可接受重传/低重传样本"
      fi
      OK_COUNT=0
    fi
  else
    OK_COUNT=0; HIGH_COUNT=0
    if (( CUR_KBIT < CEIL_KBIT && now - LAST_DROP_TS >= stable_wait && now - LAST_CHANGE_TS >= probe_wait )); then
      CUR_KBIT=$(( CUR_KBIT + CEIL_KBIT * probe_pct / 100 ))
      reason="可接受重传区间探测"
    fi
  fi

  # 得到足够样本后才推进统计基线。样本不足时保留累计窗口，避免每 30 秒
  # 清零导致低流量永远达不到判定门槛。
  LAST_OUT_NEXT=$out; LAST_RETR_NEXT=$retr; LAST_TS_NEXT=$now
else
  OK_COUNT=0; HIGH_COUNT=0
  LAST_OUT_NEXT=$LAST_OUT; LAST_RETR_NEXT=$LAST_RETR; LAST_TS_NEXT=$LAST_TS
  # 无明显拥塞证据满 2 分钟后，每 2 分钟回升上限的 3%。
  if (( CUR_KBIT < CEIL_KBIT && now - LAST_DROP_TS >= 120 && now - LAST_CHANGE_TS >= 120 )); then
    step=$(( CEIL_KBIT * 3 / 100 )); (( step < 1000 )) && step=1000
    CUR_KBIT=$(( CUR_KBIT + step ))
    reason="低流量积极回升"
  fi
fi
(( CUR_KBIT > CEIL_KBIT )) && CUR_KBIT=$CEIL_KBIT
(( CUR_KBIT < FLOOR_KBIT )) && CUR_KBIT=$FLOOR_KBIT

if (( CUR_KBIT != old )); then
  if tc qdisc change dev "$IFACE" root cake bandwidth "${CUR_KBIT}Kbit"; then
    LAST_CHANGE_TS=$now
    if (( d_out > 0 )); then
      LC_ALL=C awk -v why="$reason" -v o="$old" -v n="$CUR_KBIT" -v r="$d_retr" -v t="$d_out" -v s="$d_sec" \
        'BEGIN{printf "整形 %s -> %s Kbit（%s；%s s 内重传 %s/%s = %.3f%%）\n", o, n, why, s, r, t, r*100/t}'
    else
      echo "整形 $old -> $CUR_KBIT Kbit（$reason；${d_sec}s 内无发送样本）"
    fi
  else
    echo "tc 调整失败，保持 $old Kbit"
    CUR_KBIT=$old
  fi
elif [[ -n "$reason" ]] && (( d_out > 0 )); then
  LC_ALL=C awk -v why="$reason" -v cur="$CUR_KBIT" -v r="$d_retr" -v t="$d_out" -v s="$d_sec" \
    'BEGIN{printf "保持边界速率 %s Kbit（%s；%s s 内重传 %s/%s = %.3f%%）\n", cur, why, s, r, t, r*100/t}'
elif (( d_out < 2000 )); then
  echo "累计样本不足（${d_sec}s 内 ${d_out} 段），保持 ${CUR_KBIT} Kbit；满 2000 段评估或到期回升"
fi
if [[ -n "${LAST_OUT_NEXT:-}" ]]; then
  out=$LAST_OUT_NEXT; retr=$LAST_RETR_NEXT; now=$LAST_TS_NEXT
fi
save_state
ADAPT_EOF
  } > "$tmp"
  bash -n "$tmp"
  chmod 0755 "$tmp"
  mv -f -- "$tmp" "$ADAPT_RUNTIME_FILE"

  adapt_floor_kbit=$(clamp "$(( CAKE_RATE_KBIT * 2 / 5 ))" 1000 "$CAKE_RATE_KBIT")
  {
    printf 'IFACE=%s\n' "$IFACE"
    printf 'CEIL_KBIT=%s\n' "$CAKE_RATE_KBIT"
    # 小于 50 Mbps 的线路，下限也不能超过上限。
    printf 'FLOOR_KBIT=%s\n' "$adapt_floor_kbit"
    printf 'CUR_KBIT=%s\n' "$CAKE_RATE_KBIT"
    printf 'RETRANS_POLICY=%s\n' "$RETRANS_POLICY"
    printf 'OK_COUNT=0\nHIGH_COUNT=0\nLAST_OUT=0\nLAST_RETR=0\nLAST_TS=0\nLAST_DROP_TS=0\nLAST_CHANGE_TS=0\n'
  } | atomic_write "$ADAPT_STATE_FILE" 0644

  if systemd_available; then
    atomic_write "$ADAPT_SERVICE_FILE" 0644 <<EOF
[Unit]
Description=Adaptive cake shaping adjustment (tcp-tune)
Documentation=man:tc(8)
After=network-online.target
ConditionPathExists=$ADAPT_STATE_FILE

[Service]
Type=oneshot
ExecStart=$ADAPT_RUNTIME_FILE
EOF
    atomic_write "$ADAPT_TIMER_FILE" 0644 <<EOF
[Unit]
Description=Periodic adaptive cake shaping adjustment (tcp-tune)

[Timer]
OnBootSec=2min
OnUnitActiveSec=30s
AccuracySec=5s

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload >/dev/null 2>&1 || true
    if systemctl enable --now "$ADAPT_TIMER_NAME" >/dev/null 2>&1; then
      ok "已启用自适应整形：$ADAPT_TIMER_NAME（每 30s 调，上限 $((CAKE_RATE_KBIT/1000)) Mbps，下限 ${adapt_floor_kbit} Kbit）"
    else
      warn "自适应整形单元启用失败；整形仍按固定速率运行"
      return 1
    fi
  else
    warn "自适应整形需要 systemd"
    return 1
  fi
}

apply_config() {
  require_root
  command -v sysctl >/dev/null 2>&1 || die "缺少 sysctl（procps/procps-ng）"
  command -v tc >/dev/null 2>&1 || die "缺少 tc（iproute2）"
  validate_inputs
  detect_interface
  calculate
  if (( ADAPT )) && ! systemd_available; then die "自适应整形需要 systemd；请选固定整形或不整形"; fi
  acquire_mutation_lock
  if [[ -r "$INPUT_STATE_FILE" ]]; then
    local old_iface
    old_iface=$(sed -n 's/^IFACE=//p' "$INPUT_STATE_FILE" | head -n1)
    [[ -z "$old_iface" || "$old_iface" == "$IFACE" ]] || die "当前工具管理 $old_iface；更换网卡前请先卸载，以免旧网卡残留调优"
  fi
  find_conflicts
  audit_sysctl_sources
  collect_orphans

  local backup_dir path
  install -d -m 0700 "$BACKUP_ROOT"
  backup_dir=$(mktemp -d "$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S).XXXXXX")
  CURRENT_BACKUP_DIR=$backup_dir
  while IFS= read -r path; do backup_file "$path" "$backup_dir"; done < <(managed_paths)
  if [[ -r "$BACKUP_ROOT/latest" ]]; then cp "$BACKUP_ROOT/latest" "$backup_dir/parent-backup"; fi
  capture_service_state "$backup_dir"
  capture_live_state "$backup_dir"
  remember_live_qdisc "$backup_dir"
  # 在任何 live 修改前完成快照；错误/信号都走同一条回滚路径。
  TRANSACTION_ACTIVE=1
  trap 'transaction_failed "$?"' ERR
  trap 'transaction_failed 130' INT
  trap 'transaction_failed 143' TERM
  trap 'transaction_failed 129' HUP
  stop_managed_services
  load_network_modules
  if ! cc_available "$CC"; then
    if [[ "$CC_REQUEST" == auto ]] && cc_available cubic; then CC=cubic; warn "BBR 不可用，auto 模式已改用 Cubic";
    else die "当前内核不支持 $CC；可改选 --cc auto 或 --cc cubic"; fi
  fi
  adapt_netdev_budget_usecs

  if ((${#CONFLICTS[@]})); then
    if ((RESOLVE_CONFLICTS)); then remove_conflict_files "$backup_dir";
    else warn "仍有 ${#CONFLICTS[@]} 条重复参数；--resolve-conflicts 可备份并接管旧文件"; fi
  fi
  write_current_config
  if (( VERBOSE )); then sysctl -p "$CONFIG_FILE"; else sysctl -p "$CONFIG_FILE" >/dev/null; fi
  if ! apply_live_qdisc; then
    if [[ "$QDISC" == cake && "$QDISC_REQUEST" == auto ]]; then
      warn "自动选择的 cake 不可用，降级为 FQ + 不整形（保留原场景与拥塞控制）"
      local saved_cc=$CC saved_budget_usecs=$NETDEV_BUDGET_USECS
      QDISC_REQUEST=fq; SHAPE_REQUEST=off; CAKE_RATE_MBPS=""
      calculate
      CC=$saved_cc
      NETDEV_BUDGET_USECS=$saved_budget_usecs
      load_network_modules
      write_current_config
      sysctl -p "$CONFIG_FILE" >/dev/null
      apply_live_qdisc
    else
      die "$QDISC 挂载失败；保持上一模式，正在回滚"
    fi
  fi
  apply_rps
  tune_nic_offloads
  remove_legacy_runtime
  install_qdisc_persistence
  install_adaptive_shaping
  save_link_settings
  printf '%s\n' "$backup_dir" | atomic_write "$BACKUP_ROOT/latest" 0644
  if [[ ! -r "$BACKUP_ROOT/baseline" ]]; then
    printf '%s\n' "$backup_dir" | atomic_write "$BACKUP_ROOT/baseline" 0644
  fi
  TRANSACTION_ACTIVE=0
  trap - ERR INT TERM HUP
  exec 9>&-
  say
  ok "优化完成"
  say "  • 算法：$CC + $QDISC"
  if (( ADAPT )); then say "  • 整形：自适应，上限 $((CAKE_RATE_KBIT/1000)) Mbps"
  elif [[ -n "$CAKE_RATE_KBIT" ]]; then say "  • 整形：固定 $((CAKE_RATE_KBIT/1000)) Mbps"
  else say "  • 整形：关闭"; fi
  say "  • 配置：$CONFIG_FILE"
  say "  • 备份：$backup_dir"
}

write_current_config() {
  emit_config | atomic_write "$CONFIG_FILE" 0644
  { [[ "$CC" != bbr ]] || printf '%s\n' tcp_bbr; printf '%s\n' "sch_$QDISC"; } | atomic_write "$MODULE_FILE" 0644
}

resolve_existing_path() {
  if command -v realpath >/dev/null 2>&1; then
    realpath -e -- "$1" 2>/dev/null
  else
    readlink -e -- "$1" 2>/dev/null
  fi
}

validated_backup_pointer() {
  local pointer=$1 path root target
  [[ -r "$pointer" ]] || return 1
  target=$(<"$pointer")
  [[ -n "$target" ]] || return 1
  path=$(resolve_existing_path "$target") || return 1
  root=$(resolve_existing_path "$BACKUP_ROOT") || return 1
  [[ "$path" == "$root"/* && -d "$path" ]] || return 1
  printf '%s' "$path"
}

restore_latest() {
  require_root
  local backup_dir
  backup_dir=$(validated_backup_pointer "$BACKUP_ROOT/latest") || die "没有有效的备份记录"
  [[ -r "$backup_dir/files.list" ]] || die "这是旧版不完整备份，请用原版脚本恢复"
  confirm "恢复备份 $backup_dir？" || { info "已取消"; return 0; }
  acquire_mutation_lock
  local locked_backup_dir
  locked_backup_dir=$(validated_backup_pointer "$BACKUP_ROOT/latest") || die "等待确认期间备份已改变，请重新执行 restore"
  [[ "$locked_backup_dir" == "$backup_dir" ]] || die "等待确认期间最新备份已改变，请重新执行 restore"
  if ! restore_from "$backup_dir"; then exec 9>&-; die "部分恢复失败，请检查 $backup_dir"; fi
  if [[ -r "$backup_dir/parent-backup" ]]; then cp "$backup_dir/parent-backup" "$BACKUP_ROOT/latest"; else rm -f "$BACKUP_ROOT/latest"; fi
  # 回到首次调优之前后，下次 apply 重新记录基线。
  if [[ -r "$BACKUP_ROOT/baseline" && "$(<"$BACKUP_ROOT/baseline")" == "$backup_dir" ]]; then rm -f "$BACKUP_ROOT/baseline"; fi
  exec 9>&-
  ok "已恢复文件、内核参数、队列和原调速定时器：$backup_dir"
}

extract_iface_from_file() {
  local file=$1 value
  [[ -r "$file" ]] || return 0
  value=$(sed -n 's/^IFACE=//p' "$file" 2>/dev/null | head -n1 || true)
  if [[ "$value" == \"*\" && "$value" == *\" ]] || [[ "$value" == \'*\' && "$value" == *\' ]]; then
    value=${value:1:${#value}-2}
  fi
  if [[ -n "$value" && "$value" != -* && "$value" =~ ^[a-zA-Z0-9_.:@-]+$ ]]; then
    printf '%s' "$value"
  fi
}

detect_uninstall_interfaces() {
  local baseline_dir=${1:-} cand file
  UNINSTALL_IFACES=()
  add_uninstall_iface() {
    local name=$1 item
    [[ -n "$name" && "$name" != auto && "$name" != -* && "$name" =~ ^[a-zA-Z0-9_.:@-]+$ ]] || return 0
    for item in "${UNINSTALL_IFACES[@]}"; do [[ "$item" != "$name" ]] || return 0; done
    UNINSTALL_IFACES+=("$name")
  }
  if [[ "$IFACE" != auto ]]; then add_uninstall_iface "$IFACE"; fi
  for file in "$INPUT_STATE_FILE" "$ADAPT_STATE_FILE" "$QDISC_RUNTIME_FILE" "$LEGACY_RUNTIME_FILE"; do
    cand=$(extract_iface_from_file "$file")
    if [[ -n "$cand" ]]; then add_uninstall_iface "$cand"; fi
  done
  if [[ -n "$baseline_dir" ]]; then
    for file in "$baseline_dir/qdisc.iface" "$baseline_dir/offload.iface"; do
      if [[ -r "$file" ]]; then
        cand=$(<"$file")
        add_uninstall_iface "$cand"
      fi
    done
  fi
  if ((${#UNINSTALL_IFACES[@]} == 0)); then
    cand=$(detect_default_interface || true)
    if [[ -n "$cand" ]]; then add_uninstall_iface "$cand"; fi
  fi
}

inspect_uninstall_state() {
  local path unit state link
  UNINSTALL_BASELINE=""
  UNINSTALL_FILES=()
  UNINSTALL_UNITS=()
  UNINSTALL_SYMLINKS=()
  UNINSTALL_HAS_CLI=0
  UNINSTALL_CLI_FOREIGN=0
  UNINSTALL_HAS_BACKUPS=0
  UNINSTALL_BACKUP_COUNT=0
  UNINSTALL_BACKUP_UNREADABLE=0
  UNINSTALL_UNMANAGED_COUNT=0

  if [[ -d "$BACKUP_ROOT" ]]; then
    UNINSTALL_HAS_BACKUPS=1
    if [[ -r "$BACKUP_ROOT" && -x "$BACKUP_ROOT" ]]; then
      UNINSTALL_BACKUP_COUNT=$(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)
      UNINSTALL_BACKUP_COUNT=$(norm_uint "${UNINSTALL_BACKUP_COUNT//[[:space:]]/}")
      if path=$(validated_backup_pointer "$BACKUP_ROOT/baseline" 2>/dev/null); then
        if [[ -r "$path/files.list" ]]; then
          UNINSTALL_BASELINE=$path
        fi
      fi
    else
      UNINSTALL_BACKUP_UNREADABLE=1
    fi
  fi

  for path in "$CONFIG_FILE" "$MODULE_FILE" "$LEGACY_RUNTIME_FILE" "$LEGACY_SERVICE_FILE" \
    "$QDISC_RUNTIME_FILE" "$QDISC_SERVICE_FILE" "$ADAPT_RUNTIME_FILE" "$ADAPT_SERVICE_FILE" \
    "$ADAPT_TIMER_FILE" "$ADAPT_STATE_FILE" "$INPUT_STATE_FILE"; do
    if [[ -e "$path" || -L "$path" ]]; then
      UNINSTALL_FILES+=("$path")
    fi
  done

  if systemd_available; then
    for unit in "${MANAGED_UNITS[@]}"; do
      state=$(systemctl show -p LoadState --value "$unit" 2>/dev/null || true)
      if [[ -n "$state" && "$state" != not-found ]]; then
        UNINSTALL_UNITS+=("$unit")
      else
        state=$(systemctl is-enabled "$unit" 2>/dev/null || true)
        case "$state" in enabled|enabled-runtime|linked|linked-runtime) UNINSTALL_UNITS+=("$unit") ;; esac
      fi
    done
  fi
  for unit in "${MANAGED_UNITS[@]}"; do
    for link in /etc/systemd/system/*.wants/"$unit" /etc/systemd/system/*.requires/"$unit" \
      /run/systemd/system/*.wants/"$unit" /run/systemd/system/*.requires/"$unit"; do
      [[ -L "$link" ]] && UNINSTALL_SYMLINKS+=("$link") || true
    done
  done

  if is_managed_cli_file; then
    UNINSTALL_HAS_CLI=1
  elif [[ -e "$CLI_FILE" || -L "$CLI_FILE" ]]; then
    UNINSTALL_CLI_FOREIGN=1
  fi

  if [[ -r "$CONFIG_FILE" ]] && is_managed_sysctl_file "$CONFIG_FILE"; then
    local extra
    extra=$(unmanaged_keys_in "$CONFIG_FILE" || true)
    if [[ -n "$extra" ]]; then
      UNINSTALL_UNMANAGED_COUNT=$(printf '%s\n' "$extra" | wc -l)
      UNINSTALL_UNMANAGED_COUNT=$(norm_uint "${UNINSTALL_UNMANAGED_COUNT//[[:space:]]/}")
    fi
  fi

  detect_uninstall_interfaces "$UNINSTALL_BASELINE"
}

join_by_space() { local IFS=' '; printf '%s' "$*"; }

preview_uninstall_plan() {
  local item
  say
  say "${C_BOLD}卸载计划${C_RESET}"
  if (( UNINSTALL_BACKUP_UNREADABLE )); then
    warn "当前权限无法读取 $BACKUP_ROOT（建议用 sudo 执行 --dry-run 获取完整基线信息）"
  fi
  if [[ -n "$UNINSTALL_BASELINE" ]]; then
    say "  • 卸载方式：精确基线恢复（基线：$UNINSTALL_BASELINE）"
    say "  • 网络恢复：恢复首次调优前的 sysctl、队列、RPS、offload 及原配置文件"
  elif (( ${#UNINSTALL_FILES[@]} > 0 || ${#UNINSTALL_UNITS[@]} > 0 || ${#UNINSTALL_SYMLINKS[@]} > 0 )); then
    say "  • 卸载方式：安全兜底清理（未找到有效首次基线）"
    say "  • 网络处理：移除受管配置与服务、清除 CAKE/FQ 队列与 RPS，并重载剩余 sysctl"
    if (( UNINSTALL_UNMANAGED_COUNT > 0 )); then
      say "  • 键保留：$CONFIG_FILE 中有 ${UNINSTALL_UNMANAGED_COUNT} 条非调优参数，将转存至 /etc/sysctl.d/90-pre-tcp-tune-retained.conf"
    fi
  else
    say "  • 网络配置：未检测到已安装的受管配置或服务，跳过网络还原"
  fi
  if (( ${#UNINSTALL_UNITS[@]} > 0 )); then
    say "  • 停用服务：$(join_by_space "${UNINSTALL_UNITS[@]}")"
  fi
  if (( ${#UNINSTALL_FILES[@]} > 0 )); then
    say "  • 清理文件（${#UNINSTALL_FILES[@]} 个）："
    for item in "${UNINSTALL_FILES[@]}"; do say "    - $item"; done
  fi
  if (( ${#UNINSTALL_SYMLINKS[@]} > 0 )); then
    say "  • 清理残留启用链接：${#UNINSTALL_SYMLINKS[@]} 个"
  fi
  if (( ${#UNINSTALL_IFACES[@]} > 0 )); then
    say "  • 涉及网卡：$(join_by_space "${UNINSTALL_IFACES[@]}")"
  fi
  if (( UNINSTALL_REMOVE_CLI )); then
    if (( UNINSTALL_HAS_CLI )); then
      say "  • 命令文件：移除 $CLI_FILE"
    elif (( UNINSTALL_CLI_FOREIGN )); then
      warn "$CLI_FILE 不是本工具安装的常规文件，将跳过删除"
    else
      say "  • 命令文件：$CLI_FILE 未安装"
    fi
  else
    if (( UNINSTALL_HAS_CLI )); then
      say "  • 命令文件：保留 $CLI_FILE（加 --remove-cli 或 --purge 可同时移除）"
    fi
  fi
  if (( UNINSTALL_PURGE )); then
    if (( UNINSTALL_HAS_BACKUPS )); then
      say "  • 历史备份：删除 $BACKUP_ROOT（当前 ${UNINSTALL_BACKUP_COUNT} 份快照）"
    else
      say "  • 历史备份：$BACKUP_ROOT 不存在"
    fi
  else
    if (( UNINSTALL_HAS_BACKUPS )); then
      say "  • 历史备份：保留 $BACKUP_ROOT（当前 ${UNINSTALL_BACKUP_COUNT} 份快照；加 --purge 可同时删除）"
    fi
  fi
}

fallback_uninstall() {
  local failed=0 partial=0 snap_dir="" path iface listing root_kind classes filters queue
  stop_and_disable_managed_services

  # 非 purge 模式下，先将当前受管文件做一份安全快照，避免误删不可回溯。
  if (( ! UNINSTALL_PURGE )) && (( ${#UNINSTALL_FILES[@]} > 0 )); then
    install -d -m 0700 "$BACKUP_ROOT"
    snap_dir=$(mktemp -d "$BACKUP_ROOT/uninstall-$(date +%Y%m%d-%H%M%S).XXXXXX")
    for path in "${UNINSTALL_FILES[@]}"; do
      backup_file "$path" "$snap_dir"
    done
    info "已备份待清理的受管文件到：$snap_dir"
  fi

  if [[ -r "$CONFIG_FILE" ]]; then
    if is_managed_sysctl_file "$CONFIG_FILE"; then
      preserve_unmanaged_sysctl_keys "$CONFIG_FILE" || failed=1
      rm -f -- "$CONFIG_FILE" || failed=1
    else
      warn "$CONFIG_FILE 不含本工具标识，已跳过删除"
      partial=1
    fi
  fi

  for path in "$MODULE_FILE" "$LEGACY_RUNTIME_FILE" "$LEGACY_SERVICE_FILE" \
    "$QDISC_RUNTIME_FILE" "$QDISC_SERVICE_FILE" "$ADAPT_RUNTIME_FILE" \
    "$ADAPT_SERVICE_FILE" "$ADAPT_TIMER_FILE" "$ADAPT_STATE_FILE" "$INPUT_STATE_FILE"; do
    [[ -e "$path" || -L "$path" ]] && { rm -f -- "$path" || failed=1; } || true
  done

  if systemd_available; then
    systemctl daemon-reload >/dev/null 2>&1 || failed=1
    local unit
    for unit in "${MANAGED_UNITS[@]}"; do
      systemctl reset-failed "$unit" >/dev/null 2>&1 || true
    done
  fi

  # 先恢复系统其余 sysctl 配置，确保 net.core.default_qdisc 不再停留在 cake，
  # 随后执行 tc qdisc del root 时内核才会重建为正确的默认队列（而非再次建出 cake 0:）。
  if command -v sysctl >/dev/null 2>&1; then
    sysctl -q -w net.core.rps_sock_flow_entries=0 >/dev/null 2>&1 || true
    sysctl --system >/dev/null 2>&1 || true
    if [[ "$(sysctl -n net.core.default_qdisc 2>/dev/null || true)" == cake ]]; then
      sysctl -q -w net.core.default_qdisc=fq_codel >/dev/null 2>&1 \
        || sysctl -q -w net.core.default_qdisc=fq >/dev/null 2>&1 || true
    fi
  fi

  if command -v tc >/dev/null 2>&1; then
    for iface in "${UNINSTALL_IFACES[@]}"; do
      [[ -d "$SYS_NET_DIR/$iface" ]] || { warn "网卡 $iface 不存在，跳过队列清理"; continue; }
      listing=$(tc qdisc show dev "$iface" 2>/dev/null || true)
      root_kind=$(awk '$4=="root" {print $2; exit}' <<< "$listing")
      case "$root_kind" in
        cake|fq|fq_pie)
          classes=$(tc class show dev "$iface" 2>/dev/null || true)
          filters=$(tc filter show dev "$iface" 2>/dev/null || true)
          if grep -qE '^class (htb|hfsc|cbq|drr|qfq)' <<< "$classes" || [[ -n "$filters" ]]; then
            warn "网卡 $iface 存在自定义 class/filter，跳过自动重置队列"
            partial=1
          elif tc qdisc del dev "$iface" root 2>/dev/null; then
            ok "已清除 $iface 的 $root_kind 队列并恢复内核默认根队列"
          else
            warn "无法重置 $iface 的 $root_kind 队列，请手动检查 tc qdisc show dev $iface"
            partial=1
          fi
          ;;
        mq|fq_codel|pfifo_fast|noqueue|"") ;;
        *)
          warn "网卡 $iface 当前根队列为 $root_kind（非本工具受管类型），已保留"
          ;;
      esac
    done
  fi

  for iface in "${UNINSTALL_IFACES[@]}"; do
    [[ -d "$SYS_NET_DIR/$iface/queues" ]] || continue
    for queue in "$SYS_NET_DIR/$iface/queues"/rx-*; do
      [[ -d "$queue" ]] || continue
      if [[ -w "$queue/rps_cpus" ]]; then printf '0' > "$queue/rps_cpus" 2>/dev/null || true; fi
      if [[ -w "$queue/rps_flow_cnt" ]]; then printf '0' > "$queue/rps_flow_cnt" 2>/dev/null || true; fi
    done
  done
  warn "因缺少首次基线，实时内存/TCP sysctl 无法逐项还原到调优前原值；未被其他 sysctl.d 覆盖的项将在重启后恢复内核默认"
  if (( failed == 0 && partial == 0 )); then
    return 0
  fi
  warn "有项目未能自动清理或已被跳过；备份已保留，请按上方提示手动处理后重试"
  return 1
}

verify_uninstall_result() {
  local remain=() path unit iface qline
  for path in "$CONFIG_FILE" "$MODULE_FILE" "$LEGACY_RUNTIME_FILE" "$LEGACY_SERVICE_FILE" \
    "$QDISC_RUNTIME_FILE" "$QDISC_SERVICE_FILE" "$ADAPT_RUNTIME_FILE" "$ADAPT_SERVICE_FILE" \
    "$ADAPT_TIMER_FILE" "$ADAPT_STATE_FILE" "$INPUT_STATE_FILE"; do
    [[ -e "$path" || -L "$path" ]] && remain+=("$path") || true
  done
  say
  say "${C_BOLD}卸载后核验${C_RESET}"
  if (( ${#remain[@]} == 0 )); then
    ok "所有受管配置、运行脚本、状态文件与 systemd 单元已清理"
  else
    warn "仍有未清理文件：$(join_by_space "${remain[@]}")"
  fi
  if systemd_available; then
    local active_units=()
    for unit in "${MANAGED_UNITS[@]}"; do
      if systemctl is-active "$unit" >/dev/null 2>&1 || systemctl is-enabled "$unit" >/dev/null 2>&1; then
        active_units+=("$unit")
      fi
    done
    if (( ${#active_units[@]} == 0 )); then
      ok "所有受管 systemd 服务与定时器均已停用"
    else
      warn "仍有受管单元处于启用/活动状态：$(join_by_space "${active_units[@]}")"
    fi
  fi
  printf '  %-16s %s + %s\n' "当前算法" \
    "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || say unavailable)" \
    "$(sysctl -n net.core.default_qdisc 2>/dev/null || say unavailable)"
  printf '  %-16s %s\n' "tcp_rmem" "$(sysctl -n net.ipv4.tcp_rmem 2>/dev/null || say unavailable)"
  printf '  %-16s %s\n' "tcp_wmem" "$(sysctl -n net.ipv4.tcp_wmem 2>/dev/null || say unavailable)"
  if command -v tc >/dev/null 2>&1 && (( ${#UNINSTALL_IFACES[@]} > 0 )); then
    iface=${UNINSTALL_IFACES[0]}
    if [[ -d "$SYS_NET_DIR/$iface" ]]; then
      qline=$(tc qdisc show dev "$iface" 2>/dev/null | awk '$0 ~ / root / {print; exit}')
      if [[ -n "$qline" ]]; then printf '  %-16s %s\n' "$iface 根队列" "$qline"; fi
    fi
  fi
}

uninstall_config() {
  [[ "$IFACE" == auto || ( "$IFACE" != -* && "$IFACE" =~ ^[a-zA-Z0-9_.:@-]+$ ) ]] || die "网卡名称含有非法字符"
  if (( ! DRY_RUN )); then require_root; fi
  inspect_uninstall_state

  local has_net_state=0
  if [[ -n "$UNINSTALL_BASELINE" ]] || (( ${#UNINSTALL_FILES[@]} > 0 || ${#UNINSTALL_UNITS[@]} > 0 || ${#UNINSTALL_SYMLINKS[@]} > 0 )); then
    has_net_state=1
  fi
  if (( ! has_net_state && ! UNINSTALL_HAS_CLI && ! UNINSTALL_HAS_BACKUPS )); then
    info "未检测到已安装的 tcp-tune 配置、服务、命令或备份，无需卸载"
    return 0
  fi

  preview_uninstall_plan
  if (( DRY_RUN )); then
    info "卸载预览结束，未作任何修改"
    return 0
  fi

  # 交互模式下且用户未显式通过 --remove-cli/--purge/--yes 指定范围时，提供分层卸载选择。
  if is_interactive && (( ! UNINSTALL_REMOVE_CLI && ! UNINSTALL_PURGE )); then
    local mode_choice
    if (( has_net_state )); then
      choose_option mode_choice "请选择卸载范围" 1 \
        'standard|标准卸载：恢复/清理网络设置与服务（保留 tcp-tune 命令与备份）' \
        'cli|卸载并移除 tcp-tune 命令（保留备份）' \
        'purge|彻底卸载：恢复/清理网络设置，并删除 tcp-tune 命令与所有备份' \
        'cancel|取消卸载'
    else
      choose_option mode_choice "未发现活动调优配置，请选择要清理的残留项" 1 \
        'cli|仅移除 tcp-tune 命令（保留备份）' \
        'purge|同时移除 tcp-tune 命令与所有备份' \
        'cancel|取消'
    fi
    case "$mode_choice" in
      standard) ;;
      cli) UNINSTALL_REMOVE_CLI=1 ;;
      purge) UNINSTALL_PURGE=1; UNINSTALL_REMOVE_CLI=1 ;;
      cancel) info "已取消"; return 0 ;;
    esac
  else
    if (( ! has_net_state && ! UNINSTALL_REMOVE_CLI && ! UNINSTALL_PURGE )); then
      info "未发现活动调优配置或服务；如需移除命令或备份请使用 --remove-cli 或 --purge"
      return 0
    fi
    local confirm_msg="确认执行卸载？"
    if (( UNINSTALL_PURGE )); then
      confirm_msg="确认彻底卸载并删除 tcp-tune 命令与所有历史备份？"
    elif (( UNINSTALL_REMOVE_CLI )); then
      confirm_msg="确认卸载并同时移除 tcp-tune 命令（保留历史备份）？"
    elif [[ -n "$UNINSTALL_BASELINE" ]]; then
      confirm_msg="确认卸载并恢复首次调优之前的设置（保留命令与备份）？"
    else
      confirm_msg="缺少首次基线，确认执行安全兜底卸载（清除受管配置/服务/队列）？"
    fi
    confirm "$confirm_msg" || { info "已取消"; return 0; }
  fi

  local expected_baseline=$UNINSTALL_BASELINE
  acquire_mutation_lock
  # 在锁内重新检查，避免确认期间状态变化。
  inspect_uninstall_state
  if [[ -n "$expected_baseline" && "$UNINSTALL_BASELINE" != "$expected_baseline" ]]; then
    exec 9>&-
    die "等待确认期间基线已改变，请重新执行 uninstall"
  fi

  local failed=0
  if [[ -n "$UNINSTALL_BASELINE" ]]; then
    if ! restore_from "$UNINSTALL_BASELINE" uninstall; then
      failed=1
    fi
  elif (( ${#UNINSTALL_FILES[@]} > 0 || ${#UNINSTALL_UNITS[@]} > 0 || ${#UNINSTALL_SYMLINKS[@]} > 0 )); then
    if ! fallback_uninstall; then
      failed=1
    fi
  fi

  # 清理已变空的状态目录。
  [[ -d "$ADAPT_STATE_DIR" ]] && rmdir "$ADAPT_STATE_DIR" 2>/dev/null || true

  if (( failed )); then
    exec 9>&-
    die "部分卸载操作未完全成功（基线与备份已保留以便排查或重试）；请查看上方提示"
  fi
  rm -f -- "$BACKUP_ROOT/latest" "$BACKUP_ROOT/baseline"

  if (( UNINSTALL_REMOVE_CLI )); then
    if is_managed_cli_file; then
      rm -f -- "$CLI_FILE"
      ok "已移除命令：$CLI_FILE"
    elif [[ -e "$CLI_FILE" || -L "$CLI_FILE" ]]; then
      warn "$CLI_FILE 不是本工具安装的常规文件，已跳过删除"
    fi
  fi

  if (( UNINSTALL_PURGE )); then
    if [[ -d "$BACKUP_ROOT" ]]; then
      if [[ -n "$BACKUP_ROOT" && "$BACKUP_ROOT" != / && "$BACKUP_ROOT" != /var && "$BACKUP_ROOT" != /var/backups ]]; then
        rm -rf -- "$BACKUP_ROOT"
        ok "已删除所有历史备份：$BACKUP_ROOT"
      else
        warn "备份目录路径异常，已跳过删除：$BACKUP_ROOT"
      fi
    fi
  fi

  exec 9>&-
  if (( UNINSTALL_PURGE )); then
    rm -f -- "$MUTATION_LOCK_FILE" 2>/dev/null || true
  fi

  verify_uninstall_result
  if (( UNINSTALL_PURGE )); then
    ok "彻底卸载完成"
  elif [[ -n "$UNINSTALL_BASELINE" ]]; then
    ok "已恢复首次调优之前的设置；备份仍保留在 $BACKUP_ROOT"
  else
    ok "卸载清理完成"
  fi
}

summarize_tcp_windows() {
  # ss -Htinm 每条连接分两行输出：第一行为端点（带 state 过滤且 -H 时为 4 列，
  # State 列被省略；未过滤时为 5 列），第二行为 TCP 内部信息。
  # 窗口/时延都是瞬时快照；仅提示发送数据连接，不将其当作测速结果。
  LC_ALL=C awk '
    !/^[[:space:]]/ {
      if (NF >= 5) conn = $4 " -> " $5
      else if (NF >= 4) conn = $3 " -> " $4
      else conn = ""
      next
    }
    {
      sent=wnd=rtt=busy=limited=sendlimited=0
      for(i=1;i<=NF;i++) {
        split($i, a, ":")
        if(a[1]=="bytes_sent") sent=a[2]+0
        if(a[1]=="snd_wnd") wnd=a[2]+0
        if(a[1]=="rtt") {split(a[2], b, "/"); rtt=b[1]+0}
        if(a[1]=="busy") busy=a[2]+0
        if(a[1]=="rwnd_limited") limited=a[2]+0
        if(a[1]=="sndbuf_limited") sendlimited=a[2]+0
      }
      label = (conn != "") ? ("（" conn "）") : ""
      if(sent >= 1048576 && busy >= 1000 && limited/busy >= 0.5) {
        printf "  ! 发送数据连接%s累计受对端窗口限制 %.1f%%", label, limited*100/busy
        if(wnd > 0 && rtt > 0)
          printf "；当前窗口 %.2f MiB / RTT %.1f ms ≈ %.1f Mbps", wnd/1048576, rtt, wnd*8/rtt/1000
        printf "。\n"
        if (!rwnd_hint++) {
          print "    优先检查接收端自动调节、应用 SO_RCVBUF 与接收性能；只增大发送端上限未必有效。"
          print "    窗口估算来自瞬时快照，不是线路容量或稳定吞吐上限；请结合多次采样和同端点实测。"
        }
      }
      if(sent >= 1048576 && busy >= 1000 && sendlimited/busy >= 0.5) {
        printf "  ! 发送数据连接%s累计受本地发送缓冲限制 %.1f%%。\n", label, sendlimited*100/busy
        if (!sndbuf_hint++) {
          print "    检查本地 tcp_wmem、应用 SO_SNDBUF 与发送供给；在内存预算内验证，不自动放大参数。"
        }
      }
    }'
}

diagnose() {
  show_version
  status
  say
  say "单线程诊断（请在 iperf3 正在运行时执行）"
  local key value
  for key in net.core.rmem_max net.core.wmem_max net.ipv4.tcp_rmem net.ipv4.tcp_wmem \
    net.ipv4.tcp_moderate_rcvbuf net.ipv4.tcp_window_scaling net.ipv4.tcp_sack \
    net.ipv4.tcp_timestamps net.ipv4.tcp_slow_start_after_idle net.ipv4.tcp_notsent_lowat \
    net.ipv4.tcp_adv_win_scale net.ipv4.tcp_no_metrics_save net.ipv4.tcp_limit_output_bytes; do
    value=$(sysctl -n "$key" 2>/dev/null || say unavailable)
    printf '  %s = %s\n' "$key" "$value"
  done
  value=$(sysctl -n net.ipv4.tcp_notsent_lowat 2>/dev/null || true)
  if [[ "$value" =~ ^[0-9]{1,9}$ ]] && (( 10#$value <= 65536 )); then
    info "tcp_notsent_lowat 较小（$value）：它限制未发送数据的排队并影响应用唤醒，不是 TCP 拥塞窗口；需对照实测判断影响。"
  fi
  value=$(sysctl -n vm.panic_on_oom 2>/dev/null || true)
  if [[ "$value" == 1 || "$value" == 2 ]]; then
    warn "当前 vm.panic_on_oom=$value：内存不足可能触发内核 panic；本工具未修改此系统策略。"
  fi
  if [[ -r "$INPUT_STATE_FILE" ]]; then
    say "已保存的链路与模式："
    awk -F= '$1 ~ /^(LOCAL_MBPS|SERVER_MBPS|RTT_MS|MEMORY_MIB|MODE|PROFILE|SHAPE|RETRANS_POLICY)$/ {print "  " $0}' "$INPUT_STATE_FILE"
  fi
  say "TCP 内存使用："
  awk '$1 == "TCP:" || $1 == "sockets:" {print "  " $0}' /proc/net/sockstat 2>/dev/null || true
  say "内存可用量："
  awk '$1 == "MemTotal:" || $1 == "MemAvailable:" {print "  " $0}' /proc/meminfo
  if [[ -n "$DIAG_PORT" ]]; then
    say "活动 TCP 连接（测速端口 $DIAG_PORT，前 80 行）："
  else
    say "活动 TCP 连接（前 80 行，可用 --test-port 筛选测速连接）："
  fi
  if command -v ss >/dev/null 2>&1; then
    local sockets
    if [[ -n "$DIAG_PORT" ]]; then
      sockets=$(ss -Htinm state established "( sport = :$DIAG_PORT or dport = :$DIAG_PORT )" 2>/dev/null || true)
    else
      sockets=$(ss -Htinm state established 2>/dev/null || true)
    fi
    if [[ -n "$sockets" ]]; then
      printf '%s\n' "$sockets" | sed -n '1,80p'
      printf '%s\n' "$sockets" | summarize_tcp_windows
    else
      info "没有可读取的活动连接"
    fi
  else
    warn "缺少 ss，请安装 iproute2 后在测速中运行 diagnose"
  fi
  info "bbr/cubic 是该连接实际算法；rtt 是实际路径延迟；snd_wnd 是对端通告窗口。"
  info "rwnd_limited / sndbuf_limited 表示受对端窗口/本地发送缓冲限制的时间，需结合传输时长观察。"
  info "core.rmem_max/wmem_max 限制显式 socket 缓冲；TCP 自动调节还需检查接收端 tcp_rmem/tcp_wmem 上限。"
  info "iperf3 -w 在两端显式设置缓冲，可能关闭接收自动调节；设置失败时检查两端 core 上限，不将该结果当作吞吐测试。"
  info "iperf3 -R 的发送方在服务器：请在服务器测速期间诊断；数据连接通常有较大的 bytes_sent/bytes_received。"
  info "sysctl 修改通常不会替已有 TCP 连接更换拥塞算法；切换后新建测速连接，并核对 ss 中实际算法。"
  info "新连接也可能继承旧监听 socket 的算法；如果仍是旧算法，请重启 iperf3 服务后复测。"
  info "累计整机重传为 0 不能代表远端发送方或本次测速；请同时保留 iperf3 的 sender/receiver 输出。"
  return 0
}

status() {
  say "${C_BOLD}TCP 当前状态${C_RESET}"
  printf '  %-18s %s\n' "内核" "$(uname -r)"
  printf '  %-18s %s\n' "拥塞控制" "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || say unavailable)"
  printf '  %-18s %s\n' "可用算法" "$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || say unavailable)"
  printf '  %-18s %s\n' "默认 qdisc" "$(sysctl -n net.core.default_qdisc 2>/dev/null || say unavailable)"
  printf '  %-18s %s\n' "rmem_max" "$(sysctl -n net.core.rmem_max 2>/dev/null || say unavailable)"
  printf '  %-18s %s\n' "wmem_max" "$(sysctl -n net.core.wmem_max 2>/dev/null || say unavailable)"
  printf '  %-18s %s\n' "tcp_rmem" "$(sysctl -n net.ipv4.tcp_rmem 2>/dev/null || say unavailable)"
  printf '  %-18s %s\n' "tcp_wmem" "$(sysctl -n net.ipv4.tcp_wmem 2>/dev/null || say unavailable)"
  printf '  %-18s %s\n' "tcp_mem(页)" "$(sysctl -n net.ipv4.tcp_mem 2>/dev/null || say unavailable)"

  local status_iface=$IFACE
  if [[ "$status_iface" == auto ]]; then
    status_iface=""
    if [[ -r "$INPUT_STATE_FILE" ]]; then status_iface=$(sed -n 's/^IFACE=//p' "$INPUT_STATE_FILE" | head -n1); fi
    if [[ -z "$status_iface" ]]; then
      status_iface=$(detect_default_interface || true)
    fi
  fi
  if [[ -n "$status_iface" ]] && command -v tc >/dev/null 2>&1; then
    local tc_snapshot qline qstat
    tc_snapshot=$(tc -s qdisc show dev "$status_iface" 2>/dev/null || true)
    qline=$(printf '%s\n' "$tc_snapshot" | awk '$0 ~ / root / {print; exit}')
    printf '  %-18s %s\n' "实际 qdisc" "$qline"
    if [[ "$qline" == *cake* ]]; then
      [[ "$qline" == *bandwidth* && "$qline" != *'bandwidth unlimited'* ]] && ok "整形已生效（cake bandwidth）" || warn "cake 未设限速（unlimited）= 实际没有整形"
    fi
    qstat=$(grep -m1 'dropped' <<< "$tc_snapshot" || true)
    [[ -n "$qstat" ]] && printf '  %-18s %s\n' "qdisc 丢/超限" "$(sed -n 's/.*(dropped \([0-9]*\), overlimits \([0-9]*\).*/\1 \/ \2/p' <<<"$qstat")"
  fi

  if command -v nstat >/dev/null 2>&1; then
    local out ret lr tmo ofo
    # 注意：脚本顶部 IFS 不含空格，这里必须显式指定按空格拆字段
    IFS=' ' read -r out ret lr tmo ofo < <(nstat -az 2>/dev/null | awk '
      BEGIN{o=r=l=t=f="0"}
      $1=="TcpOutSegs"{o=$2} $1=="TcpRetransSegs"{r=$2} $1=="TcpExtTCPLostRetransmit"{l=$2}
      $1=="TcpExtTCPTimeouts"{t=$2} $1=="TcpExtTCPOFOQueue"{f=$2}
      END{printf "%s %s %s %s %s\n", o, r, l, t, f}') || true
    if [[ "${out:-}" =~ ^[0-9]{1,18}$ && "${ret:-}" =~ ^[0-9]{1,18}$ ]] && (( 10#$out > 0 )); then
      printf '  %-18s %s\n' "整机发送重传(累计)" "$(LC_ALL=C awk -v r="$ret" -v o="$out" 'BEGIN{ printf "%.3f%%  (%s/%s)", r*100/o, r, o }')"
      printf '  %-18s %s\n' "重传又丢/超时" "$lr / $tmo"
      printf '  %-18s %s\n' "乱序入队" "$ofo"
    fi
  fi

  local ccmax cccur
  ccmax=$(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null || true)
  cccur=$(sysctl -n net.netfilter.nf_conntrack_count 2>/dev/null || true)
  if [[ "$ccmax" =~ ^[0-9]+$ && "$cccur" =~ ^[0-9]+$ && "$ccmax" -gt 0 ]]; then
    printf '  %-18s %s\n' "conntrack" "$cccur / $ccmax ($(( cccur * 100 / ccmax ))%)"
    (( cccur * 100 / ccmax > 80 )) && warn "conntrack 已用超 80%：高峰可能丢包或建连失败" || true
  fi

  if command -v ss >/dev/null 2>&1; then
    local tot small socket_snapshot
    socket_snapshot=$(ss -tin state established 2>/dev/null || true)
    # 精确匹配 mss 字段，不把 advmss 当作第二条连接；单次扫描快照。
    IFS=' ' read -r tot small < <(printf '%s\n' "$socket_snapshot" | awk '
      BEGIN{n=0; s=0}
      {for(i=1;i<=NF;i++) if($i ~ /^mss:[0-9]+$/) {
        n++; split($i, a, ":"); if(a[2]+0 < 1200) s++; break
      }} END{printf "%d %d\n", n, s}')
    if (( ${tot:-0} > 0 )); then
      printf '  %-18s %s\n' "MSS<1200 连接" "${small:-0} / $tot"
      (( ${small:-0} > 0 )) && warn "存在对端 MTU/MSS 偏小的连接：同样丢包率下重传次数被成倍放大" || true
    fi
  fi

  if [[ -f "$QDISC_SERVICE_FILE" ]] && command -v systemctl >/dev/null 2>&1 \
     && systemctl is-enabled "$QDISC_SERVICE_NAME" >/dev/null 2>&1; then
    ok "qdisc 持久化单元已启用（$QDISC_SERVICE_NAME）"
  else
    warn "未安装/未启用 qdisc 持久化单元：重启后整形与 qdisc 参数会丢失"
  fi

  scan_sysctl_files
  local napp=${#APPLIED_FILES[@]} norph=${#ORPHAN_FILES[@]}
  printf '  %-18s %s\n' "开机生效文件" "$napp 个（另有 $norph 个不生效）"
  (( norph > 0 )) && warn "有 $norph 个 sysctl 文件不会开机生效，重启后其中的设置会丢失" || true

  if [[ -f "$ADAPT_TIMER_FILE" ]]; then
    local a_rate a_ceil
    a_rate=$(sed -n 's/^CUR_KBIT=\([0-9]*\)$/\1/p' "$ADAPT_STATE_FILE" 2>/dev/null | head -n1 || true)
    a_ceil=$(sed -n 's/^CEIL_KBIT=\([0-9]*\)$/\1/p' "$ADAPT_STATE_FILE" 2>/dev/null | head -n1 || true)
    a_rate=$(norm_uint "${a_rate:-0}")
    a_ceil=$(norm_uint "${a_ceil:-0}")
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active "$ADAPT_TIMER_NAME" >/dev/null 2>&1; then
      printf '  %-18s %s\n' "自适应整形" "运行中：当前 $(( 10#$a_rate / 1000 )) Mbps / 上限 $(( 10#$a_ceil / 1000 )) Mbps"
    else
      warn "自适应整形单元存在但 timer 未运行"
    fi
  fi

  [[ -f "$CONFIG_FILE" ]] && ok "已安装 $CONFIG_FILE" || info "尚未安装本工具配置"
  return 0
}

main() {
  local arg action_hint
  for arg in "$@"; do
    case "$arg" in
      -h|--help) usage; return 0 ;;
      -V|--version) show_version; return 0 ;;
    esac
  done
  action_hint=$(detect_action_token "$@")
  if [[ "$action_hint" == version ]]; then show_version; return 0; fi
  if [[ "$action_hint" == help ]]; then usage; return 0; fi
  if [[ "$action_hint" == switch ]]; then
    load_link_settings || die "switch 需要先完成一次 apply/quick/setup/wizard，以保存链路参数"
    load_tuning_settings
    for arg in "$@"; do
      case "$arg" in --rtt-ms|--rtt-host|--rtt-line) RTT_MS=""; RTT_SOURCE=manual; break ;; esac
    done
  fi
  parse_args "$@"
  if [[ "$ACTION" == auto ]]; then
    ACTION=quick
    ASSUME_YES=1
    NON_INTERACTIVE=1
  fi
  if [[ -z "$ACTION" ]]; then
    if (( UNINSTALL_REMOVE_CLI || UNINSTALL_PURGE )); then
      die "--remove-cli / --purge 需搭配 uninstall 使用（例如：sudo bash tcp-tune.sh uninstall --purge --yes）"
    fi
    if [[ -n "$DIAG_PORT" ]]; then
      die "--test-port 需搭配 diagnose 使用（例如：bash tcp-tune.sh diagnose --test-port 5858）"
    fi
    if (( AUTO_FLAG_SEEN )); then
      ACTION=quick
    fi
  fi
  if [[ -n "$DIAG_PORT" ]]; then
    [[ "$ACTION" == diagnose ]] || die "--test-port 仅用于 diagnose"
  fi
  if (( UNINSTALL_REMOVE_CLI || UNINSTALL_PURGE )); then
    [[ "$ACTION" == uninstall ]] || die "--remove-cli / --purge 仅用于 uninstall"
  fi
  if (( ${#IPERF3_RESULT_FILES[@]} )) && [[ "$ACTION" != iperf3 ]]; then
    die "--iperf3-result 仅用于 iperf3 子命令"
  fi
  if (( DRY_RUN )); then
    case "$ACTION" in preview|apply|switch|quick|setup|install|wizard|uninstall|iperf3) ;; *) die "--dry-run 仅用于方案预览、安装预览或卸载预览" ;; esac
  fi
  resolve_rtt_args
  require_linux
  [[ -n "$MEMORY_MIB" ]] || MEMORY_MIB=$(detect_memory_mib)
  case "$ACTION" in
    quick|setup) quick_setup ;;
    iperf3) iperf3_tune ;;
    install)
      if (( DRY_RUN )) || confirm "安装 / 更新 tcp-tune 命令？（不修改网络）"; then install_cli; else info "已取消"; fi
      ;;
    wizard) wizard ;;
    rtt)
      [[ -z "$RTT_MS" ]] || die "rtt 操作用于测量延迟，请使用 --rtt-line 或 --rtt-host"
      if [[ -n "$RTT_HOST" ]]; then
        measure_rtt "$RTT_HOST" || die "RTT 测试失败；可以更换线路/目标，或在 preview/apply 中使用 --rtt-ms"
      elif is_interactive; then
        choose_rtt || return 0
      else
        die "非交互 RTT 测试需要 --rtt-line mobile|telecom 或 --rtt-host IP或域名"
      fi
      say "$RTT_MS"
      ;;
    preview|apply|switch)
      [[ -n "$LOCAL_MBPS" && -n "$SERVER_MBPS" ]] || die "preview/apply 需要 --mbps N（或同时提供 --local-mbps 和 --server-mbps）；一键优化请使用 auto 或 quick --yes"
      if [[ -n "$RTT_HOST" ]]; then
        measure_rtt "$RTT_HOST" || die "RTT 测试失败；请更换目标或使用 --rtt-ms 手动设置"
      elif [[ -z "$RTT_MS" ]] && is_interactive; then
        choose_rtt || return 0
      fi
      [[ -n "$RTT_MS" ]] || die "preview/apply 需要 RTT 参数（--rtt-ms、--rtt-host 或 --rtt-line）；一键自动测速请使用 auto 或 quick --yes"
      prepare_plan
      preview_config
      if [[ "$ACTION" == apply || "$ACTION" == switch ]]; then
        if (( DRY_RUN )); then info "预览结束，未作修改"
        elif confirm "确认应用？"; then apply_config; else info "已取消"; fi
      fi
      ;;
    status) status ;;
    diagnose) diagnose ;;
    restore) restore_latest ;;
    uninstall) uninstall_config ;;
    "") if is_interactive; then main_menu; else usage; fi ;;
    help|-h|--help) usage ;;
    *) die "未知操作：$ACTION（使用 --help 查看帮助）" ;;
  esac
}

if [[ "${BASH_SOURCE[0]:-$0}" == "$0" ]]; then
  main "$@"
fi
