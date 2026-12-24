#!/usr/bin/env bash

# ==============================================================================
# Linux TCP/IP & Conntrack 高并发深度优化脚本
#
# 脚本功能：
# 1. 深度调优 TCP/IP 内核参数 (针对 Nginx 转发与高并发长连接)
# 2. 优化 nf_conntrack 哈希表性能，解决 Softirq 瓶颈
# 3. 突破 Systemd 与文件句柄限制，支持百万级并发
# 4. 自动配置持久化，确保重启不还原
# ==============================================================================

set -euo pipefail

# --- 颜色定义 ---
GREEN='\033[0;32m'
RED='\033[0;31m'
CYAN='\033[0;36m'
NC='\033[0m'

echo_info() { echo -e "${CYAN}[INFO]${NC} $1"; }
echo_ok()   { echo -e "${GREEN}[OK]${NC} $1"; }
echo_err()  { echo -e "${RED}[ERROR]${NC} $1"; }

wait_for_apt_lock() {
  command -v fuser >/dev/null 2>&1 || return 0
  local timeout="${APT_LOCK_WAIT_TIMEOUT:-600}"
  local interval=5
  local elapsed=0
  local lock busy
  while true; do
    busy=false
    for lock in /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock; do
      fuser -s "$lock" 2>/dev/null && busy=true
    done
    [[ "$busy" == false ]] && return 0
    if (( elapsed >= timeout)); then
      echo_err "等待 APT/DPKG 锁超过 ${timeout} 秒，仍被其他进程占用"
      return 1
    fi
    echo_info "检测到 APT/DPKG 正被占用，${interval} 秒后重试..."
    sleep "$interval"
    elapsed=$((elapsed + interval))
  done
}

apt_run() {
  wait_for_apt_lock || return 1
  export DEBIAN_FRONTEND=noninteractive
  "$@"
}

sanitize_apt_sources() {
  local file
  for file in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
    [[ -f "$file" ]] || continue
    if grep -qiE 'ftp\.sjtu\.edu\.cn|mirror\.sjtu\.edu\.cn|mirrors\.sjtu\.edu\.cn' "$file"; then
      echo_info "检测到失效的上海交大 APT 源，正在替换为 USTC 镜像..."
      sed -i \
        -e 's#https\?://ftp\.sjtu\.edu\.cn/debian#https://mirrors.ustc.edu.cn/debian#g' \
        -e 's#https\?://mirror\.sjtu\.edu\.cn/debian#https://mirrors.ustc.edu.cn/debian#g' \
        -e 's#https\?://mirrors\.sjtu\.edu\.cn/debian#https://mirrors.ustc.edu.cn/debian#g' \
        "$file"
    fi
  done
}

write_with_diff() {
  local target=$1
  local mode=$2
  local changed_var=$3
  local temp
  temp=$(mktemp)
  cat > "$temp"

  if [ -f "$target" ] && cmp -s "$target" "$temp"; then
      echo_info "$target 内容未变化"
  else
      if [ -f "$target" ]; then
          echo_info "$target 将发生变化:"
          diff -u "$target" "$temp" || true
      else
          echo_info "新建配置文件: $target"
      fi
      install -m "$mode" "$temp" "$target"
      printf -v "$changed_var" 1
  fi
  rm -f "$temp"
}

# 增加 99 权重，确保配置优先级最高
SYSCTL_CONF="/etc/sysctl.d/99-optimizing-sysctl.conf"

# --- 权限检查 ---
if [[ $(id -u) -ne 0 ]]; then
    echo_err "此脚本必须以 root 权限运行！"
    exit 1
fi

# Debian 13 (trixie) 是本脚本的验证目标；Debian 12 等旧发行版可能缺少若干参数。
if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    if [ "${ID:-}" != "debian" ] || [ "${VERSION_CODENAME:-}" != "trixie" ]; then
        echo_err "当前系统不是 Debian 13 (trixie)。脚本已保留未知参数兼容，但不保证行为。"
        if [ "${OPTIMIZE_FORCE:-0}" != "1" ]; then
            echo_err "仅在明确目标机器上设置 OPTIMIZE_FORCE=1 后继续。"
            exit 1
        fi
    fi
