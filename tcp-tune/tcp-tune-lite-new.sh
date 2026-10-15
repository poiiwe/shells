#!/usr/bin/env bash
# tcp-tune-lite v1.3.0 — BBR + FQ + BDP-based TCP buffer ceilings
# Based on poiiwe/shells tcp-tune_v3.6.2.sh. License: MIT.
# Changes sysctl keys for BBR/FQ/buffers plus high-loss path hardening;
# keeps initial TCP buffers and tcp_mem unchanged.
# v1.3.0 修复（针对高丢包/高延迟代理链路，晚高峰看视频场景）：
#   1. 移除 fq_pie：sch_fq_pie 不支持 TCP pacing，BBR 依赖 fq 提供 pacing，
#      用 fq_pie 会让 BBR 退化为无 pacing 突发发送，丢包加重、单流吞吐下降。
#   2. 新增 6 个 sysctl（mtu_probing/no_metrics_save/slow_start_after_idle/
#      netdev_max_backlog/notsent_lowat/ecn），防 PMTUD 黑洞卡死、
#      新连接完整慢启动、突发视频流空闲后不掉速重爬。
#   3. RTT 提示改用实际代理路径延迟：运营商 ICMP 节点通常低估 50-150ms，
#      BDP 低估会导致缓冲偏小、单线程速度被接收窗口卡住。
# v1.3.1 新增（面向单线程带宽利用率与爬升速度）：
#   4. 自动开启出口网卡 GRO/TSO/GSO 卸载：VPS 模板常默认关 GRO，
#      关闭时单流常被单核软中断压在 300-600 Mbps，开启后可提升 50%-200%。
#   5. 默认路由追加 initcwnd/initrwnd 30：初始拥塞窗口 10 段→30 段，
#      高 BDP 链路爬升期缩短约 2 个 RTT（300ms RTT 约省 0.6s），改善起播。
#   6. 新增 --fast-start：tcp_rmem/tcp_wmem 中间值提到 1 MiB，
#      减少 autotuning 爬坡 RTT 数；仅连接数少的客户端/落地机使用。
#   4/5 均纳入开机恢复服务与 restore/uninstall 回滚。
# v1.3.2 新增（RTT 测量与冗余策略）：
#   7. 缓冲计算用 RTT = 平均 + 2×抖动 再取整：ICMP 测的是空闲 RTT，
#      晚高峰队列积压会膨胀 50-200ms，用抖动预留余量防止 BDP 低估。
#   8. ping 改为 10 次、间隔 0.2s：抖动估计需要更大样本，总耗时不变。
#   9. 新增 --rtt-tcp 地址:端口：TCP 握手测 RTT，最接近代理真实路径，
#      且不受 ICMP 降优先级/不回应影响。
#  10. STATE 记录测量时间与方式；status 显示，switch/apply 复用超过
#      7 天的 RTT 时提示重测，避免陈旧数据被静默沿用。
#  11. 缓冲被内存上限截断时显示实际倍率（×BDP），低于 2× 明确告警。
# v1.3.3 新增（旧版清理）：
#  12. purge 操作：扫描旧版 tcp-tune 全系列残留（systemd 单元、sysctl.d
#      配置、运行脚本、状态目录、cron、sysctl.conf 同类参数），先全量备份
#      并生成 restore.sh，再逐项清理（运行中的单元先 disable --now），
#      逐项容错、幂等可重试、可安全中断，结束后重新扫描验证并输出日志。
# v1.3.4 新增（交互模式）：
#  13. shell 操作：REPL 交互终端。read -e 提供行编辑与光标移动，
#      上下方向键翻历史（历史持久化到 STATE 目录或 HOME），
#      complete -D 提供命令与参数的 Tab 补全；help/exit/clear/history
#      内置命令；空输入忽略、超长命令拒绝、Ctrl-C 取消当前行、
#      Ctrl-D 退出；命令在子 shell 中执行，失败不会中断会话。
# v1.3.5 修复：
#  14. initcwnd：默认路由无 dev 字段（onlink 网关，常见于网关不在子网内
#      的 KVM/独服）时 ip route change 被拒绝；改为补 dev + replace。
#  15. sysctl_files 按真实路径去重：/usr/lib 与 /lib 互为符号链接时
#      同名参数提示不再重复打印。
set -Eeuo pipefail

VERSION=1.3.5
CONFIG=/etc/sysctl.d/99-tcp-tune-lite.conf
RUNTIME=/usr/local/libexec/tcp-tune-lite-qdisc
UNIT=/etc/systemd/system/tcp-tune-lite-qdisc.service
SERVICE=tcp-tune-lite-qdisc.service
STATE=/var/lib/tcp-tune-lite/settings.conf
BACKUPS=/var/backups/tcp-tune-lite
LOCK=/run/lock/tcp-tune-lite.lock
SYS_NET=/sys/class/net
KEYS=(net.ipv4.tcp_congestion_control net.core.default_qdisc
      net.core.rmem_max net.core.wmem_max net.ipv4.tcp_rmem net.ipv4.tcp_wmem
      net.ipv4.tcp_mtu_probing net.ipv4.tcp_no_metrics_save
      net.ipv4.tcp_slow_start_after_idle net.core.netdev_max_backlog
      net.ipv4.tcp_notsent_lowat net.ipv4.tcp_ecn)
ACTION=menu QDISC=fq IFACE=auto LOCAL_MBPS= SERVER_MBPS= RTT_MS= MEMORY_MIB=
BUFFER_PROFILE=aggressive DIAG_PORT= SAMPLE_SECONDS=10 DIAG_OPTIONS=0 FAST_START=0
RTT_HOST= RTT_LINE= RTT_SOURCE=manual RTT_EXPLICIT=0
RTT_TCP= RTT_EPOCH= RTT_KIND=
RTT_MOBILE_HOST=120.222.50.77 RTT_TELECOM_HOST=60.235.1.202
RTT_AVG_MS= RTT_JITTER_MS= RTT_RECEIVED= RTT_LOSS_PCT=
YES=0 DRY_RUN=0 ACTIVE=0 SNAPSHOT=