fi

IP_FORWARD_ENABLED="${IP_FORWARD_ENABLED:-1}"
if [ "$IP_FORWARD_ENABLED" != "0" ] && [ "$IP_FORWARD_ENABLED" != "1" ]; then
    echo_err "IP_FORWARD_ENABLED 只能设置为 0 或 1"
    exit 1
fi

# 获取总物理内存 (MB)，精确匹配 Mem 行，不包含 Swap
MEM_MB=$(free -m | awk '/^Mem:/{print $2}')

if [ "$MEM_MB" -le 600 ]; then
    # 针对 512MB 左右的小内存大带宽 VPS 优化
    echo_info "检测到内存为 ${MEM_MB}MB，采用 [小内存-高带宽] 保守策略..."
    CONNTRACK_MAX="262144"
    TARGET_HASHSIZE="32768"
    VM_SWAPPINESS="10"        # 统一策略：优先保留物理内存，仅在必要时使用 swap
    VM_DIRTY_RATIO="10"       # 减少脏数据堆积，防止小内存写磁盘时卡死
    VM_DIRTY_BACKGROUND_RATIO="5"
    #TCP_BUFFER_MAX="33554432" # 32MB 因为有 notsent_lowat 保底，降低发送延迟（但多连接跑满会爆内存，这是1个连接最大占用）
    TCP_BUFFER_MAX="16777216" # 16MB 保守
    VM_MIN_FREE="16384"       # 预留 16MB 紧急内存
elif [ "$MEM_MB" -le 2048 ]; then
    # 标准级 VPS (512MB - 2GB) - 通用模式
    # 策略：性能与稳定平衡，使用 16MB 黄金通用值
    echo_info "检测到内存为 ${MEM_MB}MB，使用 [标准性能型] 策略..."
    CONNTRACK_MAX="524288"
    TARGET_HASHSIZE="65536"
    VM_SWAPPINESS="10"
    VM_DIRTY_RATIO="15"
    VM_DIRTY_BACKGROUND_RATIO="10"
    #TCP_BUFFER_MAX="67108864" # 64MB 因为有 notsent_lowat 保底，降低发送延迟（但多连接跑满会爆内存，这是1个连接最大占用）
    TCP_BUFFER_MAX="16777216" # 16MB 保守
    VM_MIN_FREE="32768"       # 预留 32MB
else
    # 高性能服务器 (> 2GB) - 极速模式
    # 策略：释放性能，尽量多用物理内存
    echo_info "检测到内存为 ${MEM_MB}MB，使用 [极致性能型] 策略..."
    CONNTRACK_MAX="1048576"
    TARGET_HASHSIZE="131072"
    VM_SWAPPINESS="10"        # 所有内存档位统一策略：尽量不用 swap
    VM_DIRTY_RATIO="20"       # 允许更多内存作为磁盘缓存
    VM_DIRTY_BACKGROUND_RATIO="10"
    #TCP_BUFFER_MAX="134217728" # 128M 因为有 notsent_lowat 保底，降低发送延迟
    TCP_BUFFER_MAX="16777216" # 16MB 保守
    VM_MIN_FREE="65536"       # 预留 64MB
fi

# --- 核心优化逻辑 ---
optimizing_system() {
  echo_info "正在开始系统环境检查与组件安装..."
  UDEV_CHANGED=0
  NETWORK_SCRIPT_CHANGED=0
  NETWORK_SERVICE_CHANGED=0
  DOCKER_DROPIN_CHANGED=0
  JOURNALD_CHANGED=0

  # 更新软件源
  sanitize_apt_sources
  apt_run apt update

  # 安装必要组件
  if ! command -v ethtool >/dev/null 2>&1 || ! command -v tc >/dev/null 2>&1; then
      apt_run apt -y install ethtool iproute2
  fi

  # BBR 与 Conntrack 可能是模块，也可能编译进内核；modprobe 在两种情况下都可安全调用
  echo_info "加载 TCP BBR 与 nf_conntrack 内核模块..."
  BBR_AVAILABLE=0
  if modprobe tcp_bbr 2>/dev/null; then
      AVAILABLE_CC=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)
  else
      AVAILABLE_CC=""
  fi
  if grep -qw bbr <<< "$AVAILABLE_CC"; then
      BBR_AVAILABLE=1
      echo_ok "BBR 已加载并可用"
  else
      echo_err "BBR 不可用，将保留内核默认拥塞控制"
  fi
  modprobe nf_conntrack 2>/dev/null || true

  # 创建 sysctl 配置目录
  mkdir -p /etc/sysctl.d

  BBR_CONFIG=""
  if [ "$BBR_AVAILABLE" -eq 1 ]; then
      BBR_CONFIG=$(cat <<'BBR_EOF'
# 选用 BBR，配合 fq 提升多连接公平性和发送节奏
net.ipv4.tcp_congestion_control=bbr
net.core.default_qdisc=fq
BBR_EOF
)
  fi

  IP_FORWARD_CONFIG=""
  if [ "$IP_FORWARD_ENABLED" -eq 1 ]; then
      IP_FORWARD_CONFIG=$(cat <<'FORWARD_EOF'
# 开启 IP 转发 (仅 VPN/网关场景需要)
net.ipv4.ip_forward=1
net.ipv4.conf.all.forwarding=1
net.ipv4.conf.default.forwarding=1
net.ipv6.conf.all.forwarding=1
net.ipv6.conf.default.forwarding=1
FORWARD_EOF
)
  fi

  echo_info "正在写入 TCP/IP 核心优化参数到 $SYSCTL_CONF..."

  # 覆盖写入 sysctl 配置，保留所有原始注释
  write_with_diff "$SYSCTL_CONF" 0644 SYSCTL_CHANGED <<EOF
# =========================
# TCP/IP 核心优化 (BBR & 链路适配)
# =========================
# 禁止保存 TCP RTT/带宽指标，让 BBR 每次重新探测，适合网络环境变化大的情况
net.ipv4.tcp_no_metrics_save=1
# 保持内核默认 ECN 和 F-RTO 策略，跨境链路不强制禁用这些机制
# 开启 MTU 探测，适用于 VPN 和隧道，防止 MTU 不匹配导致连接异常
net.ipv4.tcp_mtu_probing=1
# 防止 TIME_WAIT 状态下的连接被恶意重用
net.ipv4.tcp_rfc1337=1
# 开启选择性确认 (SACK)，丢包恢复的关键
net.ipv4.tcp_sack=1
# 开启窗口缩放，支持 64KB 以上的 TCP 窗口，跑满带宽必备
net.ipv4.tcp_window_scaling=1
# 接收窗口比例设定，-1 代表自动计算 (默认推荐)
net.ipv4.tcp_adv_win_scale=-1

# 提高 TSO 自动调节灵敏度
# 改为 1 可以让 BBR 在发送小块数据时更连贯，减少延迟抖动
net.ipv4.tcp_min_tso_segs=1
# 开启 TCP RACK (RFC 8985)
# 6.x 内核的标配。它改变了丢包探测机制，不再只看序号，而是看时间戳。
# 在翻墙这种丢包、乱序严重的链路下，RACK 能让重传极其精准，不误降速
net.ipv4.tcp_recovery=1
# 乱序容忍度 (Reordering Threshold)
# 适度容忍跨境链路乱序，避免对正常乱序误判重传
net.ipv4.tcp_reordering=3
# 开启 RPS 相关的流控制，有助于在多核 CPU 上均匀分发网络压力
net.core.rps_sock_flow_entries=65536
# 缩短重试次数，让死连接更快被释放
net.ipv4.tcp_orphan_retries=1

# =========================
# Google BBR 专属优化 (关键)
# =========================
$BBR_CONFIG

# =========================
# TCP 缓冲区与内存管理
# =========================
# 注意：根据内存动态计算，否则太大会有网络延迟，太小又跑不满带宽
net.ipv4.tcp_rmem=4096 87380 $TCP_BUFFER_MAX
net.ipv4.tcp_wmem=4096 65536 $TCP_BUFFER_MAX
net.core.rmem_max=$TCP_BUFFER_MAX
net.core.wmem_max=$TCP_BUFFER_MAX
# 内存合并限制，减少碎片
net.ipv4.tcp_collapse_max_bytes=6291456
# 降低缓冲区未发送数据阈值，减少 Bufferbloat (延迟优化关键)
# BBR 配合此项可以显著降低大流量时的网页访问延迟
net.ipv4.tcp_notsent_lowat=16384
# 自动调节接收缓冲，适应长距离传输
net.ipv4.tcp_moderate_rcvbuf=1