say() { printf '%s\n' "$*"; }
fail() {
  say "错误：$*" >&2
  if ((ACTIVE)); then rollback 1; fi
  exit 1
}
usage() {
  cat <<'EOF'
tcp-tune-lite — BBR + FQ + TCP 缓冲上限 + 高丢包链路加固

sudo bash tcp-tune-lite.sh                  # 完整菜单
bash tcp-tune-lite.sh preview --mbps 500 --rtt-ms 260
sudo bash tcp-tune-lite.sh apply --mbps 500 --rtt-ms 260 --qdisc fq
sudo bash tcp-tune-lite.sh apply --mbps 1000 --rtt-line 电信 --yes
sudo bash tcp-tune-lite.sh switch --buffer-profile 激进 --yes
bash tcp-tune-lite.sh status
bash tcp-tune-lite.sh rtt --rtt-line 移动
bash tcp-tune-lite.sh diagnose --test-port 5858 --sample-seconds 10
sudo bash tcp-tune-lite.sh switch --buffer-profile 均衡  # 对照均衡缓冲策略
sudo bash tcp-tune-lite.sh restore          # 撤销最近一次应用
sudo bash tcp-tune-lite.sh uninstall        # 恢复首次应用前的设置
sudo bash tcp-tune-lite.sh purge            # 检测、备份并清理旧版配置与残留 service
sudo bash tcp-tune-lite.sh shell            # 交互模式：历史/补全/行编辑/help/exit

--mbps N            本地/服务器带宽都设为 N Mbps
--local-mbps N      本地带宽；与 --server-mbps 配合，取两者较小值
--server-mbps N     服务器带宽
--rtt-ms N          手动设置实际业务路径 RTT；跳过 ping
--rtt-line LINE     移动 | 电信；自动 ping 5 次
--rtt-host HOST     自定义 IP/域名；与 --rtt-ms / --rtt-line / --rtt-tcp 四选一
--rtt-tcp HOST:PORT 对代理服务器端口做 TCP 握手测 RTT，最接近真实路径；
                    不受 ICMP 降优先级/不回应影响，代理场景优先推荐
--qdisc fq          仅支持 fq：BBR 依赖 fq 提供 pacing；fq_pie 不支持 pacing，
                    会让 BBR 退化为突发发送，丢包链路上单流吞吐反而下降
--interface NAME   默认检测出口网卡
（应用时自动执行：开启出口网卡 GRO/TSO/GSO 卸载；默认路由追加
 initcwnd/initrwnd 30 以加快慢启动爬升；均纳入开机恢复与回滚）
--memory-mib N     缓冲预算内存；默认 MemTotal，不能超过实际内存
--buffer-profile P 激进（默认）| 均衡
--fast-start       初始 TCP 缓冲提到 1 MiB，加快带宽爬升（起播/换源更快）；
                   仅连接数少的客户端或落地机使用，高并发服务器勿用
--test-port N      diagnose 专用：只看本机源/目标端口 N
--sample-seconds N diagnose 专用：采样 1–60 秒，默认 10
--yes              跳过应用/恢复确认
--dry-run          只预览，不修改任何配置
--version          显示版本
--help             显示帮助

BDP = min(本地,服务器) × RTT × 125 字节。
激进：6×BDP，上限为预算内存的 1/8，且不超过 256 MiB。
均衡：4×BDP，上限为预算内存的 1/16，且不超过 256 MiB。
向上取整到 MiB，通常至少 1 MiB；初始缓冲保持原值。
这是上限，不是预分配内存，也不是保证达到的接收窗口或速度。
扩大上限主要消除缓冲瓶颈，不改变 BBR 发送增益，也不保证重传降低。
diagnose 只读本机发送统计，不自动限速或改参数；可配合 restore 对照。
已有上限可能被调低；将按该规则统一设置，并保留原值备份。
带宽请填可信链路容量，不要把当前低单流速度当作容量上限。
交互回车采用默认值：首次 1000 Mbps、移动 RTT、激进、FQ、自动出口。
RTT 测试：移动 120.222.50.77 / 电信 60.235.1.202；10 次 ping。
缓冲计算用 平均 + 2×抖动 向上取整到 10 ms，为晚高峰 RTT 膨胀预留余量。
测试目标用于估计 RTT，不会切换出口线路；最好使用实际客户端地址。
重要：代理/翻墙场景请用 --rtt-ms 填实际代理路径延迟（客户端实测），
运营商 ICMP 节点通常比代理路径低 50-150ms；RTT 低估会算小 BDP，
缓冲不足会直接卡住单线程速度。RTT 宁可偏大，不要偏小。
ICMP 无响应时可换目标或手动输入；不会静默使用猜测值。
switch 未指定 RTT 时复用已保存结果，不重复 ping。
如果旧版 tcp-tune 仍在管理配置，请先用旧版 uninstall 完成迁移。
应用后请新建连接；旧监听 socket 仍用旧算法时需重启相应服务。
EOF
}
uint() {
  local value=$1 maximum=$2
  [[ "$value" =~ ^[0-9]{1,9}$ ]] || return 1
  value=$((10#$value))
  ((value > 0 && value <= maximum)) || return 1
  printf '%s' "$value"
}
normalize_buffer_profile() {
  case "$1" in
    激进|1|aggressive) printf '%s' aggressive ;;
    均衡|2|balanced) printf '%s' balanced ;;
    *) return 1 ;;
  esac
}
buffer_profile_label() {
  case "$1" in
    激进|1|aggressive) printf '%s' 激进 ;;
    均衡|2|balanced) printf '%s' 均衡 ;;
    *) printf '%s' 未知 ;;
  esac
}
load_settings() {
  [[ -r "$STATE" ]] || return 1
  local key value
  while IFS='=' read -r key value; do
    case "$key" in
      LOCAL_MBPS|SERVER_MBPS|RTT_MS|QDISC|IFACE|BUFFER_PROFILE|RTT_HOST|RTT_LINE|RTT_EPOCH|RTT_KIND) printf -v "$key" '%s' "$value" ;;
    esac
  done < "$STATE"
  RTT_SOURCE=saved
  # v1.3 移除 fq_pie（不支持 BBR pacing）；旧存档自动迁移为 fq 并提示
  if [[ "$QDISC" == fq_pie ]]; then
    QDISC=fq
    say "提示：v$VERSION 起不再支持 fq_pie（与 BBR pacing 冲突），已自动改用 fq。" >&2
  fi
  # v1.3.2：TCP 方式测得的目标（地址:端口）还原到 RTT_TCP，避免被当作 ICMP 目标
  if [[ "$RTT_KIND" == tcp && -n "$RTT_HOST" ]]; then
    RTT_TCP=$RTT_HOST; RTT_HOST=
  fi
}
parse() {
  local rtt_option=
  RTT_EXPLICIT=0
  if (($#)) && [[ "$1" != --* ]]; then ACTION=$1; shift; fi
  if [[ "$ACTION" == switch ]]; then load_settings || fail "请先 apply，再使用 switch"; fi
  while (($#)); do
    case "$1" in
      --help|-h) usage; exit 0 ;;
      --version|-V) say "tcp-tune-lite v$VERSION"; exit 0 ;;
      --yes|-y) YES=1; shift ;;
      --dry-run) DRY_RUN=1; shift ;;
      --fast-start) FAST_START=1; shift ;;
      --mbps|--local-mbps|--server-mbps|--rtt-ms|--rtt-host|--rtt-line|--rtt-tcp|--qdisc|--interface|--memory-mib|--buffer-profile|--test-port|--sample-seconds)
        (($# >= 2)) || fail "$1 缺少参数"
        case "$1" in --rtt-ms|--rtt-host|--rtt-line|--rtt-tcp)
          [[ -z "$rtt_option" || "$rtt_option" == "$1" ]] || fail "--rtt-ms / --rtt-host / --rtt-line / --rtt-tcp 只能选择一个"
          rtt_option=$1
          RTT_EXPLICIT=1; RTT_MS=; RTT_HOST=; RTT_LINE=; RTT_TCP=; RTT_SOURCE=manual ;;
        esac
        case "$1" in
          --mbps) LOCAL_MBPS=$2; SERVER_MBPS=$2 ;;
          --local-mbps) LOCAL_MBPS=$2 ;;
          --server-mbps) SERVER_MBPS=$2 ;;
          --rtt-ms) RTT_MS=$2 ;;
          --rtt-host) RTT_HOST=$2 ;;
          --rtt-line) RTT_LINE=$2 ;;
          --rtt-tcp) RTT_TCP=$2 ;;
          --qdisc) QDISC=$2 ;;
          --interface) IFACE=$2 ;;
          --memory-mib) MEMORY_MIB=$2 ;;
          --buffer-profile) BUFFER_PROFILE=$2 ;;
          --test-port) DIAG_PORT=$(uint "$2" 65535) || fail "端口必须是 1–65535 的整数"; DIAG_OPTIONS=1 ;;
          --sample-seconds) SAMPLE_SECONDS=$(uint "$2" 60) || fail "采样时间必须是 1–60 的整数"; DIAG_OPTIONS=1 ;;
        esac
        shift 2 ;;
      *) fail "未知参数：$1" ;;
    esac
  done
  case "$ACTION" in menu|preview|apply|switch|status|rtt|diagnose|restore|uninstall|purge|shell) ;; *) fail "未知操作：$ACTION" ;; esac
  if ((RTT_EXPLICIT)); then
    case "$ACTION" in menu|preview|apply|switch|rtt) ;; *) fail "RTT 参数只适用于 menu/preview/apply/switch/rtt" ;; esac
  fi
  if ((FAST_START)); then
    case "$ACTION" in menu|preview|apply|switch) ;; *) fail "--fast-start 只适用于 menu/preview/apply/switch" ;; esac
  fi
  case "$RTT_LINE" in
    "") ;;
    移动|mobile) RTT_LINE=mobile; RTT_HOST=$RTT_MOBILE_HOST ;;
    电信|telecom) RTT_LINE=telecom; RTT_HOST=$RTT_TELECOM_HOST ;;
    *) fail "--rtt-line 只支持移动或电信" ;;
  esac
  [[ "$ACTION" != rtt || -z "$RTT_MS" ]] || fail "rtt 操作用于测量，请使用 --rtt-line 或 --rtt-host"
  if ((DIAG_OPTIONS)) && [[ "$ACTION" != diagnose ]]; then
    fail "--test-port / --sample-seconds 仅用于 diagnose"
  fi
  if ((DRY_RUN)); then
    case "$ACTION" in preview|apply|switch) ;; *) fail "--dry-run 只适用于 preview/apply/switch" ;; esac
  fi
}
detect_interface() {
  if [[ "$IFACE" == auto ]]; then
    IFACE=$(ip -4 route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}')
    if [[ -z "$IFACE" ]]; then
      IFACE=$(ip -6 route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}')
    fi
  fi
  [[ "$IFACE" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.:@-]*$ && -d "$SYS_NET/$IFACE" ]] || fail "出口网卡无效，请指定 --interface"
}
prepare() {
  [[ "$(uname -s)" == Linux ]] || fail "仅支持 Linux"
  LOCAL_MBPS=$(uint "$LOCAL_MBPS" 100000) || fail "本地带宽必须是 1–100000 的整数"
  SERVER_MBPS=$(uint "$SERVER_MBPS" 100000) || fail "服务器带宽必须是 1–100000 的整数"
  RTT_MS=$(uint "$RTT_MS" 10000) || fail "RTT 必须是 1–10000 的整数毫秒"
  # v1.3 起仅支持 fq：fq_pie 无 TCP pacing 支持，会破坏 BBR 发送节奏
  [[ "$QDISC" == fq ]] || fail "队列只支持 fq（fq_pie 与 BBR pacing 冲突，v$VERSION 已移除）"
  BUFFER_PROFILE=$(normalize_buffer_profile "$BUFFER_PROFILE") || fail "缓冲策略只支持激进或均衡（也可输入 1 或 2）"
  local actual
  actual=$(awk '/^MemTotal:/ {print int($2/1024)}' /proc/meminfo)
  MEMORY_MIB=$(uint "${MEMORY_MIB:-$actual}" 1048576) || fail "内存预算无效"
  ((MEMORY_MIB >= 64 && MEMORY_MIB <= actual)) || fail "内存预算须至少 64 MiB，且不能大于实际内存"
  read -r RMIN RDEFAULT _ <<< "$(sysctl -n net.ipv4.tcp_rmem)"
  read -r WMIN WDEFAULT _ <<< "$(sysctl -n net.ipv4.tcp_wmem)"
  if ((FAST_START)); then
    # 加快带宽爬升：初始缓冲提到 1 MiB，autotuning 少爬 1-2 个 RTT。
    # 代价是每个连接预分配内存变大，高并发服务器不要开（见 usage）。
    RDEFAULT=1048576; WDEFAULT=1048576
  fi
  local value
  for value in "$RMIN" "$RDEFAULT" "$WMIN" "$WDEFAULT"; do
    [[ "$value" =~ ^[0-9]+$ ]] || fail "无法读取 TCP 初始缓冲"
  done
  calculate
  detect_interface
}
calculate() {
  BOTTLENECK=$LOCAL_MBPS
  ((SERVER_MBPS >= BOTTLENECK)) || BOTTLENECK=$SERVER_MBPS
  BDP=$((BOTTLENECK * RTT_MS * 125))
  if [[ "$BUFFER_PROFILE" == aggressive ]]; then BDP_MULT=6; MEMORY_DIV=8
  else BDP_MULT=4; MEMORY_DIV=16; fi
  TARGET=$((BDP * BDP_MULT))
  CAP=$((MEMORY_MIB * 1048576 / MEMORY_DIV))
  ((CAP <= 268435456)) || CAP=268435456
  BUFFER=$(((TARGET + 1048575) / 1048576 * 1048576))
  ((BUFFER >= 1048576)) || BUFFER=1048576
  ((BUFFER <= CAP)) || BUFFER=$CAP
  # Never create a max smaller than a retained minimum/default.
  local initial
  for initial in "$RMIN" "$RDEFAULT" "$WMIN" "$WDEFAULT"; do
    ((initial <= CAP)) || fail "现有初始缓冲超过预算上限，请先检查旧配置"
    ((BUFFER >= initial)) || BUFFER=$initial
  done
}
emit_config() {
  printf '# tcp-tune-lite v%s; %s Mbps; RTT %s ms; BDP %s 字节; 缓冲策略=%s\n' "$VERSION" "$BOTTLENECK" "$RTT_MS" "$BDP" "$(buffer_profile_label "$BUFFER_PROFILE")"
  printf 'net.ipv4.tcp_congestion_control = bbr\nnet.core.default_qdisc = %s\n' "$QDISC"
  printf 'net.core.rmem_max = %s\nnet.core.wmem_max = %s\n' "$BUFFER" "$BUFFER"
  printf 'net.ipv4.tcp_rmem = %s %s %s\n' "$RMIN" "$RDEFAULT" "$BUFFER"
  printf 'net.ipv4.tcp_wmem = %s %s %s\n' "$WMIN" "$WDEFAULT" "$BUFFER"
  # 以下为 v1.3 新增：高丢包/高延迟链路加固
  # PMTUD 黑洞探测：代理隧道常见 MTU 黑洞，防止连接卡死骤降
  printf 'net.ipv4.tcp_mtu_probing = 1\n'
  # 不为新连接复用旧连接的拥塞度量（ssthresh 等），链路质量波动大时
  # 每条新连接都能完整慢启动，起速更稳
  printf 'net.ipv4.tcp_no_metrics_save = 1\n'
  # 视频流为突发式传输；空闲后不重置拥塞窗口，避免码率切换时反复掉速重爬
  printf 'net.ipv4.tcp_slow_start_after_idle = 0\n'
  # 默认 1000 偏小，G 口高并发下 softirq 丢包会引发重传跌速
  printf 'net.core.netdev_max_backlog = 16384\n'
  # 限制未发送积压数据，降低 bufferbloat，延迟更平滑
  printf 'net.ipv4.tcp_notsent_lowat = 16384\n'
  # ECN：中间设备支持时减少丢包重传；不支持则自动无效，无副作用
  printf 'net.ipv4.tcp_ecn = 1\n'
}
preview() {
  say "BBR + $QDISC；不整形；网卡 $IFACE"
  say "瓶颈 $BOTTLENECK Mbps / RTT $RTT_MS ms / 内存预算 $MEMORY_MIB MiB / 缓冲策略 $(buffer_profile_label "$BUFFER_PROFILE")"
  if [[ "$RTT_SOURCE" == ping ]]; then
    say "RTT 来源：${RTT_HOST}；平均 ${RTT_AVG_MS} ms；成功 ${RTT_RECEIVED}/10"
  elif [[ "$RTT_SOURCE" == tcp ]]; then
    say "RTT 来源：TCP 握手 ${RTT_HOST}；平均 ${RTT_AVG_MS} ms；成功 ${RTT_RECEIVED}/10"
  elif [[ "$RTT_SOURCE" == saved ]]; then say "RTT 来源：复用已保存结果 $RTT_MS ms"
  else say "RTT 来源：手动输入"; fi
  awk -v b="$BDP" -v t="$TARGET" -v c="$CAP" -v n="$BUFFER" -v m="$BDP_MULT" \
    'BEGIN {printf "BDP %.2f MiB；%s×BDP %.2f MiB；预算上限 %.2f MiB；最终缓冲 %.2f MiB\n",b/1048576,m,t/1048576,c/1048576,n/1048576}'
  # v1.3.2：截断时展示实际倍率；低于 2×BDP 时 BBR 稳态无法跑满，明确告警
  if ((TARGET > CAP)); then
    awk -v buf="$BUFFER" -v bdp="$BDP" -v m="$BDP_MULT" \
      'BEGIN {printf "提示：缓冲受内存预算限制，实际约 %.1f×BDP（目标 %d×）。\n",buf/bdp,m}'
    if awk -v buf="$BUFFER" -v bdp="$BDP" 'BEGIN {exit !(buf/bdp < 2)}'; then
      say "警告：实际倍率低于 2×BDP，BBR 稳态无法跑满；请提高 --memory-mib，或核对带宽/RTT 输入是否过大。"
    else
      say "不保证满足目标吞吐。"
    fi
  fi
  ((FAST_START == 0)) || say "fast-start 已启用：初始缓冲 1 MiB，加快爬升；高并发服务器请勿使用。"
  emit_config
}
confirm() {
  ((YES)) && return 0
  [[ -t 0 ]] || fail "非交互执行需加 --yes"
  local answer
  read -r -p "$1 [是/否，默认是]：" answer || return 1
  [[ -z "$answer" || "$answer" == 是 || "$answer" == y || "$answer" == Y ]]
}
require_root() { ((EUID == 0)) || fail "应用/恢复需要 root，请使用 sudo"; }
systemd_ok() { command -v systemctl >/dev/null && [[ -d /run/systemd/system ]]; }
lock_mutations() {
  install -d -m 0755 "$(dirname "$LOCK")"
  exec 9>"$LOCK"
  flock -x 9
}
sysctl_files() {
  local file resolved
  # v1.3.5：/usr/lib 与 /lib 常互为符号链接，按真实路径去重，避免提示重复
  local -A seen=()
  for file in /etc/sysctl.conf /etc/sysctl.d/*.conf /run/sysctl.d/*.conf \
              /usr/local/lib/sysctl.d/*.conf /usr/lib/sysctl.d/*.conf /lib/sysctl.d/*.conf; do
    [[ -f "$file" ]] || continue
    resolved=$(readlink -f "$file")
    [[ ! -v "seen[$resolved]" ]] || continue
    seen[$resolved]=1
    printf '%s\n' "$file"
  done
}
check_conflicts() {
  local file hits name own LC_ALL=C
  own=$(basename "$CONFIG")
  while IFS= read -r file; do
    [[ "$(readlink -f "$file")" != "$(readlink -f "$CONFIG")" ]] || continue
    hits=$(awk -F= '
      /^[[:space:]]*[#;]/ {next}
      NF>=2 {k=$1; gsub(/[[:space:]]/,"",k); sub(/^-/,"",k); gsub(/\//,".",k)
      if(k ~ /^(net\.ipv4\.tcp_congestion_control|net\.core\.(default_qdisc|rmem_max|wmem_max|netdev_max_backlog)|net\.ipv4\.tcp_([rw]mem|mtu_probing|no_metrics_save|slow_start_after_idle|notsent_lowat|ecn))$/) print k}' "$file")
    [[ -n "$hits" ]] || continue
    name=$(basename "$file")
    # sysctl.d loads filenames lexicographically; /etc masks same-name vendor files.
    # /etc/sysctl.conf can be applied last by procps, so keep that case conservative.
    if [[ "$file" == /etc/sysctl.conf || "$name" > "$own" ]]; then
      fail "$file 包含后置调优参数，请先用原工具卸载或手动整理；lite 不删除其他配置"
    fi
    say "提示：$file 的同名参数将由 lite 配置覆盖。" >&2
  done < <(sysctl_files)
  local legacy
  for legacy in tcp-tune-qdisc.service tcp-tune-runtime.service tcp-tune-adapt.timer; do
    if [[ -e "/etc/systemd/system/$legacy" ]] || { systemd_ok && { systemctl is-enabled "$legacy" >/dev/null 2>&1 || systemctl is-active "$legacy" >/dev/null 2>&1; }; }; then
      fail "发现旧版 $legacy，请先执行 purge 操作清理（sudo bash tcp-tune-lite.sh purge）"
    fi
  done
  for file in net.ipv4.tcp_moderate_rcvbuf net.ipv4.tcp_window_scaling; do
    [[ "$(sysctl -n "$file")" == 1 ]] || fail "$file 未开启，请先检查旧配置；lite 不接管这个参数"
  done
}
# Fresh nonzero handles avoid deleting handle 0 and retain no old queue options.
fresh_qdisc_handle() {
  local iface=$1 listing handle candidate major
  local -A used=()
  listing=$(tc qdisc show dev "$iface") || return 1
  while read -r handle; do
    [[ "$handle" =~ ^[0-9a-fA-F]{1,4}:$ ]] || return 1
    major=$((16#${handle%:})); used["$major"]=1
  done < <(awk '$1=="qdisc" {print $3}' <<< "$listing")
  for ((candidate=32768; candidate<65535; candidate++)); do
    if [[ ! -v "used[$candidate]" ]]; then printf -v QUEUE_HANDLE '%x:' "$candidate"; return 0; fi
  done
  return 1
}
# Keep mq topology instead of serializing all TX queues.
set_queues() {
  local listing kind handle parent root_kind root_handle target
  listing=$(tc qdisc show dev "$IFACE") || return 1
  root_kind=$(awk '$4=="root" {print $2; exit}' <<< "$listing")
  root_handle=$(awk '$4=="root" {print $3; exit}' <<< "$listing")
  [[ -n "$root_kind" ]] || { printf '%s\n' "无法识别出口根队列" >&2; return 1; }
  local targets=() args=("$QDISC")
  if [[ "$root_kind" == mq ]]; then
    if [[ "$root_handle" == 0: ]]; then
      fresh_qdisc_handle "$IFACE" || return 1
      tc qdisc replace dev "$IFACE" root handle "$QUEUE_HANDLE" mq || return 1
      listing=$(tc qdisc show dev "$IFACE") || return 1
    fi
    while read -r _ kind handle target parent _; do
      if [[ "$target" == parent && "$kind" != ingress && "$kind" != clsact ]]; then
        [[ "$parent" =~ ^[a-fA-F0-9]*:[a-fA-F0-9]+$ ]] || return 1
        targets+=("$parent")
      fi
    done <<< "$listing"
    ((${#targets[@]})) || return 1
  else
    targets=(root)
  fi
  # Explicitly clear FQ's old per-flow maxrate; UINT32_MAX bytes/sec is unlimited.
  [[ "$QDISC" != fq ]] || args+=(pacing maxrate 34359738360bit)
  for target in "${targets[@]}"; do
    fresh_qdisc_handle "$IFACE" || return 1
    if [[ "$target" == root ]]; then
      tc qdisc replace dev "$IFACE" root handle "$QUEUE_HANDLE" "${args[@]}" || return 1
    else
      tc qdisc replace dev "$IFACE" parent "$target" handle "$QUEUE_HANDLE" "${args[@]}" || return 1
    fi
  done
}
# v1.3.1 新增：开启出口网卡 GRO/TSO/GSO 卸载。
# VPS 模板常默认关 GRO；关闭时单流被单核软中断压制，是单线程速度的最大瓶颈之一。
# 只拨动"可开关且当前为 off"的项；[fixed] 或缺失 ethtool 时跳过，永不失败返回。
# 本函数同时被主脚本与开机恢复服务调用，只用 printf，不用 say。
OFFLOAD_MAP=(generic-receive-offload:gro tcp-segmentation-offload:tso generic-segmentation-offload:gso)
set_offloads() {
  command -v ethtool >/dev/null || { printf '%s\n' "提示：缺少 ethtool，跳过网卡卸载开启" >&2; return 0; }
  local pair feature state changed=
  for pair in "${OFFLOAD_MAP[@]}"; do
    feature=${pair##*:}
    # 仅在明确为 off（非 [fixed]）时输出 off，避免状态串带尾空格误判
    state=$(ethtool -k "$IFACE" 2>/dev/null | awk -v n="${pair%%:*}:" '$1==n {if($2=="off" && $0 !~ /\[fixed\]/) print "off"; exit}')
    if [[ "$state" == off ]]; then
      ethtool -K "$IFACE" "$feature" on 2>/dev/null && changed=1 \
        || printf '提示：%s 开启失败（可能为虚拟网卡限制）\n' "$feature" >&2
    fi
  done
  [[ -z "$changed" ]] || printf '%s\n' "已开启 $IFACE 的 GRO/TSO/GSO 卸载。"
  return 0
}
# v1.3.1 新增：默认路由追加 initcwnd/initrwnd 30。
# 初始拥塞窗口 10 段→30 段，高 BDP 链路爬升期缩短约 2 个 RTT，改善起播/换源。
# 已含 initcwnd 的路由不重复修改；永不失败返回。
set_initcwnd() {
  local line
  while IFS= read -r line; do
    [[ -n "$line" && "$line" != *initcwnd* ]] || continue
    # onlink 网关的路由可能无 dev 字段（网关不在子网内的机型），
    # 缺 dev 时补上；用 replace 比 change 更宽容（change 对无 dev 路由会拒绝）
    [[ "$line" == *" dev "* ]] || line="$line dev $IFACE"
    # $line 需要按字段展开，不能加引号
    ip route replace $line initcwnd 30 initrwnd 30 2>/dev/null \
      || printf '提示：initcwnd 设置失败：%s\n' "$line" >&2
  done < <(ip -4 route show default dev "$IFACE")
  return 0
}
qdisc_options() {
  local kind=$1 tail=$2 token value count i
  local words=()
  read -r -a words <<< "$tail"
  REPLAY_ARGS=("$kind")
  while ((${#words[@]})); do
    token=${words[0]}; words=("${words[@]:1}")
    case "$token" in
      refcnt) ((${#words[@]})) || return 1; words=("${words[@]:1}") ;;
      bands)
        [[ "$kind" == fq && ${words[0]:-} == 3 && ${words[1]:-} == priomap ]] || return 1
        ((${#words[@]} >= 18)) || return 1
        REPLAY_ARGS+=(bands 3 priomap)
        for ((i=2;i<18;i++)); do
          [[ "${words[$i]}" =~ ^[0-2]$ ]] || return 1
          REPLAY_ARGS+=("${words[$i]}")
        done
        words=("${words[@]:18}") ;;
      weights)
        [[ "$kind" == fq ]] && ((${#words[@]} >= 3)) || return 1
        REPLAY_ARGS+=(weights)
        for ((i=0;i<3;i++)); do
          [[ "${words[$i]}" =~ ^[0-9]{1,10}$ ]] || return 1
          REPLAY_ARGS+=("${words[$i]}")
        done
        words=("${words[@]:3}") ;;
      limit|flow_limit|buckets|orphan_mask|quantum|initial_quantum|low_rate_threshold|refill_delay|timer_slack|maxrate|horizon|offload_horizon|ce_threshold|flows|target|interval|memory_limit|drop_batch|tupdate|alpha|beta|ecn_prob)
        ((${#words[@]})) || return 1
        value=${words[0]}; words=("${words[@]:1}")
        [[ "$value" =~ ^[a-zA-Z0-9.,/%:-]+$ ]] || return 1
        case "$token" in
          limit|flow_limit) value=${value%p}; [[ "$value" =~ ^[0-9]+$ ]] || return 1 ;;
          quantum|initial_quantum) value=${value%b}; [[ "$value" =~ ^[0-9]+$ ]] || return 1 ;;
        esac
        REPLAY_ARGS+=("$token" "$value") ;;
      pacing|nopacing|horizon_drop|horizon_cap|ecn|noecn|bytemode|nobytemode|dq_rate_estimator|no_dq_rate_estimator) REPLAY_ARGS+=("$token") ;;
      *) return 1 ;;
    esac
  done
}
snapshot_qdisc() {
  local directory=$1 line kind handle placement tail location classes filters
  tc qdisc show dev "$IFACE" > "$directory/qdisc.txt"
  classes=$(tc class show dev "$IFACE")
  filters=$(tc filter show dev "$IFACE")
  [[ -z "$filters" && -z "$(awk '$2!="mq" {print}' <<< "$classes")" ]] || fail "现有出口含自定义 class/filter，lite 不接管"
  write_qdisc_replay "$directory"
}
write_qdisc_replay() {
  local directory=$1 line kind handle placement tail location
  {
    printf '#!/bin/bash\nset -euo pipefail\n'
    declare -f fresh_qdisc_handle
  } > "$directory/qdisc.restore"
  local roots=0
  while IFS= read -r line; do
    read -r _ kind handle placement tail <<< "$line"
    [[ "$kind" != ingress && "$kind" != clsact ]] || continue
    location=root
    if [[ "$placement" == parent ]]; then read -r location tail <<< "$tail"
    elif [[ "$placement" == root ]]; then roots=$((roots+1))
    else fail "无法回放现有队列：$line"; fi
    case "$kind" in
      noqueue)
        [[ "$location" == root ]] || fail "不支持 noqueue 子队列"
        printf 'h=$(tc qdisc show dev %q | awk '\''$4=="root" {print $3; exit}'\'')\n' "$IFACE" >> "$directory/qdisc.restore"
        printf 'if [[ "$h" != 0: ]]; then tc qdisc del dev %q root; fi\n' "$IFACE" >> "$directory/qdisc.restore"
        continue ;;
      mq|pfifo_fast) REPLAY_ARGS=("$kind") ;;
      fq|fq_pie|fq_codel) qdisc_options "$kind" "$tail" || fail "无法完整恢复现有队列参数：$line" ;;
      *) fail "lite 不接管 $kind 队列，请先用原管理工具恢复普通队列" ;;
    esac
    printf 'fresh_qdisc_handle %q\n' "$IFACE" >> "$directory/qdisc.restore"
    if [[ "$location" == root ]]; then
      printf 'RESTORE_ROOT_HANDLE=$QUEUE_HANDLE\ntc qdisc replace dev %q root handle "$QUEUE_HANDLE" ' "$IFACE" >> "$directory/qdisc.restore"
    else
      [[ "$location" =~ ^[a-fA-F0-9]*:[a-fA-F0-9]+$ ]] || fail "无法验证原子队列标识"
      printf 'tc qdisc replace dev %q parent "${RESTORE_ROOT_HANDLE}%s" handle "$QUEUE_HANDLE" ' "$IFACE" "${location#*:}" >> "$directory/qdisc.restore"
    fi
    printf '%q ' "${REPLAY_ARGS[@]}" >> "$directory/qdisc.restore"
    printf '\n' >> "$directory/qdisc.restore"
  done < <(awk '$4=="root" {print; next} {other=other $0 "\n"} END {printf "%s",other}' "$directory/qdisc.txt")
  ((roots == 1)) || fail "无法识别唯一根队列"
}
managed_files() { printf '%s\n' "$CONFIG" "$RUNTIME" "$UNIT" "$STATE" "$BACKUPS/latest" "$BACKUPS/baseline"; }
capture() {
  install -d -m 0700 "$BACKUPS"
  SNAPSHOT=$(mktemp -d "$BACKUPS/$(date +%Y%m%d-%H%M%S).XXXXXX")
  local file key value
  managed_files > "$SNAPSHOT/files.list"
  while IFS= read -r file; do
    if [[ -e "$file" || -L "$file" ]]; then
      install -d -m 0700 "$(dirname "$SNAPSHOT$file")"
      cp -a -- "$file" "$SNAPSHOT$file"
    fi
  done < "$SNAPSHOT/files.list"
  for key in "${KEYS[@]}"; do
    value=$(sysctl -n "$key") || fail "无法备份 $key"
    [[ -n "$value" ]] || fail "无法备份 $key"
    printf '%s = %s\n' "$key" "$value"
  done > "$SNAPSHOT/sysctl.live"
  if systemd_ok; then
    systemctl is-enabled "$SERVICE" > "$SNAPSHOT/enabled" 2>/dev/null || true
    systemctl is-active "$SERVICE" > "$SNAPSHOT/active" 2>/dev/null || true
  fi
  snapshot_qdisc "$SNAPSHOT"
  snapshot_net "$SNAPSHOT"
}
# v1.3.1 新增：备份默认路由与网卡卸载状态，供 restore/uninstall 回滚。
# 路由：原样回放 ip route replace（覆盖我们追加的 initcwnd/initrwnd）。
# 卸载：仅记录应用前为"off（非 fixed）"的项，回滚时重新关闭。
snapshot_net() {
  local directory=$1 line pair feature state
  {
    printf '#!/bin/bash\nset -euo pipefail\n'
    while IFS= read -r line; do
      [[ -n "$line" ]] || continue
      # 与 set_initcwnd 一致：无 dev 的路由补 dev，保证回滚能真正生效
      [[ "$line" == *" dev "* ]] || line="$line dev $IFACE"
      printf 'ip route replace %s || true\n' "$line"
    done < <(ip -4 route show default dev "$IFACE")
    if command -v ethtool >/dev/null; then
      for pair in "${OFFLOAD_MAP[@]}"; do
        feature=${pair##*:}
        state=$(ethtool -k "$IFACE" 2>/dev/null | awk -v n="${pair%%:*}:" '$1==n {if($2=="off" && $0 !~ /\[fixed\]/) print "off"; exit}')
        if [[ "$state" == off ]]; then
          printf 'ethtool -K %q %s off || true\n' "$IFACE" "$feature"
        fi
      done
    fi
    printf 'exit 0\n'
  } > "$directory/net.restore"
}
restore_from() {
  local directory=$1 file failed=0 enabled
  # Upgrade existing snapshots using recorded data, including v1.1 mq handle 0.
  [[ ! -r "$directory/qdisc.txt" ]] || write_qdisc_replay "$directory"
  if systemd_ok; then systemctl disable --now "$SERVICE" >/dev/null 2>&1 || true; fi
  while IFS= read -r file; do
    # Backups are private root-owned data; restore only this tool's exact paths.
    managed_files | grep -Fxq -- "$file" || { failed=1; continue; }
    if [[ -e "$directory$file" || -L "$directory$file" ]]; then
      mkdir -p "$(dirname "$file")" && rm -f -- "$file" && cp -a -- "$directory$file" "$file" || failed=1
    else rm -f -- "$file" || failed=1; fi
  done < "$directory/files.list"
  sysctl -p "$directory/sysctl.live" >/dev/null || failed=1
  bash "$directory/qdisc.restore" || failed=1
  # v1.3.1：回滚默认路由与网卡卸载状态（旧快照无此文件则跳过）
  if [[ -r "$directory/net.restore" ]]; then bash "$directory/net.restore" || failed=1; fi
  if systemd_ok; then
    systemctl daemon-reload || failed=1
    enabled=$(cat "$directory/enabled" 2>/dev/null || true)
    case "$enabled" in
      enabled) systemctl enable "$SERVICE" >/dev/null 2>&1 || failed=1 ;;
      enabled-runtime) systemctl enable --runtime "$SERVICE" >/dev/null 2>&1 || failed=1 ;;
    esac
    if [[ "$(cat "$directory/active" 2>/dev/null || true)" == active ]]; then
      systemctl start "$SERVICE" >/dev/null 2>&1 || failed=1
    fi
  fi
  ((failed == 0))
}
rollback() {
  local result=$1
  trap - ERR INT TERM HUP
  if ((ACTIVE)); then
    ACTIVE=0
    say "应用失败，正在恢复：$SNAPSHOT" >&2
    restore_from "$SNAPSHOT" || say "恢复不完整，请检查备份 $SNAPSHOT 和错误输出" >&2
  fi
  exit "$result"
}
install_persistence() {
  {
    printf '#!/bin/bash\nset -euo pipefail\nIFACE=%q\nQDISC=%q\n' "$IFACE" "$QDISC"
    printf 'exec 9>%q\nflock -n 9 || exit 0\n' "$LOCK"
    declare -f set_queues
    declare -f fresh_qdisc_handle
    # v1.3.1：开机同时恢复网卡卸载与 initcwnd（两者永不失败返回，不影响队列恢复）
    declare -p OFFLOAD_MAP
    declare -f set_offloads
    declare -f set_initcwnd
    printf '\nset_queues\nset_offloads\nset_initcwnd\n'
  } > "$RUNTIME"
  chmod 0755 "$RUNTIME"
  if systemd_ok; then
    cat > "$UNIT" <<EOF
[Unit]
Description=Restore tcp-tune-lite FQ queues
Wants=network-online.target
After=network-online.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$RUNTIME
[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "$SERVICE" >/dev/null
  else
    say "提示：未运行 systemd；sysctl 已持久化，队列重启后需手动重新应用。"
  fi
}
verify() {
  local key expected current
  local want=() got=()
  while IFS='=' read -r key expected; do
    [[ "$key" != \#* && -n "$expected" ]] || continue
    key=${key//[[:space:]]/}
    current=$(sysctl -n "$key") || return 1
    read -r -a want <<< "$expected"
    read -r -a got <<< "$current"
    [[ "${want[*]}" == "${got[*]}" ]] || return 1
  done < "$CONFIG"
  tc qdisc show dev "$IFACE" | awk -v q="$QDISC" '
    $2=="ingress" || $2=="clsact" {next}
    $4=="root" {root++; multi=($2=="mq"); if($2!=q && !multi) bad=1}
    $4=="parent" {leaf++; if($2!=q) bad=1}
    END {exit (root!=1 || bad || (multi && !leaf))}'
}
apply() {
  require_root
  command -v tc >/dev/null || fail "缺少 tc，请安装 iproute2"
  lock_mutations
  check_conflicts
  # Re-read under lock, so a waiting apply does not use stale defaults/snapshots.
  prepare
  capture
  ACTIVE=1
  trap 'rollback "$?"' ERR
  trap 'rollback 130' INT
  trap 'rollback 143' TERM
  trap 'rollback 129' HUP
  if command -v modprobe >/dev/null; then
    modprobe tcp_bbr 2>/dev/null || true
    modprobe "sch_$QDISC" 2>/dev/null || true
  fi
  [[ " $(sysctl -n net.ipv4.tcp_available_congestion_control) " == *' bbr '* ]] || fail "BBR 未加载；请检查内核/模块"
  install -d -m 0755 "$(dirname "$CONFIG")" "$(dirname "$RUNTIME")" "$(dirname "$UNIT")" "$(dirname "$STATE")"
  emit_config > "$CONFIG"
  chmod 0644 "$CONFIG"
  sysctl -p "$CONFIG" >/dev/null
  set_queues
  set_offloads
  set_initcwnd
  install_persistence
  verify
  printf 'LOCAL_MBPS=%s\nSERVER_MBPS=%s\nRTT_MS=%s\nQDISC=%s\nIFACE=%s\nBUFFER_PROFILE=%s\n' "$LOCAL_MBPS" "$SERVER_MBPS" "$RTT_MS" "$QDISC" "$IFACE" "$BUFFER_PROFILE" > "$STATE"
  printf 'RTT_HOST=%s\nRTT_LINE=%s\n' "$RTT_HOST" "$RTT_LINE" >> "$STATE"
  # v1.3.2：记录测量时间与方式，用于陈旧 RTT 提醒
  printf 'RTT_EPOCH=%s\nRTT_KIND=%s\n' "$RTT_EPOCH" "$RTT_KIND" >> "$STATE"
  chmod 0644 "$STATE"
  printf '%s\n' "$SNAPSHOT" > "$BACKUPS/latest"
  [[ -f "$BACKUPS/baseline" ]] || printf '%s\n' "$SNAPSHOT" > "$BACKUPS/baseline"
  ACTIVE=0
  trap - ERR INT TERM HUP
  exec 9>&-
  say "已应用 BBR + $QDISC；缓冲上限 $((BUFFER/1048576)) MiB。备份：$SNAPSHOT"
  say "已尝试开启 GRO/TSO/GSO 卸载并为默认路由追加 initcwnd/initrwnd 30（详见上方提示）。"
}
restore_action() {
  require_root
  local pointer directory label=最近一次应用
  pointer=$BACKUPS/latest
  if [[ "$ACTION" == uninstall ]]; then pointer=$BACKUPS/baseline; label=首次应用; fi
  confirm "恢复${label}前的 sysctl、队列和配置？" || return 0
  lock_mutations
  directory=$(realpath -e -- "$(cat "$pointer" 2>/dev/null)" 2>/dev/null) || fail "没有可用备份"
  [[ "$directory" == "$BACKUPS"/* && -f "$directory/files.list" ]] || fail "备份路径无效"
  restore_from "$directory" || fail "部分恢复失败，请检查 $directory"
  exec 9>&-
  say "已恢复：$directory"
}
# ===== v1.3.3：旧版配置与残留 service 清理（purge） =====
# 旧版 tcp-tune（v3.x 等）已知的 systemd 单元名；另加 tcp-tune* 通配兜底
LEGACY_UNITS=(tcp-tune-qdisc.service tcp-tune-runtime.service tcp-tune-adapt.service tcp-tune-adapt.timer)
P_FILES=(); P_DIRS=(); P_UNITS=(); P_WARN=()
PURGE_LOG=
plog() { printf '%s\n' "$*" | tee -a "$PURGE_LOG"; }
# 扫描旧版残留。结果写入 P_FILES（文件）/P_DIRS（目录）/P_UNITS（unit 名）/P_WARN（仅提示）。
# 本工具自身的受管文件（CONFIG/RUNTIME/UNIT/STATE/BACKUPS）一律排除。
detect_legacy() {
  P_FILES=(); P_DIRS=(); P_UNITS=(); P_WARN=()
  local file unit base
  # 1) systemd 单元：已知名称（含已删除文件但仍在 systemd 内存中的）+ 文件通配
  for unit in "${LEGACY_UNITS[@]}"; do
    for file in /etc/systemd/system/"$unit" /usr/lib/systemd/system/"$unit" /lib/systemd/system/"$unit"; do
      [[ ! -e "$file" && ! -L "$file" ]] || P_FILES+=("$file")
    done
    if systemd_ok && { systemctl is-enabled "$unit" >/dev/null 2>&1 || systemctl is-active "$unit" >/dev/null 2>&1; }; then
      P_UNITS+=("$unit")
    fi
  done
  for file in /etc/systemd/system/tcp-tune*.service /etc/systemd/system/tcp-tune*.timer; do
    [[ -e "$file" || -L "$file" ]] || continue
    base=$(basename "$file")
    [[ "$base" != "$SERVICE" ]] || continue
    P_FILES+=("$file"); P_UNITS+=("$base")
  done
  # 2) sysctl.d 旧配置（排除本工具的 99-tcp-tune-lite.conf）
  for file in /etc/sysctl.d/*tcp-tune*.conf /run/sysctl.d/*tcp-tune*.conf \
              /usr/local/lib/sysctl.d/*tcp-tune*.conf /usr/lib/sysctl.d/*tcp-tune*.conf \
              /lib/sysctl.d/*tcp-tune*.conf; do
    [[ -e "$file" || -L "$file" ]] || continue
    [[ "$(readlink -f "$file")" != "$(readlink -f "$CONFIG")" ]] || continue
    P_FILES+=("$file")
  done
  # 3) 运行脚本与状态目录（排除本工具路径）
  for file in /usr/local/libexec/tcp-tune-* /var/lib/tcp-tune; do
    [[ -e "$file" || -L "$file" ]] || continue
    [[ "$file" != "$RUNTIME" && "$file" != "$(dirname "$STATE")" ]] || continue
    if [[ -d "$file" && ! -L "$file" ]]; then P_DIRS+=("$file"); else P_FILES+=("$file"); fi
  done
  # 4) 仅提示、不自动处理的项
  # 旧版备份目录是对方最后的回滚手段，保留不动
  for file in /var/backups/tcp-tune /var/backups/tcp_tune; do
    [[ ! -d "$file" ]] || P_WARN+=("$file（旧版备份，已保留，确认无用后可手动删除）")
  done
  for file in /etc/cron.d/*; do
    [[ -f "$file" ]] || continue
    grep -q 'tcp-tune' "$file" 2>/dev/null || continue
    P_WARN+=("$file（含 tcp-tune 定时任务，请人工确认后处理）")
  done
  # /etc/sysctl.conf 可能被 procps 最后加载，但不代用户改这个文件
  if grep -Eq '^[[:space:]]*net\.(ipv4\.tcp_congestion_control|core\.(default_qdisc|[rw]mem_max)|ipv4\.tcp_[rw]mem)' /etc/sysctl.conf 2>/dev/null; then
    P_WARN+=("/etc/sysctl.conf（含同类调优参数，purge 不改动此文件，请人工整理）")
  fi
  # 去重：已知名称循环与通配循环可能重复命中同一文件，避免二次删除误报失败
  local -A dedup=()
  local unique=() item
  for item in "${P_FILES[@]}"; do
    [[ ! -v "dedup[$item]" ]] || continue
    dedup[$item]=1; unique+=("$item")
  done
  P_FILES=("${unique[@]}")
}
purge_legacy() {
  require_root
  lock_mutations
  detect_legacy
  local total=$((${#P_FILES[@]} + ${#P_DIRS[@]}))
  local unit_count=${#P_UNITS[@]}
  if ((total == 0 && unit_count == 0 && ${#P_WARN[@]} == 0)); then
    say "未发现旧版配置或残留 service。"
    return 0
  fi
  say "检测到旧版残留："
  local f u state
  for u in "${P_UNITS[@]}"; do
    state=$(systemctl is-enabled "$u" 2>/dev/null || printf 未知)
    state="$state/$(systemctl is-active "$u" 2>/dev/null || printf 未知)"
    say "  service：$u（$state）"
  done
  for f in "${P_FILES[@]}"; do say "  文件：$f"; done
  for f in "${P_DIRS[@]}"; do say "  目录：$f"; done
  for f in "${P_WARN[@]}"; do say "  提示：$f"; done
  if ((total == 0 && unit_count == 0)); then
    say "以上均为提示项，无需清理。"
    return 0
  fi
  confirm "备份并清理以上 $((total + unit_count)) 项？" || return 0
  # ---- 备份：逐项复制 + 记录单元状态 + 生成 restore.sh ----
  local dir failed=0 enabled_state
  # 首次使用或未 apply 过时备份根目录可能不存在，先创建
  install -d -m 0700 "$BACKUPS"
  dir=$(mktemp -d "$BACKUPS/purge-$(date +%Y%m%d-%H%M%S).XXXXXX")
  PURGE_LOG=$dir/purge.log
  printf '#!/bin/bash\nset -uo pipefail\n' > "$dir/restore.sh"
  chmod 0755 "$dir/restore.sh"
  # 中断安全：每项操作独立且幂等，中断后可直接重新执行 purge
  trap 'plog "已中断。已完成项不回滚，备份在 '"$dir"'；可重新执行 purge 继续。"; exit 130' INT TERM
  plog "purge 备份目录：$dir"
  plog "时间：$(date '+%F %T')"
  for u in "${P_UNITS[@]}"; do
    if systemd_ok; then
      systemctl is-enabled "$u" > "$dir/unit.$u.enabled" 2>&1 || true
      systemctl cat "$u" > "$dir/unit.$u.content" 2>/dev/null || true
      if grep -qx 'enabled' "$dir/unit.$u.enabled" 2>/dev/null; then
        printf 'systemctl enable %q || true\n' "$u" >> "$dir/restore.sh"
      fi
    fi
  done
  for f in "${P_FILES[@]}" "${P_DIRS[@]}"; do
    if install -d -m 0700 "$dir$(dirname "$f")" && cp -a -- "$f" "$dir$f" 2>>"$PURGE_LOG"; then
      printf 'mkdir -p %q && cp -a %q %q\n' "$(dirname "$f")" "$dir$f" "$f" >> "$dir/restore.sh"
    else
      plog "备份失败（跳过删除，保留原文件）：$f"; failed=1
    fi
  done
  # ---- 清理：先停服务再删文件；单项失败不波及其他项 ----
  local -A seen=()
  for u in "${P_UNITS[@]}"; do
    [[ ! -v "seen[$u]" ]] || continue; seen[$u]=1
    # 备份失败的关联文件已在上面跳过删除，但单元仍应停用，避免运行中的残留
    if systemd_ok; then
      if systemctl disable --now "$u" >>"$PURGE_LOG" 2>&1; then
        plog "已停用并禁用：$u"
      else
        # 单元文件缺失但进程仍在等情况：拆开执行再试一次
        systemctl stop "$u" >>"$PURGE_LOG" 2>&1 || true
        if systemctl disable "$u" >>"$PURGE_LOG" 2>&1; then
          plog "已停用并禁用（重试成功）：$u"
        else
          plog "停用失败：$u；请人工执行 systemctl disable --now $u"; failed=1
        fi
      fi
    fi
  done
  for f in "${P_FILES[@]}"; do
    # 只删备份成功的：restore.sh 里有对应恢复行才算备份完成
    if ! grep -qF -- "$dir$f" "$dir/restore.sh" 2>/dev/null; then
      plog "未备份，跳过删除：$f"; failed=1; continue
    fi
    if rm -f -- "$f" 2>>"$PURGE_LOG"; then plog "已删除：$f"
    else plog "删除失败（可能只读挂载或权限问题）：$f"; failed=1; fi
  done
  for f in "${P_DIRS[@]}"; do
    if ! grep -qF -- "$dir$f" "$dir/restore.sh" 2>/dev/null; then
      plog "未备份，跳过删除：$f"; failed=1; continue
    fi
    if rm -rf -- "$f" 2>>"$PURGE_LOG"; then plog "已删除目录：$f"
    else plog "删除目录失败：$f"; failed=1; fi
  done
  if systemd_ok; then
    systemctl daemon-reload >>"$PURGE_LOG" 2>&1 || true
    for u in "${!seen[@]}"; do systemctl reset-failed "$u" >>"$PURGE_LOG" 2>&1 || true; done
  fi
  # ---- 验证：重新扫描，确认目标项全部清除 ----
  detect_legacy
  local remain=$((${#P_FILES[@]} + ${#P_DIRS[@]}))
  # 单元文件已删但 enabled 链接残留时 is-enabled 仍可能报 enabled，以重新扫描为准
  if ((remain == 0 && ${#P_UNITS[@]} == 0)); then
    plog "验证通过：目标项已全部清除。"
  else
    plog "以下项未能清除，处理原因后可直接重新执行 purge（操作幂等）："
    for u in "${P_UNITS[@]}"; do plog "  残留 service：$u"; done
    for f in "${P_FILES[@]}" "${P_DIRS[@]}"; do plog "  残留：$f"; done
    failed=1
  fi
  ((${#P_WARN[@]} == 0)) || { plog "仍需人工处理的项："; for f in "${P_WARN[@]}"; do plog "  $f"; done; }
  plog "回滚方法：sudo bash $dir/restore.sh（恢复文件与原 enable 状态）"
  trap - INT TERM
  if ((failed)); then
    say "purge 完成但有失败项，详见日志：$PURGE_LOG"
    return 1
  fi
  say "purge 完成，日志：$PURGE_LOG"
}
status() {
  say "tcp-tune-lite v$VERSION / 内核 $(uname -r)"
  local key
  for key in "${KEYS[@]}" net.ipv4.tcp_moderate_rcvbuf net.ipv4.tcp_window_scaling; do
    printf '%s = %s\n' "$key" "$(sysctl -n "$key" 2>/dev/null || printf 无法读取)"
  done
  if [[ -r "$STATE" ]]; then
    awk -F= '
      $1=="LOCAL_MBPS" {print "本地带宽：" $2 " Mbps"}
      $1=="SERVER_MBPS" {print "服务器带宽：" $2 " Mbps"}
      $1=="RTT_MS" {print "已保存 RTT：" $2 " ms"}
      $1=="QDISC" {print "队列：" ($2=="fq_pie" ? "FQ-PIE" : "FQ")}
      $1=="IFACE" {print "出口网卡：" ($2=="auto" ? "自动" : $2)}
      $1=="BUFFER_PROFILE" {
        p=($2=="balanced" || $2=="均衡" || $2=="2") ? "均衡" : "激进"
        print "缓冲策略：" p
      }
      $1=="RTT_HOST" && $2!="" {print "RTT 测试目标：" $2}
      $1=="RTT_LINE" && $2!="" {print "RTT 测试线路：" ($2=="telecom" || $2=="电信" ? "电信" : "移动")}
    ' "$STATE"
    # v1.3.2：显示 RTT 测量方式与时间，超过 7 天提示重测
    local epoch kind days
    epoch=$(awk -F= '$1=="RTT_EPOCH" {print $2}' "$STATE")
    kind=$(awk -F= '$1=="RTT_KIND" {print $2}' "$STATE")
    [[ -z "$kind" ]] || say "RTT 测量方式：$kind"
    if [[ "$epoch" =~ ^[0-9]+$ ]]; then
      days=$(( ($(date +%s) - epoch) / 86400 ))
      say "RTT 测量时间：$days 天前"
      ((days <= 7)) || say "提示：RTT 测量已超过 7 天，建议用 rtt 操作重测。"
    fi
  fi
  if [[ "$IFACE" == auto && -r "$STATE" ]]; then
    IFACE=$(sed -n 's/^IFACE=//p' "$STATE")
  fi
  if [[ "$IFACE" == auto ]]; then
    local detected
    detected=$(detect_interface 2>/dev/null; printf '%s' "$IFACE") || detected=
    IFACE=${detected:-auto}
  fi
  if [[ "$IFACE" != auto && "$IFACE" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.:@-]*$ ]] && command -v tc >/dev/null; then
    tc -s qdisc show dev "$IFACE" || true
    # v1.3.1：展示卸载与 initcwnd 状态，便于核对单流瓶颈项
    if command -v ethtool >/dev/null; then
      ethtool -k "$IFACE" 2>/dev/null | awk '/^(generic-receive-offload|tcp-segmentation-offload|generic-segmentation-offload):/ {print "卸载 " $0}' || true
    fi
    ip -4 route show default dev "$IFACE" | sed 's/^/默认路由：/' || true
  fi
  if systemd_ok; then
    local enabled
    enabled=$(systemctl is-enabled "$SERVICE" 2>/dev/null || true)
    case "$enabled" in
      enabled|enabled-runtime) say "队列开机恢复：已启用" ;;
      disabled) say "队列开机恢复：未启用" ;;
      masked|masked-runtime) say "队列开机恢复：已屏蔽" ;;
      *) say "队列开机恢复：无法确认" ;;
    esac
  fi
}
# ss counters are cumulative per socket. Keep decimal text intact for subtraction
# in Bash, and use the socket cookie when available to avoid reusing a 4-tuple.
socket_counters() {
  local raw
  if [[ -n "$DIAG_PORT" ]]; then
    raw=$(ss -Htein state established "( sport = :$DIAG_PORT or dport = :$DIAG_PORT )") || return 1
  else raw=$(ss -Htein state established) || return 1; fi
  printf '%s\n' "$raw" | awk '
    $1=="ESTAB" || $1 ~ /^[0-9]+$/ {
      offset=($1=="ESTAB"); key=$(3+offset) ">" $(4+offset)
      for(i=1;i<=NF;i++) if($i ~ /^sk:/) key=key "|" $i
      next
    }
    key!="" {
      sent=""; retr="0"
      for(i=1;i<=NF;i++) {
        split($i,a,":")
        if(a[1]=="bytes_sent") sent=a[2]
        if(a[1]=="bytes_retrans") retr=a[2]
      }
      if(sent ~ /^[0-9]+$/ && retr ~ /^[0-9]+$/) printf "%s\t%s\t%s\n",key,sent,retr
    }'
}
diagnose() {
  command -v ss >/dev/null || fail "缺少 ss，请安装 iproute2"
  local before after started elapsed key old_sent old_retr new_sent new_retr
  local sent=0 retr=0 count=0 delta
  started=$(date +%s)
  before=$(socket_counters) || fail "无法读取 TCP 连接"
  say "采样 $SAMPLE_SECONDS 秒，请保持测速运行；端口：${DIAG_PORT:-全部 TCP 连接}"
  sleep "$SAMPLE_SECONDS"
  after=$(socket_counters) || fail "无法读取 TCP 连接"
  elapsed=$(($(date +%s) - started))
  ((elapsed > 0)) || elapsed=$SAMPLE_SECONDS
  while IFS=$'\t' read -r key old_sent old_retr new_sent new_retr; do
    [[ "$old_sent" =~ ^[0-9]{1,18}$ && "$old_retr" =~ ^[0-9]{1,18}$ && "$new_sent" =~ ^[0-9]{1,18}$ && "$new_retr" =~ ^[0-9]{1,18}$ ]] || continue
    old_sent=$((10#$old_sent)); old_retr=$((10#$old_retr))
    new_sent=$((10#$new_sent)); new_retr=$((10#$new_retr))
    ((new_sent >= old_sent && new_retr >= old_retr)) || continue
    delta=$((new_sent-old_sent))
    ((delta > 0)) || continue
    sent=$((sent+delta)); retr=$((retr+new_retr-old_retr)); count=$((count+1))
  done < <(awk -F '\t' '
    NR==FNR {if(NF==3) {s[$1]=$2; r[$1]=$3}; next}
    NF==3 && ($1 in s) {printf "%s\t%s\t%s\t%s\t%s\n",$1,s[$1],r[$1],$2,$3}' \
    <(printf '%s\n' "$before") <(printf '%s\n' "$after"))
  if ((sent == 0)); then
    say "没有可比较的发送样本；请检查端口、保持连接并在发送数据的一端运行。"
    return 0
  fi
  awk -v s="$sent" -v r="$retr" -v t="$elapsed" -v n="$count" 'BEGIN {
    printf "%s 条持续发送连接 / %s 秒；发送 %.2f MiB，重传 %.2f MiB\n",n,t,s/1048576,r/1048576
    printf "发送字节重传占比 %.3f%%；本机发送速率约 %.1f Mbps（含重传）\n",r*100/s,s*8/t/1000000
    if(r*100/s>=3) print "提示：重传占比达到 3%，建议切换到均衡策略或撤销最近一次配置后重测；3% 是复测提示阈值。"
  }'
  ((sent >= 16777216)) || say "提示：发送样本不足 16 MiB，请延长采样后再比较。"
  say "这里只统计两次采样都存在的本机 TCP 发送连接；新建/关闭的短连接可能漏记。"
  say "该占比不是线路丢包率；提高缓冲只有在原缓冲限制吞吐时才可能有效。"
}
prompt_number() {
  local label=$1 default=$2 maximum=$3 answer
  while true; do
    read -r -p "$label [$default]：" answer || return 1
    answer=${answer:-$default}
    if uint "$answer" "$maximum"; then return 0; fi
    say "请输入 1–$maximum 的整数。" >&2
  done
}
measure_rtt() {
  local target=$1 output measured rounded received avg jitter loss ping_cmd=ping
  RTT_MS=; RTT_AVG_MS=; RTT_JITTER_MS=; RTT_RECEIVED=; RTT_LOSS_PCT=; RTT_SOURCE=manual
  if [[ -z "$target" || "$target" == -* || ! "$target" =~ ^[a-zA-Z0-9._:%-]+$ ]]; then
    say "RTT 目标无效：${target:-空}" >&2; return 1
  fi
  if [[ "$target" == *:* ]] && command -v ping6 >/dev/null; then ping_cmd=ping6; fi
  command -v "$ping_cmd" >/dev/null || { say "缺少 $ping_cmd，请安装 iputils-ping 或手动输入 RTT" >&2; return 1; }
  # v1.3.2：10 次 ping（间隔 0.2s）提高抖动估计质量，总耗时仍约 15 秒
  say "正在测试 $target：10 次 ping，间隔 0.2 秒，单次超时 2 秒，总期限 15 秒。"
  output=$(LC_ALL=C "$ping_cmd" -n -c 10 -i 0.2 -W 2 -w 15 "$target" 2>&1 || true)
  measured=$(awk '
    /(icmp_[sr]eq|seq)=/ && !/DUP!/ {
      if (match($0,/time[=<][[:space:]]*[0-9]+([.][0-9]+)?/)) {
        v=substr($0,RSTART,RLENGTH); sub(/^time[=<][[:space:]]*/,"",v)
        sum+=v; squares+=v*v; n++
      }
    }
    END {if(n>0) {
      avg=sum/n; variance=squares/n-avg*avg; if(variance<0) variance=0
      # v1.3.2：计算用 RTT = 平均 + 2×抖动，为峰值 RTT 膨胀预留余量
      jit=sqrt(variance); eff=avg+2*jit
      rounded=int(eff/10); if(eff>rounded*10) rounded++; rounded*=10
      if(rounded<10) rounded=10
      loss=(10-n)*10; if(loss<0) loss=0
      printf "%d:%d:%.3f:%.3f:%d",rounded,n,avg,jit,loss
    }}' <<< "$output")
  if [[ -z "$measured" ]]; then
    say "$output" >&2; say "未获得 RTT；目标可能不回应 ICMP，也可能是 DNS/网络问题。" >&2; return 1
  fi
  IFS=: read -r rounded received avg jitter loss <<< "$measured"
  RTT_MS=$(uint "$rounded" 10000) || { say "测得 RTT 超出 1–10000 ms" >&2; return 1; }
  RTT_HOST=$target; RTT_SOURCE=ping; RTT_KIND=ping; RTT_EPOCH=$(date +%s)
  RTT_AVG_MS=$avg; RTT_JITTER_MS=$jitter
  RTT_RECEIVED=$received; RTT_LOSS_PCT=$loss
  say "RTT 测量：成功 $received/10，平均 ${avg} ms，抖动 ${jitter} ms，ICMP 丢包 ${loss}%。"
  say "用于缓冲计算：$RTT_MS ms（平均 + 2×抖动，向上取整到 10 ms）。"
  ((received >= 3)) || say "提示：成功样本少于 3 个，建议重测；ICMP 丢包不是 TCP 重传率。"
}
# v1.3.2 新增：TCP 握手测 RTT。对代理服务器端口计时 connect，
# 最接近业务流真实路径，且不受 ICMP 降优先级/不回应影响。
measure_rtt_tcp() {
  local target=$1 host port i t0 t1 v samples= n measured
  RTT_MS=; RTT_AVG_MS=; RTT_JITTER_MS=; RTT_RECEIVED=; RTT_LOSS_PCT=; RTT_SOURCE=manual
  host=${target%:*}; port=${target##*:}
  if [[ -z "$host" || "$host" == -* || ! "$host" =~ ^[a-zA-Z0-9._:%-]+$ || "$host" == "$port" ]]; then
    say "TCP 测试目标格式应为 地址:端口：${target:-空}" >&2; return 1
  fi
  port=$(uint "$port" 65535) || { say "端口必须是 1–65535 的整数" >&2; return 1; }
  command -v timeout >/dev/null || { say "缺少 timeout，无法 TCP 测试" >&2; return 1; }
  say "正在 TCP 测试 $host:$port：10 次连接，单次超时 2 秒。"
  for i in $(seq 10); do
    t0=$(date +%s%N)
    # 参数经位置变量传入，不拼进命令串，避免注入
    if timeout 2 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$host" "$port" 2>/dev/null; then
      t1=$(date +%s%N)
      v=$(( (t1 - t0) / 1000000 )); ((v >= 1)) || v=1
      samples+="$v "
    fi
  done
  measured=$(awk -v s="$samples" 'BEGIN {
    n=split(s,a," "); if(n==0) exit 1
    for(i=1;i<=n;i++) {v=a[i]; sum+=v; squares+=v*v}
    avg=sum/n; variance=squares/n-avg*avg; if(variance<0) variance=0
    jit=sqrt(variance); eff=avg+2*jit
    rounded=int(eff/10); if(eff>rounded*10) rounded++; rounded*=10
    if(rounded<10) rounded=10
    loss=(10-n)*10; if(loss<0) loss=0
    printf "%d:%d:%.3f:%.3f:%d",rounded,n,avg,jit,loss}')
  if [[ -z "$measured" ]]; then
    say "未获得 RTT；目标可能不可达、未监听或被重置。" >&2; return 1
  fi
  IFS=: read -r rounded received avg jitter loss <<< "$measured"
  RTT_MS=$(uint "$rounded" 10000) || { say "测得 RTT 超出 1–10000 ms" >&2; return 1; }
  RTT_HOST=$target; RTT_SOURCE=tcp; RTT_KIND=tcp; RTT_EPOCH=$(date +%s)
  RTT_AVG_MS=$avg; RTT_JITTER_MS=$jitter
  RTT_RECEIVED=$received; RTT_LOSS_PCT=$loss
  say "RTT 测量：成功 $received/10，平均 ${avg} ms，抖动 ${jitter} ms，连接失败 ${loss}%。"
  say "用于缓冲计算：$RTT_MS ms（平均 + 2×抖动，向上取整到 10 ms）。"
  ((received >= 3)) || say "提示：成功样本少于 3 个，建议重测；连接失败率不等于 TCP 重传率。"
}
input_manual_rtt() {
  RTT_MS=$(prompt_number "实际路径 RTT ms（跳过 ping）" "${RTT_MS:-150}" 10000) || return 1
  RTT_HOST=; RTT_LINE=; RTT_TCP=; RTT_SOURCE=manual; RTT_KIND=manual
  RTT_EPOCH=$(date +%s)
}
choose_rtt() {
  local default=1 choice recovery retry=0
  case "$RTT_HOST" in
    "$RTT_TELECOM_HOST") default=2 ;;
    "$RTT_MOBILE_HOST"|"") ;;
    *) default=3 ;;
  esac
  [[ -z "$RTT_MS" || -n "$RTT_HOST" ]] || default=4
  [[ -z "$RTT_TCP" ]] || default=5
  while true; do
    if ((retry == 0)); then
      say "RTT 来源（选择测试目标，不改变出口线路）："
      say "代理场景建议选 5（TCP 握手，最接近真实路径）或 4（手动输入）。"
      say "1) 移动：$RTT_MOBILE_HOST    2) 电信：$RTT_TELECOM_HOST"
      say "3) 自定义 IP/域名          4) 手动输入（${RTT_MS:-150} ms）"
      say "5) TCP 测试 代理地址:端口"
      read -r -p "选择 [$default]：" choice || return 1
      choice=${choice:-$default}
      case "$choice" in
        1) RTT_LINE=mobile; RTT_HOST=$RTT_MOBILE_HOST; RTT_TCP=; default=1 ;;
        2) RTT_LINE=telecom; RTT_HOST=$RTT_TELECOM_HOST; RTT_TCP=; default=2 ;;
        3) RTT_LINE=; RTT_TCP=
           read -r -p "RTT 测试目标 [${RTT_HOST:-$RTT_MOBILE_HOST}]：" choice || return 1
           RTT_HOST=${choice:-${RTT_HOST:-$RTT_MOBILE_HOST}}; default=3 ;;
        4) input_manual_rtt; return $? ;;
        5) RTT_LINE=
           read -r -p "TCP 测试目标（地址:端口）${RTT_TCP:+[$RTT_TCP]}：" choice || return 1
           RTT_TCP=${choice:-$RTT_TCP}
           [[ -n "$RTT_TCP" ]] || { say "请输入 地址:端口。"; continue; }
           default=5 ;;
        *) say "请输入 1–5。"; continue ;;
      esac
    fi
    if [[ -n "$RTT_TCP" ]]; then
      if measure_rtt_tcp "$RTT_TCP"; then return 0; fi
    elif measure_rtt "$RTT_HOST"; then return 0; fi
    say "测试失败：1) 更换目标  2) 重试  3) 手动输入  4) 取消"
    read -r -p "选择 [1]：" recovery || return 1
    recovery=${recovery:-1}; retry=0
    case "$recovery" in
      1) ;;
      2) retry=1 ;;
      3) input_manual_rtt; return $? ;;
      4) say "已取消本次操作。"; return 1 ;;
      *) say "请输入 1–4，返回目标选择。" ;;
    esac
  done
}
resolve_rtt() {
  if [[ "$RTT_SOURCE" == saved && -n "$RTT_MS" ]]; then
    # v1.3.2：复用超过 7 天的 RTT 提示重测，避免陈旧数据被静默沿用
    if [[ "$RTT_EPOCH" =~ ^[0-9]+$ ]]; then
      local age_days=$(( ($(date +%s) - RTT_EPOCH) / 86400 ))
      ((age_days <= 7)) || say "提示：保存的 RTT 来自 $age_days 天前（${RTT_KIND:-未知方式}），晚高峰链路可能已变化，建议用 rtt 操作重测。" >&2
    fi
    return 0
  fi
  if [[ -n "$RTT_TCP" ]]; then
    measure_rtt_tcp "$RTT_TCP" || fail "TCP RTT 测试失败，请换目标或用 --rtt-ms 手动设置；未应用配置"
  elif [[ -n "$RTT_HOST" ]]; then
    measure_rtt "$RTT_HOST" || fail "RTT 测试失败，请换目标或用 --rtt-ms 手动设置；未应用配置"
  elif [[ -z "$RTT_MS" ]]; then
    if [[ -t 0 ]]; then choose_rtt || return 1
    else fail "请提供 --rtt-ms、--rtt-line、--rtt-host 或 --rtt-tcp"; fi
  fi
}
wizard() {
  load_settings || true
  local answer normalized
  LOCAL_MBPS=$(prompt_number "本地带宽 Mbps" "${LOCAL_MBPS:-1000}" 100000) || return 1
  SERVER_MBPS=$(prompt_number "服务器带宽 Mbps" "${SERVER_MBPS:-$LOCAL_MBPS}" 100000) || return 1
  choose_rtt || return 1
  while true; do
    read -r -p "缓冲策略：1) 激进  2) 均衡 [$(buffer_profile_label "$BUFFER_PROFILE")]：" answer || return 1
    answer=${answer:-$BUFFER_PROFILE}
    if normalized=$(normalize_buffer_profile "$answer"); then BUFFER_PROFILE=$normalized; break; fi
    say "请输入“激进”或“均衡”，也可输入 1 或 2。"
  done
  # v1.3 起固定 fq（BBR pacing 需要），不再提供队列选择
  QDISC=fq
  read -r -p "初始缓冲提到 1 MiB 加快爬升（仅连接数少的场景建议）[否]：" answer || return 1
  case "$answer" in 是|y|Y) FAST_START=1 ;; *) FAST_START=0 ;; esac
  local iface_default=$IFACE
  [[ "$IFACE" != auto ]] || iface_default=自动
  read -r -p "出口网卡 [$iface_default]：" answer || return 1
  IFACE=${answer:-$IFACE}
  [[ "$IFACE" != 自动 ]] || IFACE=auto
  prepare
  preview
}
menu() {
  [[ -t 0 ]] || { usage; return 0; }
  local choice
  while true; do
    say ""
    say "TCP Tune Lite — BBR + FQ 固定开启"
    say "1) 配置并应用         2) 预览                 3) 状态"
    say "4) 撤销最近一次       5) 卸载并恢复首次应用前"
    say "6) 测速期间重传诊断（只读）"
    say "7) 单独测试 RTT（移动/电信/自定义/手动）"
    say "8) 清理旧版配置与残留 service（先备份）"
    say "9) 命令行交互模式（历史/补全/行编辑）"
    say "0) 退出"
    read -r -p "选择 [1]：" choice || return 0
    choice=${choice:-1}
    case "$choice" in
      1) if wizard && confirm "应用以上配置？"; then apply; fi ;;
      2) if wizard; then :; fi ;;
      3) status ;;
      4) ACTION=restore; restore_action ;;
      5) ACTION=uninstall; restore_action ;;
      6) read -r -p "测速端口（留空统计全部）：" DIAG_PORT
         if [[ -n "$DIAG_PORT" ]]; then DIAG_PORT=$(uint "$DIAG_PORT" 65535) || fail "端口无效"; fi
         diagnose ;;
      7) load_settings || true; if choose_rtt; then :; fi ;;
      8) purge_legacy ;;
      9) shell ;;
      0) return 0 ;;
      *) say "请输入菜单中的数字。" ;;
    esac
  done
}
# ===== v1.3.4：交互模式（REPL） =====
REPL_COMMANDS=(help status preview apply switch rtt diagnose restore uninstall purge menu clear history exit quit)
REPL_ACTIVE=0
REPL_MAX_LINE=2048
# Tab 补全：首词补命令名，后续按命令补参数、按参数补取值。
# 通过 complete -D 注册为默认补全器，对 read -e 生效。
_ttl_complete() {
  local cur prev
  COMPREPLY=()
  if ((COMP_CWORD == 0)); then
    COMPREPLY=($(compgen -W "${REPL_COMMANDS[*]}" -- "${COMP_WORDS[0]}"))
    return 0
  fi
  cur=${COMP_WORDS[COMP_CWORD]}
  prev=${COMP_WORDS[COMP_CWORD-1]}
  case "$prev" in
    --rtt-line) COMPREPLY=($(compgen -W "移动 电信 mobile telecom" -- "$cur")); return 0 ;;
    --buffer-profile) COMPREPLY=($(compgen -W "激进 均衡" -- "$cur")); return 0 ;;
    --qdisc) COMPREPLY=($(compgen -W "fq" -- "$cur")); return 0 ;;
  esac
  case "${COMP_WORDS[0]}" in
    apply|preview|switch)
      COMPREPLY=($(compgen -W "--mbps --local-mbps --server-mbps --rtt-ms --rtt-host --rtt-line --rtt-tcp --qdisc --interface --memory-mib --buffer-profile --fast-start --yes --dry-run" -- "$cur")) ;;
    rtt)
      COMPREPLY=($(compgen -W "--rtt-ms --rtt-host --rtt-line --rtt-tcp" -- "$cur")) ;;
    diagnose)
      COMPREPLY=($(compgen -W "--test-port --sample-seconds" -- "$cur")) ;;
  esac
  return 0
}
repl_help() {
  cat <<'EOF'
可用命令（参数与命令行完全一致）：
  status                  查看当前配置、卸载与 initcwnd 状态、RTT 测量时间
  preview|apply|switch …  例：apply --mbps 500 --rtt-tcp 1.2.3.4:443 --yes
  rtt …                   RTT 测试：rtt --rtt-line 电信 / rtt --rtt-tcp 地址:端口
  diagnose …              重传诊断：diagnose --test-port 5858
  restore / uninstall     撤销最近一次 / 恢复首次应用前
  purge                   检测、备份并清理旧版配置与残留 service
  menu                    进入向导菜单
  clear                   清屏
  history                 显示历史命令
  help                    本帮助
  exit / quit（或 Ctrl-D）退出
交互说明：
  上下方向键翻历史；←→/Home/End/Ctrl+A/Ctrl+E 行内编辑；Tab 补全命令与参数；
  Ctrl-C 取消当前输入行；命令按空格分词，不支持引号；
  空输入直接忽略；超过 2048 字符的命令会被拒绝。
EOF
}
shell() {
  [[ -t 0 ]] || fail "shell 需要交互终端"
  ((REPL_ACTIVE == 0)) || { say "已在交互模式中。"; return 0; }
  REPL_ACTIVE=1
  local line rc histfile
  local -a words=()
  set -o history
  HISTCONTROL=ignoredups
  # 历史持久化：root 放 STATE 目录，否则放 HOME；不可写则只在内存中
  if ((EUID == 0)); then
    install -d -m 0755 "$(dirname "$STATE")" 2>/dev/null || true
    histfile=$(dirname "$STATE")/shell.history
  else
    histfile=${HOME:-/tmp}/.tcp-tune-lite-history
  fi
  history -r "$histfile" 2>/dev/null || true
  complete -F _ttl_complete -D 2>/dev/null || true
  say "tcp-tune-lite v$VERSION 交互模式；help 查看命令，exit 或 Ctrl-D 退出。"
  while true; do
    line=
    IFS= read -e -p "tcp-tune> " line
    rc=$?
    if ((rc > 128)); then printf '\n'; continue; fi   # Ctrl-C：取消当前行，留在会话中
    if ((rc != 0)); then printf '\n'; break; fi       # Ctrl-D：EOF 退出
    line=${line%$'\r'}
    [[ -n "${line//[[:space:]]/}" ]] || continue      # 空输入/纯空白：忽略
    if ((${#line} > REPL_MAX_LINE)); then
      say "命令过长（${#line} > $REPL_MAX_LINE 字符），已忽略。"
      continue
    fi
    history -s "$line"
    read -ra words <<< "$line"
    ((${#words[@]})) || continue
    case "${words[0]}" in
      exit|quit) break ;;
      help|\?) repl_help; continue ;;
      clear) clear; continue ;;
      history) history; continue ;;
    esac
    # 子 shell 隔离执行：parse/apply 里的 fail/exit 只退出子 shell，会话不受影响；
    # 状态变化对本进程不可见，但每条命令都会重新 parse/load_settings，无影响。
    ( parse "${words[@]}" && dispatch_action ) || true
  done
  history -w "$histfile" 2>/dev/null || true
  REPL_ACTIVE=0
  say "已退出交互模式。"
}
dispatch_action() {
  case "$ACTION" in
    menu) menu ;;
    preview|apply|switch)
      resolve_rtt || return 0
      prepare; preview
      if [[ "$ACTION" != preview ]] && ((DRY_RUN == 0)); then
        if confirm "应用以上配置？"; then apply; fi
      fi ;;
    status) status ;;
    rtt)
      if [[ -n "$RTT_TCP" ]]; then measure_rtt_tcp "$RTT_TCP" || fail "TCP RTT 测试失败，请更换目标"
      elif [[ -n "$RTT_HOST" ]]; then measure_rtt "$RTT_HOST" || fail "RTT 测试失败，请更换目标"
      elif [[ -t 0 ]]; then if choose_rtt; then :; fi
      else fail "非交互 RTT 测试需 --rtt-line、--rtt-host 或 --rtt-tcp"; fi ;;
    diagnose) diagnose ;;
    restore|uninstall) restore_action ;;
    purge) purge_legacy ;;
    shell) shell ;;
  esac
}
main() {
  parse "$@"
  dispatch_action
}
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