# =========================
# 连接保持与超时优化
# =========================
# 开启 TCP Fast Open (TFO)，设为 3 支持客户端和服务器模式
net.ipv4.tcp_fastopen=3
# 缩短孤儿连接的 FIN 等待时间
net.ipv4.tcp_fin_timeout=15
# Keepalive 时间：300秒检测一次。防止防火墙或运营商剔除长连接
net.ipv4.tcp_keepalive_time=300
net.ipv4.tcp_keepalive_intvl=15
net.ipv4.tcp_keepalive_probes=5
# 优化重传次数：跨境链路丢包率高，8次(约25-30秒)既能容忍抖动，又不会死等太久
net.ipv4.tcp_retries2=8
# 空闲后不进入慢启动，保持高速状态 (VPN 保持吞吐的关键)
net.ipv4.tcp_slow_start_after_idle=0
# 开启 TIME_WAIT 复用，应对高并发短连接
net.ipv4.tcp_tw_reuse=1
# 开启时间戳，计算 RTT 和 防止序列号回绕 (PAWS)
net.ipv4.tcp_timestamps=1

# =========================
# 防御与高并发支持
# =========================
# 开启 SYN Cookies，轻量级防御 SYN Flood
net.ipv4.tcp_syncookies=1
net.ipv4.tcp_syn_retries=3
net.ipv4.tcp_synack_retries=3
# 加大 SYN 队列，防止握手阶段丢包
net.ipv4.tcp_max_syn_backlog=65535
# 增加最大孤儿连接数，防止大量连接断开时报错
net.ipv4.tcp_max_orphans=65535
# 增加 TIME_WAIT 桶大小
net.ipv4.tcp_max_tw_buckets=262144
# 队列满时不要直接 Reset，而是丢弃包让客户端重试 (0)，增加鲁棒性
net.ipv4.tcp_abort_on_overflow=0

# =========================
# 路由与转发
# =========================
$IP_FORWARD_CONFIG

# =========================
# UDP & Core 队列 (针对 QUIC/Hysteria)
# =========================
# 网卡设备积压队列
net.core.netdev_max_backlog=65535
# 监听队列上限
net.core.somaxconn=65535
# UDP 缓冲区下限优化，提升极速传输稳定性
net.ipv4.udp_rmem_min=16384
net.ipv4.udp_wmem_min=16384
# UDP socket 上限保留足够余量，代理进程可按需设置 SO_RCVBUF/SO_SNDBUF
net.core.rmem_max=$TCP_BUFFER_MAX
net.core.wmem_max=$TCP_BUFFER_MAX
net.core.rmem_default=262144
net.core.wmem_default=262144

# =========================
# 连接跟踪 (Conntrack) 调优
# =========================
# 提高最大连接跟踪数，防止在高并发下出现 "table full" 错误
net.netfilter.nf_conntrack_max=${CONNTRACK_MAX:-1048576}
# 建立连接超时：建议 3600(1小时)，防止 SSH 等长连接空闲断开
net.netfilter.nf_conntrack_tcp_timeout_established=3600
# 缩短这些中间状态的超时，加快条目回收
net.netfilter.nf_conntrack_tcp_timeout_close_wait=60
net.netfilter.nf_conntrack_tcp_timeout_fin_wait=120
net.netfilter.nf_conntrack_tcp_timeout_time_wait=120

# 虚拟内存优化
vm.swappiness=$VM_SWAPPINESS
vm.vfs_cache_pressure=100
vm.min_free_kbytes=$VM_MIN_FREE
vm.dirty_ratio=$VM_DIRTY_RATIO
vm.dirty_background_ratio=$VM_DIRTY_BACKGROUND_RATIO

# =========================
# 文件句柄限制
# =========================
fs.file-max=10485760
fs.nr_open=1048576
fs.inotify.max_user_watches=524288
fs.inotify.max_user_instances=8192
fs.inotify.max_queued_events=32768
kernel.pid_max=4194304
# 扩大本地端口范围
net.ipv4.ip_local_port_range=10000 65535
EOF

  echo_info "应用 sysctl 配置..."
  # -e 会忽略旧内核不存在的参数，避免一个未知参数中断整套优化
  sysctl -e --system

  # ========================================================
  # 修正 nf_conntrack 哈希表性能瓶颈 这里的 hashsize 建议为 nf_conntrack_max 的 1/8 左右
  # ========================================================
  echo_info "优化 nf_conntrack 哈希桶大小 (hashsize)..."

  # 尝试立即修改当前环境
  if [ -f "/sys/module/nf_conntrack/parameters/hashsize" ]; then
      if echo "$TARGET_HASHSIZE" > /sys/module/nf_conntrack/parameters/hashsize 2>/dev/null; then
          echo_ok "当前 hashsize 已提升至 $TARGET_HASHSIZE"
      else
          echo_err "当前 hashsize 不可写入，已保留并在重启或模块重新加载时应用"
      fi
  fi

  # 永久写入模块配置
  mkdir -p /etc/modprobe.d
  write_with_diff '/etc/modprobe.d/nf_conntrack.conf' 0644 MODPROBE_CHANGED <<EOF
options nf_conntrack hashsize=$TARGET_HASHSIZE
EOF
  echo_ok "已确认 hashsize 持久化配置"

  write_with_diff '/usr/local/sbin/vpn-reapply-netfilter.sh' 0755 NETFILTER_SCRIPT_CHANGED <<EOF
#!/usr/bin/env bash
set -u

CONNTRACK_MAX="$CONNTRACK_MAX"
TARGET_HASHSIZE="$TARGET_HASHSIZE"

if [ -d /proc/sys/net/netfilter ]; then
    sysctl -w net.netfilter.nf_conntrack_max="\$CONNTRACK_MAX" >/dev/null 2>&1 || true
    sysctl -w net.netfilter.nf_conntrack_tcp_timeout_established=3600 >/dev/null 2>&1 || true
    sysctl -w net.netfilter.nf_conntrack_tcp_timeout_close_wait=60 >/dev/null 2>&1 || true
    sysctl -w net.netfilter.nf_conntrack_tcp_timeout_fin_wait=120 >/dev/null 2>&1 || true
    sysctl -w net.netfilter.nf_conntrack_tcp_timeout_time_wait=120 >/dev/null 2>&1 || true
fi

if [ -f /sys/module/nf_conntrack/parameters/hashsize ]; then
    echo "\$TARGET_HASHSIZE" > /sys/module/nf_conntrack/parameters/hashsize 2>/dev/null || true
fi
EOF

  if [ -d /proc/sys/net/netfilter ] || [ -f /sys/module/nf_conntrack/parameters/hashsize ]; then
      /usr/local/sbin/vpn-reapply-netfilter.sh
      echo_ok "已立即重应用当前 nf_conntrack 配置"
  fi

  # nf_conntrack 可能在脚本执行前后加载，或在 Docker 启动时加载。
  # udev 负责模块加载后的兜底应用；Docker 和网络服务启动后继续按相同值应用一次。
  write_with_diff '/etc/udev/rules.d/50-nf_conntrack.rules' 0644 UDEV_CHANGED <<EOF
ACTION=="add", SUBSYSTEM=="module", KERNEL=="nf_conntrack", RUN+="/usr/local/sbin/vpn-reapply-netfilter.sh"
EOF

  if [ "$UDEV_CHANGED" -eq 1 ] && command -v udevadm >/dev/null 2>&1; then
      udevadm control --reload-rules
      echo_ok "udev 规则已重载"
      if [ -d /sys/module/nf_conntrack ]; then
          udevadm trigger --action=add --subsystem-match=module /sys/module/nf_conntrack
          echo_ok "已触发 nf_conntrack 模块规则重新应用"
      fi
  elif [ "$UDEV_CHANGED" -eq 1 ]; then
      echo_err "未找到 udevadm，udev 规则将在下次重启后生效"
  else
      echo_ok "udev 规则未变化，无需重载"
  fi

  if systemctl cat docker.service >/dev/null 2>&1; then
      mkdir -p /etc/systemd/system/docker.service.d
      write_with_diff '/etc/systemd/system/docker.service.d/99-vpn-netfilter.conf' 0644 DOCKER_DROPIN_CHANGED <<'EOF'
[Service]
ExecStartPost=/usr/local/sbin/vpn-reapply-netfilter.sh
EOF
      echo_ok "Docker 启动后 conntrack 重应用钩子已配置"
  fi

  echo_info "配置物理网卡 fq qdisc 与 RPS..."
  write_with_diff '/usr/local/sbin/vpn-network-tuning.sh' 0755 NETWORK_SCRIPT_CHANGED <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

cpu_count=$(nproc)
cpu_mask=""
full_nibbles=$((cpu_count / 4))
remainder=$((cpu_count % 4))

if [ "$remainder" -gt 0 ]; then
    printf -v cpu_mask '%x' "$(( (1 << remainder) - 1 ))"
fi
for ((i = 0; i < full_nibbles; i++)); do
    cpu_mask="${cpu_mask}f"
done

configured_interfaces=0
iface=$(ip route show default 2>/dev/null | awk 'NR == 1 { for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')

if [ -z "$iface" ]; then
    echo "[ERROR] 未找到 IPv4 默认出口网卡" >&2
    exit 1
fi
if [ "$iface" = "lo" ] || [ ! -d "/sys/class/net/$iface/device" ]; then
    echo "[ERROR] 默认出口 $iface 不是可配置的物理网卡" >&2
    exit 1
fi

if tc qdisc replace dev "$iface" root fq; then
    echo "[OK] $iface 已应用 fq qdisc"
else
    echo "[ERROR] $iface 应用 fq qdisc 失败" >&2
    exit 1
fi
configured_interfaces=1

for queue_dir in "/sys/class/net/$iface"/queues/rx-*; do
    [ -d "$queue_dir" ] || continue
    queue=$(basename "$queue_dir")
    if ! echo "$cpu_mask" > "/sys/class/net/$iface/queues/$queue/rps_cpus" 2>/dev/null; then
        echo "[WARN] $iface/$queue RPS CPU 配置不可写，已跳过" >&2
    fi
    if ! echo 2048 > "/sys/class/net/$iface/queues/$queue/rps_flow_cnt" 2>/dev/null; then
        echo "[WARN] $iface/$queue RPS flow count 配置不可写，已跳过" >&2
    fi
done
for queue_dir in "/sys/class/net/$iface"/queues/tx-*; do
    [ -d "$queue_dir" ] || continue
    queue=$(basename "$queue_dir")
    if ! echo "$cpu_mask" > "/sys/class/net/$iface/queues/$queue/xps_cpus" 2>/dev/null; then
        echo "[WARN] $iface/$queue XPS CPU 配置不可写，已跳过" >&2
    fi
done

iface6=$(ip -6 route show default 2>/dev/null | awk 'NR == 1 { for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')
if [ -n "$iface6" ] && [ "$iface6" != "lo" ] && [ -d "/sys/class/net/$iface6/device" ]; then
    if [ "$iface6" != "$iface" ]; then
        if tc qdisc replace dev "$iface6" root fq; then
            echo "[OK] $iface6 已应用 fq qdisc"
            configured_interfaces=$((configured_interfaces + 1))
        else
            echo "[WARN] $iface6 应用 fq qdisc 失败" >&2
        fi
        for queue_dir in "/sys/class/net/$iface6"/queues/rx-*; do
            [ -d "$queue_dir" ] || continue
            queue=$(basename "$queue_dir")
            if ! echo "$cpu_mask" > "/sys/class/net/$iface6/queues/$queue/rps_cpus" 2>/dev/null; then
                echo "[WARN] $iface6/$queue RPS CPU 配置不可写，已跳过" >&2
            fi
            if ! echo 2048 > "/sys/class/net/$iface6/queues/$queue/rps_flow_cnt" 2>/dev/null; then
                echo "[WARN] $iface6/$queue RPS flow count 配置不可写，已跳过" >&2
            fi
        done
        for queue_dir in "/sys/class/net/$iface6"/queues/tx-*; do
            [ -d "$queue_dir" ] || continue
            queue=$(basename "$queue_dir")
            if ! echo "$cpu_mask" > "/sys/class/net/$iface6/queues/$queue/xps_cpus" 2>/dev/null; then
                echo "[WARN] $iface6/$queue XPS CPU 配置不可写，已跳过" >&2
            fi
        done
    fi
fi

echo "[OK] 已为 $configured_interfaces 张物理网卡配置 RPS"
EOF
  write_with_diff '/etc/systemd/system/vpn-network-tuning.service' 0644 NETWORK_SERVICE_CHANGED <<EOF
[Unit]
Description=VPN server network tuning
Wants=network-online.target
After=network-online.target docker.service containerd.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vpn-network-tuning.sh
ExecStartPost=/usr/local/sbin/vpn-reapply-netfilter.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

  if [ "$NETWORK_SERVICE_CHANGED" -eq 1 ] || [ "$DOCKER_DROPIN_CHANGED" -eq 1 ]; then
      systemctl daemon-reload
  fi
  systemctl enable vpn-network-tuning.service
  if systemctl is-active --quiet vpn-network-tuning.service; then
      if [ "$NETWORK_SCRIPT_CHANGED" -eq 1 ] || [ "$NETWORK_SERVICE_CHANGED" -eq 1 ]; then
          systemctl restart vpn-network-tuning.service
      fi
  else
      systemctl start vpn-network-tuning.service
  fi

  echo_info "配置 Systemd 资源限制..."
  mkdir -p /etc/systemd/system.conf.d
  write_with_diff '/etc/systemd/system.conf.d/99-vpn.conf' 0644 SYSTEMD_CONF_CHANGED <<EOF
[Manager]
#DefaultTimeoutStartSec=90s
DefaultTimeoutStopSec=30s
#DefaultRestartSec=100ms
DefaultLimitCORE=0
DefaultLimitNOFILE=1048576
DefaultLimitNPROC=1048576
DefaultTasksMax=1048576
EOF

  echo_info "配置用户级 limits.conf..."
  mkdir -p /etc/security/limits.d
  write_with_diff '/etc/security/limits.d/99-vpn.conf' 0644 LIMITS_CHANGED <<EOF
root     soft   nofile    1000000
root     hard   nofile    1000000
root     soft   nproc     1048576
root     hard   nproc     1048576
root     soft   core      0
root     hard   core      0
root     hard   memlock   65536
root     soft   memlock   65536
* soft   nofile    1000000
* hard   nofile    1000000
* soft   nproc     1048576
* hard   nproc     1048576
* soft   core      0
* hard   core      0
* hard   memlock   65536
* soft   memlock   65536
EOF

  echo_info "优化系统日志 Journald..."
  mkdir -p /etc/systemd/journald.conf.d
  JOURNALD_CHANGED=0
  write_with_diff '/etc/systemd/journald.conf.d/99-vpn.conf' 0644 JOURNALD_CHANGED <<EOF
[Journal]
SystemMaxUse=300M
SystemMaxFileSize=50M
RuntimeMaxUse=30M
RuntimeMaxFileSize=5M
ForwardToSyslog=no
EOF
  if [ "$JOURNALD_CHANGED" -eq 1 ]; then
      systemctl restart systemd-journald
  else
      echo_ok "Journald 配置未变化，无需重启"
  fi

  # 写入 profile
  sed -i '/ulimit -SHn/d' /etc/profile
  sed -i '/ulimit -SHu/d' /etc/profile
  echo "ulimit -SHn 1000000" >>/etc/profile

  # 配置 PAM 模块
  if ! grep -q "pam_limits.so" /etc/pam.d/common-session; then
    echo "session required pam_limits.so" >>/etc/pam.d/common-session
  fi

  systemctl daemon-reload
  echo_ok "系统深度优化已全部应用完成！"
  echo_info "【重要】为了使所有修改（尤其是 Hashsize 和 Systemd 限制）彻底生效，请务必执行：reboot"
}

optimizing_system