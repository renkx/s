#!/usr/bin/env bash
# shellcheck disable=SC2034  # *_CHANGED 变量由 write_with_diff 通过 printf -v 间接赋值

# ==============================================================================
# Linux TCP/IP & Conntrack 高并发深度优化脚本
#
# 脚本功能：
# 1. 深度调优 TCP/IP 内核参数 (针对 Nginx 转发与高并发长连接)
# 2. 优化 nf_conntrack 哈希表性能，解决 Softirq 瓶颈
# 3. 突破 Systemd 与文件句柄限制，支持百万级并发
# 4. 自动配置持久化，确保重启不还原
# 5. 设置 /etc/gai.conf 优先 IPv4（不影响 SmartDNS 与 Xray 自身的解析）
#
# 可选环境变量：
#   LOAD_CONNTRACK=auto|1    默认加载 nf_conntrack，保证 net.netfilter.* 参数本次运行即生效
#   LOAD_CONNTRACK=0         跳过加载 nf_conntrack（net.netfilter.* 参数将无法生效）
#   NF_TIMEOUT_ESTABLISHED   已建立连接的 conntrack 超时秒数，默认 43200（12 小时，全档统一）
#   NF_TIMEOUT_SYN_RECV      nf_conntrack_tcp_timeout_syn_recv，默认 30 秒（半开探测快速回收）
#   NF_TIMEOUT_SYN_SENT      nf_conntrack_tcp_timeout_syn_sent，默认 60 秒
#   NF_TIMEOUT_ICMP          nf_conntrack_icmp_timeout，默认 10 秒
#   NF_TIMEOUT_UDP           nf_conntrack_udp_timeout，默认 15 秒（仅未回应首包）
#   NF_TIMEOUT_UDP_STREAM    nf_conntrack_udp_timeout_stream，默认 300 秒（QUIC/Hysteria 长连接）
# ==============================================================================

set -euo pipefail

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH

# --- 颜色定义 ---
GREEN='\033[0;32m'
RED='\033[0;31m'
CYAN='\033[0;36m'
YELLOW='\033[0;33m'
NC='\033[0m'

echo_info() { echo -e "${CYAN}[INFO]${NC} $1"; }
echo_ok()   { echo -e "${GREEN}[OK]${NC} $1"; }
echo_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
echo_err()  { echo -e "${RED}[ERROR]${NC} $1"; }

# 防止脚本被中断时在 /tmp 残留 mktemp 文件
declare -a TEMP_FILES=()
cleanup_temp_files() {
    local f
    for f in "${TEMP_FILES[@]}"; do
        [ -n "$f" ] && rm -f -- "$f"
    done
}
trap cleanup_temp_files EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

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
      # 备份放在 .bak 后缀下，APT 只读取 .list/.sources，不会重复加载
      if ! cp -a "$file" "$file.bak.$(date +%Y%m%d%H%M%S)"; then
          echo_warn "备份 $file 失败，跳过该文件替换"
          continue
      fi
      if ! sed -i \
        -e 's#https\?://ftp\.sjtu\.edu\.cn/debian#https://mirrors.ustc.edu.cn/debian#g' \
        -e 's#https\?://mirror\.sjtu\.edu\.cn/debian#https://mirrors.ustc.edu.cn/debian#g' \
        -e 's#https\?://mirrors\.sjtu\.edu\.cn/debian#https://mirrors.ustc.edu.cn/debian#g' \
        "$file"; then
          echo_warn "替换 $file 中的失效 APT 源失败，请手动处理"
      fi
    fi
  done
}

# 首次覆盖已有系统配置时，将原始文件保存到固定备份目录（只保留一份，不随重复执行累积）
BACKUP_DIR="/var/backups/renkx"

backup_file_once() {
  local target=$1
  local backup="$BACKUP_DIR/${target#/}"
  [ -f "$target" ] || return 0
  [ -e "$backup" ] && return 0
  if mkdir -p "$(dirname "$backup")" && cp -a -- "$target" "$backup"; then
      echo_info "已备份原文件到: $backup"
  else
      echo_warn "备份原文件失败: $target"
  fi
  return 0
}

write_with_diff() {
  local target=$1
  local mode=$2
  local changed_var=$3
  local temp target_dir
  target_dir=$(dirname "$target")
  mkdir -p "$target_dir"
  # 临时文件放在目标同目录，写好后 chmod + mv 原子替换，避免中途被中断留下半截配置
  temp=$(mktemp "$target_dir/.renkx-write.XXXXXX") || {
      echo_err "无法创建临时文件: $target_dir"
      return 1
  }
  TEMP_FILES+=("$temp")
  cat > "$temp"

  if [ -f "$target" ] && cmp -s "$target" "$temp"; then
      echo_info "$target 内容未变化"
      rm -f -- "$temp"
      return 0
  fi

  if [ -f "$target" ]; then
      echo_info "$target 将发生变化:"
      diff -u "$target" "$temp" || true
      backup_file_once "$target"
  else
      echo_info "新建配置文件: $target"
  fi
  chmod "$mode" "$temp" || {
      echo_err "设置临时文件权限失败: $target"
      rm -f -- "$temp"
      return 1
  }
  if ! mv -f -- "$temp" "$target"; then
      echo_err "原子替换失败: $target"
      rm -f -- "$temp"
      return 1
  fi
  printf -v "$changed_var" 1
}

# systemd 是否作为 PID 1 运行。容器/CI 等非 systemd 环境下，配置文件仍会写入并
# 在重启后生效，但跳过 systemctl/daemon-reload 等运行时命令，避免脚本因命令缺失崩溃。
systemd_running() {
    [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1
}

# 更新 GRUB 配置，优先使用 Debian 的 update-grub
update_grub_config() {
    if command -v update-grub >/dev/null 2>&1; then
        update-grub
    elif command -v grub-mkconfig >/dev/null 2>&1; then
        grub-mkconfig -o /boot/grub/grub.cfg
    else
        return 1
    fi
}

# 文件名需排在 99-sysctl.conf 等常见配置之后，避免开机时被同名项覆盖
SYSCTL_CONF="/etc/sysctl.d/zz-vpn-sysctl.conf"
# 旧版本路径，迁移后删除，避免遗留配置继续被开机加载
LEGACY_SYSCTL_CONF="/etc/sysctl.d/99-optimizing-sysctl.conf"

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
else
    echo_err "无法读取 /etc/os-release，无法识别操作系统"
    if [ "${OPTIMIZE_FORCE:-0}" != "1" ]; then
        echo_err "仅在明确目标机器上设置 OPTIMIZE_FORCE=1 后继续。"
        exit 1
    fi
fi

IP_FORWARD_ENABLED="${IP_FORWARD_ENABLED:-1}"
if [ "$IP_FORWARD_ENABLED" != "0" ] && [ "$IP_FORWARD_ENABLED" != "1" ]; then
    echo_err "IP_FORWARD_ENABLED 只能设置为 0 或 1"
    exit 1
fi

# 获取总物理内存 (MB)，直接读 /proc/meminfo，不依赖 procps 的 free 命令
MEM_MB=$(awk '/^MemTotal:/{print int($2 / 1024)}' /proc/meminfo)

# conntrack 实测每条约 256B（不可回收内核 slab），上限按内存 3~4% 设定：
# 让表先满（仅丢新连接）而不是把小内存机器拖进 OOM；hashsize 固定取 max/4。
if [ "$MEM_MB" -le 600 ]; then
    # 针对 512MB 左右的小内存大带宽 VPS 优化
    echo_info "检测到内存为 ${MEM_MB}MB，采用 [小内存-高带宽] 保守策略..."
    CONNTRACK_MAX="65536"      # 满表约 16MiB (431Mi 的 3.7%)
    TARGET_HASHSIZE="65536"    # 1:1，与 Linux 6.12 自动模式一致（平均链长约 2）
    VM_SWAPPINESS="1"          # 统一策略：尽量保留物理内存，避免文件 swap 抖动；不设 0，保留 OOM 安全网
    VM_DIRTY_RATIO="10"        # 减少脏数据堆积，防止小内存写磁盘时卡死
    VM_DIRTY_BACKGROUND_RATIO="5"
    TCP_BUFFER_MAX="8388608"   # 8MB：小内存机器单连接上限，200ms RTT 下约 320Mbps
    VM_MIN_FREE="16384"        # 预留 16MB 紧急内存
    TCP_MAX_ORPHANS="65536"    # 孤儿 socket 上限，按内存档位不低于内核默认量级
    TCP_MAX_SYN_BACKLOG="4096"
    SOMAXCONN="4096"
    NETDEV_MAX_BACKLOG="16384"
    INOTIFY_MAX_USER_WATCHES="65536"
elif [ "$MEM_MB" -le 2048 ]; then
    # 标准级 VPS (512MB - 2GB) - 通用模式
    echo_info "检测到内存为 ${MEM_MB}MB，使用 [标准性能型] 策略..."
    CONNTRACK_MAX="262144"     # 满表约 64MiB (1936Mi 的 3.3%)
    TARGET_HASHSIZE="262144"   # 1:1
    VM_SWAPPINESS="1"
    VM_DIRTY_RATIO="15"
    VM_DIRTY_BACKGROUND_RATIO="10"
    TCP_BUFFER_MAX="33554432"  # 32MB：适合中等内存和跨洲高 RTT 链路
    VM_MIN_FREE="32768"        # 预留 32MB
    TCP_MAX_ORPHANS="131072"
    TCP_MAX_SYN_BACKLOG="16384"
    SOMAXCONN="16384"
    NETDEV_MAX_BACKLOG="32768"
    INOTIFY_MAX_USER_WATCHES="262144"
else
    # 高性能服务器 (> 2GB) - 极速模式
    echo_info "检测到内存为 ${MEM_MB}MB，使用 [极致性能型] 策略..."
    CONNTRACK_MAX="524288"     # 满表约 128MiB (4GiB 的 3.1%)
    TARGET_HASHSIZE="524288"   # 1:1
    VM_SWAPPINESS="1"          # 所有内存档位统一策略：尽量不用 swap
    VM_DIRTY_RATIO="20"        # 允许更多内存作为磁盘缓存
    VM_DIRTY_BACKGROUND_RATIO="10"
    TCP_BUFFER_MAX="134217728" # 128MB：适合高带宽、长 RTT VPS，不预分配给每条连接
    VM_MIN_FREE="65536"        # 预留 64MB
    TCP_MAX_ORPHANS="262144"
    TCP_MAX_SYN_BACKLOG="65535"
    SOMAXCONN="65535"
    NETDEV_MAX_BACKLOG="65535"
    INOTIFY_MAX_USER_WATCHES="524288"
fi

# 全局 TCP/UDP 内存水位（单位页）：按总内存页数计算（12.5% / 18.75% / 25%），
# 略高于内核默认比例（约 9% / 12% / 18%），避免固定页数在大内存机器上反而低于内核默认值
PAGE_SIZE_BYTES=$(getconf PAGESIZE 2>/dev/null || echo 4096)
case "$PAGE_SIZE_BYTES" in ''|*[!0-9]*) PAGE_SIZE_BYTES=4096 ;; esac
TOTAL_PAGES=$(( MEM_MB * 1024 * 1024 / PAGE_SIZE_BYTES ))
TCP_MEM="$(( TOTAL_PAGES * 125 / 1000 )) $(( TOTAL_PAGES * 1875 / 10000 )) $(( TOTAL_PAGES * 25 / 100 ))"
UDP_MEM="$TCP_MEM"

# RPS 全局 flow 表：单核环境不会启用 RPS，写成 0 避免无谓分配
CPU_COUNT=$(nproc 2>/dev/null || echo 1)
case "$CPU_COUNT" in ''|*[!0-9]*|0) CPU_COUNT=1 ;; esac
RPS_SOCK_FLOW_ENTRIES=65536
if [ "$CPU_COUNT" -le 1 ]; then
    RPS_SOCK_FLOW_ENTRIES=0
fi

# conntrack 超时（主 sysctl 文件与 udev 重应用脚本共用）
# established 全档统一 43200（12h）：避免因小内存档压低空闲超时而误伤无心跳长连接；
# TCPing/扫描已由 nginx preread_timeout 与半开超时处理，无需靠缩短 established；
# 仍可通过环境变量 NF_TIMEOUT_ESTABLISHED 覆盖，配合 vpn-conntrack-check.timer 监控使用率
NF_TIMEOUT_ESTABLISHED="${NF_TIMEOUT_ESTABLISHED:-43200}"
if ! [[ "$NF_TIMEOUT_ESTABLISHED" =~ ^[0-9]+$ ]]; then
    echo_err "NF_TIMEOUT_ESTABLISHED 必须是非负整数，当前值: $NF_TIMEOUT_ESTABLISHED"
    exit 1
fi
# 关闭态超时保持内核默认：丢包链路上迟到 FIN/ACK、半关闭与慢关闭需要足够长的跟踪窗口；
# 抗 TCPing/扫描主要依赖 nginx preread_timeout 与半开超时，不靠压缩关闭态
NF_TIMEOUT_CLOSE_WAIT=60
NF_TIMEOUT_FIN_WAIT=120
NF_TIMEOUT_TIME_WAIT=120
# 半开/探测类条目超时：内核默认 syn_recv=60s / syn_sent=120s / icmp=30s，
# 在高频率探测下会迅速占满小内存 conntrack 表；缩短到 30/60/10s 回收半开条目，
# 不影响已建立的代理连接、DNS(DoT/DoH) 与 QUIC/Hysteria 长连接
NF_TIMEOUT_SYN_RECV="${NF_TIMEOUT_SYN_RECV:-30}"
NF_TIMEOUT_SYN_SENT="${NF_TIMEOUT_SYN_SENT:-60}"
NF_TIMEOUT_ICMP="${NF_TIMEOUT_ICMP:-10}"
# UDP conntrack 超时：默认未回应 15s、已建立流 300s（后者面向 QUIC/Hysteria 中转）
NF_TIMEOUT_UDP="${NF_TIMEOUT_UDP:-15}"
NF_TIMEOUT_UDP_STREAM="${NF_TIMEOUT_UDP_STREAM:-300}"
if ! [[ "$NF_TIMEOUT_SYN_RECV" =~ ^[0-9]+$ && "$NF_TIMEOUT_SYN_SENT" =~ ^[0-9]+$ \
     && "$NF_TIMEOUT_ICMP" =~ ^[0-9]+$ && "$NF_TIMEOUT_UDP" =~ ^[0-9]+$ \
     && "$NF_TIMEOUT_UDP_STREAM" =~ ^[0-9]+$ ]]; then
    echo_err "NF_TIMEOUT_SYN_RECV / SYN_SENT / ICMP / UDP / UDP_STREAM 必须是非负整数"
    exit 1
fi

# --- 核心优化逻辑 ---
# 让 getaddrinfo 优先返回 IPv4：取消注释或修正 precedence 行，缺失时追加；可重复执行
prefer_ipv4_gai() {
  local gai=/etc/gai.conf
  backup_file_once "$gai"
  touch "$gai"
  sed -i -E 's/^[[:space:]]*#?[[:space:]]*precedence[[:space:]]+::ffff:0:0\/96.*$/precedence ::ffff:0:0\/96  100/' "$gai"
  if ! grep -qE '^precedence[[:space:]]+::ffff:0:0/96' "$gai"; then
      echo 'precedence ::ffff:0:0/96  100' >> "$gai"
  fi
  echo_ok "已设置 $gai 为 IPv4 优先（新启动的进程立即生效）"
}

# 回读验证关键内核参数，避免 sysctl -e 静默忽略后误以为已生效
check_sysctl_value() {
  local key=$1
  local expected=$2
  local actual
  actual=$(sysctl -n "$key" 2>/dev/null || true)
  if [ -z "$actual" ]; then
      echo_warn "无法回读内核参数 ${key}（模块未加载或内核不支持，期望 ${expected}）"
      return 1
  fi
  if [ "$actual" != "$expected" ]; then
      echo_warn "内核参数 ${key} 实际为 [${actual}]，期望 [${expected}]，可能被其它配置覆盖"
      return 1
  fi
  return 0
}

append_ipv6_accept_ra_iface() {
  local name=$1 sysctl_name existing
  [ -n "$name" ] || return 0
  [ "$name" = "lo" ] && return 0
  case "$name" in
      *[!a-zA-Z0-9_.:-]*)
          echo_warn "网卡名包含不支持字符，跳过 accept_ra 配置: $name"
          return 0
          ;;
  esac
  if [ "${#IPV6_ACCEPT_RA_IFACES[@]}" -gt 0 ]; then
      for existing in "${IPV6_ACCEPT_RA_IFACES[@]}"; do
          [ "$existing" = "$name" ] && return 0
      done
  fi
  # sysctl 中点号与斜杠是互换的分隔符，网卡名中的点需写成斜杠。
  sysctl_name=${name//./\/}
  IPV6_ACCEPT_RA_IFACES+=("$name")
  IPV6_ACCEPT_RA_KEYS+=("net.ipv6.conf.${sysctl_name}.accept_ra")
}

collect_ipv6_accept_ra_targets() {
  local net_dir="${SYS_CLASS_NET_DIR:-/sys/class/net}"
  local path iface iface_list
  IPV6_ACCEPT_RA_IFACES=()
  IPV6_ACCEPT_RA_KEYS=()

  # 遍历所有现有网卡，不依赖当前是否已有 IPv6 默认路由；lo 无需配置 RA。
  if [ -d "$net_dir" ]; then
      for path in "$net_dir"/*; do
          [ -d "$path" ] || continue
          iface=${path##*/}
          append_ipv6_accept_ra_iface "$iface"
      done
  else
      echo_warn "无法读取 ${net_dir}，将尝试使用 ip 命令枚举 IPv6 网卡"
  fi

  # /sys/class/net 不可用时，回退到默认路由表枚举，确保多路径路由的所有 dev 都被处理。
  if [ "${#IPV6_ACCEPT_RA_IFACES[@]}" -eq 0 ] && command -v ip >/dev/null 2>&1; then
      iface_list=$(ip -6 route show default 2>/dev/null | awk '
          {
              for (i = 1; i < NF; i++) {
                  if ($i == "dev") {
                      print $(i + 1)
                  }
              }
          }
      ' | sort -u)
      while IFS= read -r iface; do
          append_ipv6_accept_ra_iface "$iface"
      done <<< "$iface_list"
  fi

  if [ "${#IPV6_ACCEPT_RA_KEYS[@]}" -eq 0 ]; then
      echo_warn "未枚举到可配置网卡，跳过 IPv6 forwarding/accept_ra 配置，避免清空现有 IPv6 默认路由"
      return 1
  fi

  echo_info "已枚举到 ${#IPV6_ACCEPT_RA_IFACES[@]} 个网卡，将显式设置 accept_ra=2"
  return 0
}

optimizing_system() {
  echo_info "正在开始系统环境检查与组件安装..."
  # 所有 *_CHANGED 变量需预先初始化，避免未变更时 set -u 报错
  SYSCTL_CHANGED=0
  UDEV_CHANGED=0
  MODPROBE_CHANGED=0
  NETFILTER_SCRIPT_CHANGED=0
  NETWORK_SCRIPT_CHANGED=0
  NETWORK_SERVICE_CHANGED=0
  NETWORK_HOOK_CHANGED=0
  CONNTRACK_CHECK_CHANGED=0
  DOCKER_DROPIN_CHANGED=0
  SYSTEMD_CONF_CHANGED=0
  LIMITS_CHANGED=0
  JOURNALD_CHANGED=0
  MODULES_LOAD_CHANGED=0
  GRUB_DROPIN_CHANGED=0
  IPV6_ACCEPT_RA_IFACES=()
  IPV6_ACCEPT_RA_KEYS=()
  IPV6_FORWARD_CONFIGURED=0

  # 更新软件源；网络抖动导致失败时不应中止整脚本，后面的 sysctl 调优不依赖新软件包
  sanitize_apt_sources
  if ! apt_run apt update; then
      echo_warn "apt update 失败，将基于现有软件源继续执行"
  fi

  # 安装必要组件
  # kmod/procps 提供 modprobe、sysctl 等核心命令，缺失时后续步骤无法执行，必须安装成功
  if ! command -v modprobe >/dev/null 2>&1 || ! command -v sysctl >/dev/null 2>&1; then
      apt_run apt -y install kmod procps || {
          echo_err "kmod/procps 安装失败，sysctl/modprobe 不可用，无法继续优化"
          exit 1
      }
  fi
  # iproute2 提供 ip/tc（路由与 qdisc 调优）；psmisc 提供 fuser，用于 APT 锁检测
  if ! command -v ip >/dev/null 2>&1 || ! command -v tc >/dev/null 2>&1 || ! command -v fuser >/dev/null 2>&1; then
      if ! apt_run apt -y install iproute2 psmisc; then
          echo_warn "iproute2/psmisc 安装失败；将跳过依赖 ip/tc/fuser 的可选调优"
      fi
  fi

  # BBR 与 Conntrack 可能是模块，也可能编译进内核；modprobe 在两种情况下都可安全调用
  echo_info "加载 TCP BBR 与 nf_conntrack 内核模块..."
  BBR_AVAILABLE=0
  modprobe tcp_bbr 2>/dev/null || true
  # 提前加载 sch_fq，避免 default_qdisc=fq 在模块不可用时静默失败（BBR 可用但失去 fq pacing）
  modprobe sch_fq 2>/dev/null || true
  # 不能以 modprobe 成功作为查询前提：BBR 编译进内核时 modprobe 会返回失败
  AVAILABLE_CC=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)
  if grep -qw bbr <<< "$AVAILABLE_CC"; then
      BBR_AVAILABLE=1
      echo_ok "BBR 已加载并可用"
  else
      echo_err "BBR 不可用，将保留内核默认拥塞控制"
  fi
  # 默认总是加载 nf_conntrack，不依赖后续是否安装 Docker/防火墙；
  # 这样 net.netfilter.* 参数在本次运行就能生效并回读确认，而非被 sysctl -e 静默忽略
  if [ "${LOAD_CONNTRACK:-auto}" = "0" ]; then
      echo_info "LOAD_CONNTRACK=0，跳过加载 nf_conntrack（net.netfilter.* 参数将无法生效）"
  else
      modprobe nf_conntrack 2>/dev/null || true
  fi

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
  IPV6_FORWARD_CONFIG=""
  if [ "$IP_FORWARD_ENABLED" -eq 1 ]; then
      IP_FORWARD_CONFIG=$(cat <<'FORWARD_EOF'
# 开启 IPv4 转发 (仅 VPN/网关场景需要)
net.ipv4.ip_forward=1
net.ipv4.conf.all.forwarding=1
net.ipv4.conf.default.forwarding=1
FORWARD_EOF
)

      if collect_ipv6_accept_ra_targets; then
          IPV6_ACCEPT_RA_CONFIG=""
          for ipv6_key in "${IPV6_ACCEPT_RA_KEYS[@]}"; do
              if [ -n "$IPV6_ACCEPT_RA_CONFIG" ]; then
                  IPV6_ACCEPT_RA_CONFIG+=$'\n'
              fi
              IPV6_ACCEPT_RA_CONFIG+="${ipv6_key}=2"
          done

          # accept_ra 必须先于 forwarding 写入：开启 forwarding 会清理
          # accept_ra != 2 的网卡上的 IPv6 默认路由。
          IPV6_FORWARD_CONFIG=$(cat <<FORWARD_EOF
# 先配置 accept_ra，再开启 IPv6 forwarding；内核会在 forwarding 开启时
# 清除非 accept_ra=2 网卡的 IPv6 默认路由。开启转发后内核默认忽略 RA，
# SLAAC 环境下设为 2 以保持接收 RA。
net.ipv6.conf.all.accept_ra=2
net.ipv6.conf.default.accept_ra=2
$IPV6_ACCEPT_RA_CONFIG
net.ipv6.conf.all.forwarding=1
net.ipv6.conf.default.forwarding=1
FORWARD_EOF
)
          IPV6_FORWARD_CONFIGURED=1
      else
          echo_warn "IPv6 forwarding/accept_ra 配置已跳过"
      fi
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

# 单个 TSO 包的最小分段数，使用内核默认值 2；仅对单流速率低于约 24Mbps 的流有影响
net.ipv4.tcp_min_tso_segs=2
# 开启 TCP RACK (RFC 8985)
# 6.x 内核的标配。它改变了丢包探测机制，不再只看序号，而是看时间戳。
# 在翻墙这种丢包、乱序严重的链路下，RACK 能让重传极其精准，不误降速
net.ipv4.tcp_recovery=1
# 乱序容忍度 (Reordering Threshold)
# 适度容忍跨境链路乱序，避免对正常乱序误判重传
net.ipv4.tcp_reordering=3
# 开启 RPS 相关的流控制，有助于在多核 CPU 上均匀分发网络压力
net.core.rps_sock_flow_entries=$RPS_SOCK_FLOW_ENTRIES
# 孤儿连接重试次数保持内核默认的 8 次，避免跨境链路短暂丢包时过早丢弃尾部数据
net.ipv4.tcp_orphan_retries=8

# =========================
# Google BBR 专属优化 (关键)
# =========================
$BBR_CONFIG

# =========================
# TCP 缓冲区与内存管理
# =========================
# 注意：单连接上限根据内存动态计算，否则太大会有网络延迟，太小又跑不满带宽；
# 初始接收缓冲默认值保持 131072，不低于内核默认，避免高 RTT 短连接起步窗口反而变小
net.ipv4.tcp_rmem=4096 131072 $TCP_BUFFER_MAX
net.ipv4.tcp_wmem=4096 65536 $TCP_BUFFER_MAX
net.core.rmem_max=$TCP_BUFFER_MAX
net.core.wmem_max=$TCP_BUFFER_MAX
# 全局 TCP 内存水位（单位页，按总内存页数比例计算），配合较大的单连接缓冲上限，
# 避免高并发时过早进入 TCP 内存压力；kernel 在压力区间仍会限制自动调优窗口
net.ipv4.tcp_mem=$TCP_MEM
# 降低缓冲区未发送数据阈值，减少 Bufferbloat 同时兼顾高带宽单流吞吐
net.ipv4.tcp_notsent_lowat=65536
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
# 使用内核默认重传次数：默认 15 次约 924 秒后才判定连接失效，8 次会在跨境链路抖动时过早断开连接
net.ipv4.tcp_retries2=15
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
# 保守重试：翻墙出口丢包时过低可能误判上游或客户端不可达
net.ipv4.tcp_syn_retries=5
net.ipv4.tcp_synack_retries=5
# 加大 SYN 队列，防止握手阶段丢包（按内存档位限制上限，避免洪泛时占过多内核内存）
net.ipv4.tcp_max_syn_backlog=$TCP_MAX_SYN_BACKLOG
# 增加最大孤儿连接数（按内存档位设置，避免大内存机器上固定值 65535 反而低于内核默认）
net.ipv4.tcp_max_orphans=$TCP_MAX_ORPHANS
# 增加 TIME_WAIT 桶大小
net.ipv4.tcp_max_tw_buckets=262144
# 队列满时不要直接 Reset，而是丢弃包让客户端重试 (0)，增加鲁棒性
net.ipv4.tcp_abort_on_overflow=0

# =========================
# 路由与转发
# =========================
$IP_FORWARD_CONFIG

$IPV6_FORWARD_CONFIG

# =========================
# 基础安全加固
# =========================
# rp_filter 使用宽松模式(2)：仍过滤伪造源地址，同时兼容转发场景下的非对称路由
net.ipv4.conf.all.rp_filter=2
net.ipv4.conf.default.rp_filter=2
# 不接受也不发送 ICMP 重定向
net.ipv4.conf.all.accept_redirects=0
net.ipv4.conf.default.accept_redirects=0
net.ipv4.conf.all.send_redirects=0
net.ipv4.conf.default.send_redirects=0
# 拒绝源路由包
net.ipv4.conf.all.accept_source_route=0
net.ipv4.conf.default.accept_source_route=0

# =========================
# UDP & Core 队列 (针对 QUIC/Hysteria)
# =========================
# 网卡设备积压队列（按内存档位限制，避免洪泛时 sk_buff 占用过多内存）
net.core.netdev_max_backlog=$NETDEV_MAX_BACKLOG
# 监听队列上限
net.core.somaxconn=$SOMAXCONN
# UDP 缓冲区下限优化，提升极速传输稳定性
net.ipv4.udp_rmem_min=16384
net.ipv4.udp_wmem_min=16384
# UDP socket 上限沿用上方的 rmem_max/wmem_max，代理进程可按需设置 SO_RCVBUF/SO_SNDBUF
net.core.rmem_default=262144
net.core.wmem_default=262144
# 提高单 socket 控制消息/辅助缓冲上限（旧内核默认约 20KB，新内核默认 128KB）
net.core.optmem_max=262144
# 全局 UDP 内存上限（单位页，按总内存页数比例动态计算），避免大量 QUIC/Hysteria socket 缓冲分配失败
net.ipv4.udp_mem=$UDP_MEM

# =========================
# 连接跟踪 (Conntrack) 调优
# =========================
# 按内存档位设置连接跟踪上限（实测每条约 256B 不可回收内核内存，控制在总内存 3~4%）：
# 让表先满（仅丢新连接）而非把小内存机器拖进 OOM；配合 vpn-conntrack-check.timer 监控使用率
net.netfilter.nf_conntrack_max=$CONNTRACK_MAX
# 建立连接超时：统一 43200（12h），保护无心跳长连接；可被 NF_TIMEOUT_ESTABLISHED 覆盖
net.netfilter.nf_conntrack_tcp_timeout_established=$NF_TIMEOUT_ESTABLISHED
# 缩短半开/探测类条目与中间状态超时，加快回收，避免高频探测打满 conntrack 表
net.netfilter.nf_conntrack_tcp_timeout_syn_recv=$NF_TIMEOUT_SYN_RECV
net.netfilter.nf_conntrack_tcp_timeout_syn_sent=$NF_TIMEOUT_SYN_SENT
net.netfilter.nf_conntrack_icmp_timeout=$NF_TIMEOUT_ICMP
net.netfilter.nf_conntrack_tcp_timeout_close_wait=$NF_TIMEOUT_CLOSE_WAIT
net.netfilter.nf_conntrack_tcp_timeout_fin_wait=$NF_TIMEOUT_FIN_WAIT
net.netfilter.nf_conntrack_tcp_timeout_time_wait=$NF_TIMEOUT_TIME_WAIT
# UDP conntrack 超时：未回应首包快速回收；已建立 UDP 流保持较长超时，避免 QUIC/Hysteria 长连接映射过早过期
net.netfilter.nf_conntrack_udp_timeout=$NF_TIMEOUT_UDP
net.netfilter.nf_conntrack_udp_timeout_stream=$NF_TIMEOUT_UDP_STREAM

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
fs.inotify.max_user_watches=$INOTIFY_MAX_USER_WATCHES
fs.inotify.max_user_instances=8192
fs.inotify.max_queued_events=32768
kernel.pid_max=4194304
# 扩大本地端口范围
net.ipv4.ip_local_port_range=10000 65535
EOF

  # 删除旧路径配置，避免与新文件重复加载
  if [ -f "$LEGACY_SYSCTL_CONF" ]; then
      echo_info "移除旧配置文件: $LEGACY_SYSCTL_CONF"
      rm -f -- "$LEGACY_SYSCTL_CONF" || echo_warn "旧配置文件删除失败: $LEGACY_SYSCTL_CONF"
  fi

  echo_info "应用 sysctl 配置..."
  # 只应用本脚本生成的文件，避免重放其它 sysctl.d 配置引发副作用；
  # -e 忽略旧内核不存在的参数，失败时告警继续，不让单个参数中止后续优化
  if ! sysctl -e -p "$SYSCTL_CONF"; then
      echo_warn "部分 sysctl 参数未生效，请检查上方的报错信息"
  fi

  # 回读关键参数，确认没有被忽略或被其它配置覆盖
  VERIFY_FAILED=0
  if [ "$BBR_AVAILABLE" -eq 1 ]; then
      check_sysctl_value net.ipv4.tcp_congestion_control bbr || VERIFY_FAILED=$((VERIFY_FAILED + 1))
      check_sysctl_value net.core.default_qdisc fq || VERIFY_FAILED=$((VERIFY_FAILED + 1))
  fi
  if [ "$IP_FORWARD_ENABLED" -eq 1 ]; then
      check_sysctl_value net.ipv4.ip_forward 1 || VERIFY_FAILED=$((VERIFY_FAILED + 1))
      if [ "$IPV6_FORWARD_CONFIGURED" -eq 1 ]; then
          check_sysctl_value net.ipv6.conf.all.forwarding 1 || VERIFY_FAILED=$((VERIFY_FAILED + 1))
          check_sysctl_value net.ipv6.conf.default.forwarding 1 || VERIFY_FAILED=$((VERIFY_FAILED + 1))
          check_sysctl_value net.ipv6.conf.all.accept_ra 2 || VERIFY_FAILED=$((VERIFY_FAILED + 1))
          check_sysctl_value net.ipv6.conf.default.accept_ra 2 || VERIFY_FAILED=$((VERIFY_FAILED + 1))
          for ipv6_key in "${IPV6_ACCEPT_RA_KEYS[@]}"; do
              check_sysctl_value "$ipv6_key" 2 || VERIFY_FAILED=$((VERIFY_FAILED + 1))
          done
      fi
  fi
  if [ -d /proc/sys/net/netfilter ]; then
      check_sysctl_value net.netfilter.nf_conntrack_max "$CONNTRACK_MAX" || VERIFY_FAILED=$((VERIFY_FAILED + 1))
      check_sysctl_value net.netfilter.nf_conntrack_tcp_timeout_established "$NF_TIMEOUT_ESTABLISHED" || VERIFY_FAILED=$((VERIFY_FAILED + 1))
      check_sysctl_value net.netfilter.nf_conntrack_tcp_timeout_syn_recv "$NF_TIMEOUT_SYN_RECV" || VERIFY_FAILED=$((VERIFY_FAILED + 1))
      check_sysctl_value net.netfilter.nf_conntrack_tcp_timeout_syn_sent "$NF_TIMEOUT_SYN_SENT" || VERIFY_FAILED=$((VERIFY_FAILED + 1))
      check_sysctl_value net.netfilter.nf_conntrack_icmp_timeout "$NF_TIMEOUT_ICMP" || VERIFY_FAILED=$((VERIFY_FAILED + 1))
      check_sysctl_value net.netfilter.nf_conntrack_udp_timeout "$NF_TIMEOUT_UDP" || VERIFY_FAILED=$((VERIFY_FAILED + 1))
      check_sysctl_value net.netfilter.nf_conntrack_udp_timeout_stream "$NF_TIMEOUT_UDP_STREAM" || VERIFY_FAILED=$((VERIFY_FAILED + 1))
  fi
  check_sysctl_value vm.swappiness "$VM_SWAPPINESS" || VERIFY_FAILED=$((VERIFY_FAILED + 1))
  if [ "$VERIFY_FAILED" -eq 0 ]; then
      echo_ok "关键内核参数回读验证通过"
  else
      echo_warn "有 ${VERIFY_FAILED} 项关键内核参数未按预期生效，请检查上方提示"
  fi

  # ========================================================
  # nf_conntrack 哈希表：hashsize = nf_conntrack_max（1:1，与 Linux 6.12 自动计算一致，平均链长约 2）
  # ========================================================
  echo_info "优化 nf_conntrack 哈希桶大小 (hashsize)..."

  HASHSIZE_PATH=/sys/module/nf_conntrack/parameters/hashsize
  CONNTRACK_BUILTIN=0
  if [ -d /sys/module/nf_conntrack ] && ! grep -q '^nf_conntrack ' /proc/modules 2>/dev/null; then
      CONNTRACK_BUILTIN=1
  fi

  # 尝试立即修改当前环境，并回读确认是否生效（已是目标值时不重复写入，避免无谓触发 hash 表调整）
  if [ -f "$HASHSIZE_PATH" ]; then
      current_hashsize=$(cat "$HASHSIZE_PATH" 2>/dev/null || true)
      if [ "$current_hashsize" = "$TARGET_HASHSIZE" ]; then
          echo_ok "当前 hashsize 已是目标值 $TARGET_HASHSIZE，无需调整"
      elif echo "$TARGET_HASHSIZE" > "$HASHSIZE_PATH" 2>/dev/null && [ "$(cat "$HASHSIZE_PATH" 2>/dev/null || true)" = "$TARGET_HASHSIZE" ]; then
          echo_ok "当前 hashsize 已提升至 $TARGET_HASHSIZE"
      else
          echo_err "当前 hashsize 写入失败或未生效，将在重启或模块重新加载时应用"
      fi
  fi

  # 永久写入模块配置（仅对 modprobe 动态加载的模块生效）
  mkdir -p /etc/modprobe.d
  write_with_diff '/etc/modprobe.d/nf_conntrack.conf' 0644 MODPROBE_CHANGED <<EOF
options nf_conntrack hashsize=$TARGET_HASHSIZE
EOF
  echo_ok "已写入 hashsize 模块持久化配置"

  # 内核内置 nf_conntrack 时 modprobe options 不生效，需要通过 GRUB 启动参数持久化
  if [ "$CONNTRACK_BUILTIN" -eq 1 ]; then
      if [ -f /etc/default/grub ] && { command -v update-grub >/dev/null 2>&1 || command -v grub-mkconfig >/dev/null 2>&1; }; then
          # 用户手动配置过 nf_conntrack.hashsize 时不覆盖，只跳过（排除本脚本自己的 drop-in）
          GRUB_PARAM_EXISTS=0
          if grep -q 'nf_conntrack\.hashsize' /etc/default/grub 2>/dev/null; then
              GRUB_PARAM_EXISTS=1
          fi
          for GRUB_CFG in /etc/default/grub.d/*.cfg; do
              [ -f "$GRUB_CFG" ] || continue
              if [[ "$GRUB_CFG" == */99-vpn-conntrack.cfg ]]; then
                  continue
              fi
              if grep -q 'nf_conntrack\.hashsize' "$GRUB_CFG" 2>/dev/null; then
                  GRUB_PARAM_EXISTS=1
              fi
          done

          GRUB_NEED_UPDATE=0
          GRUB_UPDATE_OK=1
          if [ "$GRUB_PARAM_EXISTS" -eq 1 ]; then
              echo_info "GRUB 配置中已存在 nf_conntrack.hashsize 启动参数，跳过写入"
          else
              mkdir -p /etc/default/grub.d
              write_with_diff '/etc/default/grub.d/99-vpn-conntrack.cfg' 0644 GRUB_DROPIN_CHANGED <<EOF
GRUB_CMDLINE_LINUX="\${GRUB_CMDLINE_LINUX:-} nf_conntrack.hashsize=$TARGET_HASHSIZE"
EOF
              if [ "$GRUB_DROPIN_CHANGED" -eq 1 ]; then
                  GRUB_NEED_UPDATE=1
                  if update_grub_config >/dev/null 2>&1; then
                      GRUB_UPDATE_OK=1
                  else
                      GRUB_UPDATE_OK=0
                      echo_warn "GRUB 更新失败，请手动运行 update-grub（查看错误输出）使 hashsize 启动参数生效"
                  fi
              else
                  echo_ok "GRUB hashsize 启动参数未变化，校验当前 grub.cfg"
              fi
          fi

          # 只要 nf_conntrack 是内核内置模块，每次执行都回读 grub.cfg 确认参数实际存在
          # （包括 drop-in 未变化、或手动配置了参数的情况），防止 grub.cfg 被外部覆盖后无提醒
          if [ "$GRUB_UPDATE_OK" -eq 1 ]; then
              if grep -qsE "(^|[[:space:]\"'])nf_conntrack\.hashsize=${TARGET_HASHSIZE}([[:space:]\"']|$)" /boot/grub/grub.cfg; then
                  if [ "$GRUB_NEED_UPDATE" -eq 1 ]; then
                      echo_ok "已更新 GRUB，重启后 nf_conntrack.hashsize=$TARGET_HASHSIZE 生效"
                  else
                      echo_ok "已确认 /boot/grub/grub.cfg 含 nf_conntrack.hashsize=$TARGET_HASHSIZE"
                  fi
              else
                  echo_warn "未在 /boot/grub/grub.cfg 中确认到 nf_conntrack.hashsize=$TARGET_HASHSIZE；请检查 GRUB 是否加载 /etc/default/grub.d/*.cfg，必要时运行 update-grub 或手动写入 GRUB_CMDLINE_LINUX 后重试"
              fi
          fi
      else
          echo_warn "nf_conntrack 为内核内置模块，modprobe 配置不会生效；请在 GRUB_CMDLINE_LINUX 中加入 nf_conntrack.hashsize=$TARGET_HASHSIZE 后重启"
      fi
  fi

  # 开机由 systemd-modules-load 先加载模块，systemd-sysctl 随后应用 net.netfilter.*，
  # 避免启动顺序问题导致 net.netfilter.* 在模块加载前被忽略
  if [ "${LOAD_CONNTRACK:-auto}" != "0" ]; then
      mkdir -p /etc/modules-load.d
      write_with_diff '/etc/modules-load.d/vpn-nf_conntrack.conf' 0644 MODULES_LOAD_CHANGED <<'EOF'
nf_conntrack
EOF
      echo_ok "已配置开机自动加载 nf_conntrack"
  elif [ -f /etc/modules-load.d/vpn-nf_conntrack.conf ]; then
      rm -f -- /etc/modules-load.d/vpn-nf_conntrack.conf || echo_warn "无法移除开机自动加载配置"
      echo_info "LOAD_CONNTRACK=0，已移除 nf_conntrack 开机自动加载配置"
  fi

  write_with_diff '/usr/local/sbin/vpn-reapply-netfilter.sh' 0755 NETFILTER_SCRIPT_CHANGED <<EOF
#!/usr/bin/env bash
set -u

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH

CONNTRACK_MAX="$CONNTRACK_MAX"
TARGET_HASHSIZE="$TARGET_HASHSIZE"

if [ -d /proc/sys/net/netfilter ]; then
    sysctl -w net.netfilter.nf_conntrack_max="\$CONNTRACK_MAX" >/dev/null 2>&1 || true
    sysctl -w net.netfilter.nf_conntrack_tcp_timeout_established=$NF_TIMEOUT_ESTABLISHED >/dev/null 2>&1 || true
    sysctl -w net.netfilter.nf_conntrack_tcp_timeout_syn_recv=$NF_TIMEOUT_SYN_RECV >/dev/null 2>&1 || true
    sysctl -w net.netfilter.nf_conntrack_tcp_timeout_syn_sent=$NF_TIMEOUT_SYN_SENT >/dev/null 2>&1 || true
    sysctl -w net.netfilter.nf_conntrack_icmp_timeout=$NF_TIMEOUT_ICMP >/dev/null 2>&1 || true
    sysctl -w net.netfilter.nf_conntrack_tcp_timeout_close_wait=$NF_TIMEOUT_CLOSE_WAIT >/dev/null 2>&1 || true
    sysctl -w net.netfilter.nf_conntrack_tcp_timeout_fin_wait=$NF_TIMEOUT_FIN_WAIT >/dev/null 2>&1 || true
    sysctl -w net.netfilter.nf_conntrack_tcp_timeout_time_wait=$NF_TIMEOUT_TIME_WAIT >/dev/null 2>&1 || true
    sysctl -w net.netfilter.nf_conntrack_udp_timeout=$NF_TIMEOUT_UDP >/dev/null 2>&1 || true
    sysctl -w net.netfilter.nf_conntrack_udp_timeout_stream=$NF_TIMEOUT_UDP_STREAM >/dev/null 2>&1 || true
fi

if [ -f /sys/module/nf_conntrack/parameters/hashsize ]; then
    current_hashsize=\$(cat /sys/module/nf_conntrack/parameters/hashsize 2>/dev/null || true)
    if [ "\$current_hashsize" != "\$TARGET_HASHSIZE" ]; then
        echo "\$TARGET_HASHSIZE" > /sys/module/nf_conntrack/parameters/hashsize 2>/dev/null || true
    fi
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
      if udevadm control --reload-rules 2>/dev/null; then
          echo_ok "udev 规则已重载"
          if [ -d /sys/module/nf_conntrack ]; then
              udevadm trigger --action=add --subsystem-match=module /sys/module/nf_conntrack 2>/dev/null || true
              echo_ok "已触发 nf_conntrack 模块规则重新应用"
          fi
      else
          echo_err "udev daemon 未运行，规则重载失败；配置文件已写入，重启后生效"
      fi
  elif [ "$UDEV_CHANGED" -eq 1 ]; then
      echo_err "未找到 udevadm，udev 规则将在下次重启后生效"
  else
      echo_ok "udev 规则未变化，无需重载"
  fi

  # 无论当前是否安装 Docker 都写入；docker.service 不存在时 systemd 会忽略该 drop-in，便于之后安装 Docker 直接生效
  mkdir -p /etc/systemd/system/docker.service.d
  write_with_diff '/etc/systemd/system/docker.service.d/99-vpn-netfilter.conf' 0644 DOCKER_DROPIN_CHANGED <<'EOF'
[Service]
ExecStartPost=/usr/local/sbin/vpn-reapply-netfilter.sh
EOF
  echo_ok "Docker 启动后 conntrack 重应用钩子已配置"

  echo_info "配置 nf_conntrack 使用率定时监控..."
  write_with_diff '/usr/local/sbin/vpn-conntrack-check.sh' 0755 CONNTRACK_CHECK_CHANGED <<'EOF'
#!/usr/bin/env bash
set -u

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH

COUNT_FILE=/proc/sys/net/netfilter/nf_conntrack_count
MAX_FILE=/proc/sys/net/netfilter/nf_conntrack_max
WARN_PERCENT="${CONNTRACK_WARN_PERCENT:-80}"

[ -r "$COUNT_FILE" ] && [ -r "$MAX_FILE" ] || exit 0
count=$(cat "$COUNT_FILE" 2>/dev/null || echo 0)
max=$(cat "$MAX_FILE" 2>/dev/null || echo 0)
case "$count" in ''|*[!0-9]*) exit 0 ;; esac
case "$max" in ''|*[!0-9]*) exit 0 ;; esac
[ "$max" -gt 0 ] || exit 0
case "$WARN_PERCENT" in ''|*[!0-9]*) WARN_PERCENT=80 ;; esac

percent=$((count * 100 / max))
if [ "$percent" -ge "$WARN_PERCENT" ]; then
    msg="nf_conntrack 使用率 ${percent}% (${count}/${max})，超过告警阈值 ${WARN_PERCENT}%，注意 table full 丢包风险"
    echo "[WARN] $msg"
    if command -v logger >/dev/null 2>&1; then
        logger -t vpn-conntrack -p daemon.warning "$msg" 2>/dev/null || true
    fi
fi
exit 0
EOF
  write_with_diff '/etc/systemd/system/vpn-conntrack-check.service' 0644 CONNTRACK_CHECK_CHANGED <<'EOF'
[Unit]
Description=Check nf_conntrack table usage

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vpn-conntrack-check.sh
EOF
  write_with_diff '/etc/systemd/system/vpn-conntrack-check.timer' 0644 CONNTRACK_CHECK_CHANGED <<'EOF'
[Unit]
Description=Periodically check nf_conntrack table usage

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
AccuracySec=30s
Persistent=false

[Install]
WantedBy=timers.target
EOF
  echo_ok "conntrack 使用率监控已配置（每 5 分钟检查，默认阈值 80%，journalctl -u vpn-conntrack-check.service 查看告警）"

  echo_info "配置物理网卡 fq qdisc 与 RPS..."
  write_with_diff '/usr/local/sbin/vpn-network-tuning.sh' 0755 NETWORK_SCRIPT_CHANGED <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH

# 网卡创建/重建可能发生在启动 sysctl 之后，这里补写 accept_ra=2。
# 直接写 /proc 使用真实网卡名（点号不转斜杠），网卡不存在时忽略。
PROC_SYS_NET_DIR="${PROC_SYS_NET_DIR:-/proc/sys/net}"
SYS_CLASS_NET_DIR="${SYS_CLASS_NET_DIR:-/sys/class/net}"
apply_ipv6_accept_ra() {
    local net_dir="$SYS_CLASS_NET_DIR" path name
    [ -d "$net_dir" ] || return 0
    if [ ! -r "$PROC_SYS_NET_DIR/ipv6/conf/all/forwarding" ]; then
        return 0
    fi
    [ "$(cat "$PROC_SYS_NET_DIR/ipv6/conf/all/forwarding" 2>/dev/null || true)" = "1" ] || return 0
    for path in "$net_dir"/*; do
        [ -d "$path" ] || continue
        name=${path##*/}
        [ "$name" = "lo" ] && continue
        case "$name" in
            *[!a-zA-Z0-9_.:-]*) continue ;;
        esac
        printf '2\n' > "$PROC_SYS_NET_DIR/ipv6/conf/${name}/accept_ra" 2>/dev/null || true
    done
}

apply_ipv6_accept_ra

for required_cmd in ip tc nproc; do
    if ! command -v "$required_cmd" >/dev/null 2>&1; then
        echo "[ERROR] 缺少依赖命令: $required_cmd（请安装 iproute2/coreutils）" >&2
        exit 1
    fi
done

# 并发执行保护：网络事件钩子与 systemd 服务可能同时触发，拿不到锁直接跳过
lock_file="/run/vpn-network-tuning.lock"
if [ ! -d /run ]; then
    lock_file="/tmp/vpn-network-tuning.lock"
fi
if command -v flock >/dev/null 2>&1; then
    if { exec 9>"$lock_file"; } 2>/dev/null; then
        if ! flock -n 9; then
            echo "[INFO] 已有网络调优实例在运行，跳过本次执行"
            exit 0
        fi
    fi
fi

# 与 rps_sock_flow_entries 保持一致，各队列 rps_flow_cnt 之和不超过该值
SOCK_FLOW_ENTRIES=65536

# 生成 RPS/XPS 的 CPU 掩码：CPU0 留给系统/中断处理，只置位 CPU1..N-1
build_cpu_mask() {
    local count=$1
    local mask="" remaining top
    if [ "$count" -le 1 ]; then
        return 1
    fi
    if [ "$count" -ge 4 ]; then
        # 低 4 位仅置位 CPU1-3（bit0 留空），即 0xe
        mask="e"
        remaining=$((count - 4))
    elif [ "$count" -eq 2 ]; then
        echo "2"
        return 0
    else
        echo "6"
        return 0
    fi
    while [ "$remaining" -gt 0 ]; do
        if [ "$remaining" -ge 4 ]; then
            mask="f${mask}"
            remaining=$((remaining - 4))
        else
            case "$remaining" in
                1) top="1" ;;
                2) top="3" ;;
                *) top="7" ;;
            esac
            mask="${top}${mask}"
            remaining=0
        fi
    done
    echo "$mask"
    return 0
}

# 将 CPU 编号列表转换为十六进制 CPU 掩码（逐 nibble 构造，避免大核数下的位移溢出）
build_mask_from_cpus() {
    local max_cpu=0 cpu top_nibble i nibble bit_offset bit mask=""
    for cpu in "$@"; do
        if [ "$cpu" -gt "$max_cpu" ]; then
            max_cpu=$cpu
        fi
    done
    top_nibble=$(( max_cpu / 4 ))
    for ((i = top_nibble; i >= 0; i--)); do
        nibble=0
        for cpu in "$@"; do
            if [ "$cpu" -ge "$(( i * 4 ))" ] && [ "$cpu" -lt "$(( i * 4 + 4 ))" ]; then
                bit_offset=$(( cpu - i * 4 ))
                case "$bit_offset" in
                    0) bit=1 ;;
                    1) bit=2 ;;
                    2) bit=4 ;;
                    *) bit=8 ;;
                esac
                nibble=$(( nibble | bit ))
            fi
        done
        printf -v nibble '%x' "$nibble"
        mask="${mask}${nibble}"
    done
    while [ "${#mask}" -gt 1 ] && [ "${mask#0}" != "$mask" ]; do
        mask=${mask#0}
    done
    echo "${mask:-0}"
}

cpu_count=$(nproc)
cpu_mask=""
if [ "$cpu_count" -gt 1 ]; then
    cpu_mask=$(build_cpu_mask "$cpu_count" 2>/dev/null || true)
fi

is_physical_iface() {
    local iface=$1
    [ -n "$iface" ] && [ "$iface" != "lo" ] && [ -d "/sys/class/net/$iface/device" ]
}

default_iface() {
    ip "$1" route show default 2>/dev/null | awk 'NR == 1 { for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }'
}

# 解析默认出口对应的物理网卡：vlan/bond/bridge 等虚拟接口通过 lower_* 递归找到底层物理网卡
resolve_physical_ifaces() {
    local iface=$1
    local lower target

    if is_physical_iface "$iface"; then
        echo "$iface"
        return 0
    fi

    for lower in "/sys/class/net/$iface"/lower_*; do
        [ -e "$lower" ] || continue
        target=$(readlink -f "$lower" 2>/dev/null || true)
        target=${target##*/}
        if [ -n "$target" ] && [ "$target" != "$iface" ]; then
            resolve_physical_ifaces "$target"
        fi
    done
}

apply_fq_qdisc() {
    local iface=$1
    local tx_count=$2
    local root_qdisc parent_prefix="" scanned=0 replaced=0 fq_count=0 parent_idx
    local item action parent qdisc_items

    root_qdisc=$(tc qdisc show dev "$iface" root 2>/dev/null | awk 'NR == 1 { print $2 }')

    # 多队列网卡的根不是 mq（例如旧版脚本已替换为单个 root fq）时恢复 mq 根，
    # 避免所有 TX 队列共享同一把 qdisc 锁
    if [ "$tx_count" -gt 1 ] && [ "$root_qdisc" != "mq" ]; then
        if tc qdisc replace dev "$iface" root handle 1: mq 2>/dev/null; then
            root_qdisc="mq"
            parent_prefix="1:"
        else
            echo "[WARN] $iface 恢复 mq 根失败，继续使用现有 qdisc" >&2
        fi
    fi

    if [ "$root_qdisc" = "mq" ]; then
        # 保留 mq 根，只把还不是 fq 的 TX 队列子 qdisc 切换为 fq（BBR + 每队列 fq），重复执行幂等
        qdisc_items=$(tc qdisc show dev "$iface" 2>/dev/null | awk '
            $1 == "qdisc" {
                type = $2
                parent = ""
                for (i = 1; i < NF; i++) {
                    if ($i == "parent") parent = $(i + 1)
                }
                if (parent ~ /^(:|[0-9]+:)[0-9]+$/) {
                    print (type == "fq" ? "skip" : "replace") "|" parent
                }
            }
        ')
        for item in $qdisc_items; do
            [ -n "$item" ] || continue
            action=${item%%|*}
            parent=${item#*|}
            scanned=$((scanned + 1))
            if [ "$action" = "skip" ]; then
                fq_count=$((fq_count + 1))
                continue
            fi
            if ! tc qdisc replace dev "$iface" parent "$parent" fq; then
                echo "[WARN] $iface 队列 $parent 应用 fq 失败" >&2
                return 1
            fi
            replaced=$((replaced + 1))
        done

        # 兜底：解析不到现有子队列 qdisc 时，按 TX 队列序号处理
        if [ "$scanned" -eq 0 ]; then
            if [ -z "$parent_prefix" ]; then
                parent_prefix=":"
            fi
            for ((parent_idx = 1; parent_idx <= tx_count; parent_idx++)); do
                scanned=$((scanned + 1))
                if ! tc qdisc replace dev "$iface" parent "${parent_prefix}${parent_idx}" fq; then
                    echo "[WARN] $iface 队列 ${parent_prefix}${parent_idx} 应用 fq 失败" >&2
                    return 1
                fi
                replaced=$((replaced + 1))
            done
        fi

        if [ "$scanned" -eq 0 ]; then
            echo "[WARN] $iface 为 mq 根但没有可配置的 TX 队列" >&2
            return 1
        fi
        echo "[OK] $iface 已保留 mq 根（${fq_count} 个队列已是 fq，本次切换 ${replaced} 个）"
        return 0
    fi

    if [ "$root_qdisc" = "fq" ]; then
        echo "[OK] $iface 已使用 root fq qdisc"
        return 0
    fi

    if ! tc qdisc replace dev "$iface" root fq; then
        echo "[WARN] $iface 应用 fq qdisc 失败" >&2
        return 1
    fi
    echo "[OK] $iface 已应用 root fq qdisc"
    return 0
}

tune_iface() {
    local iface=$1
    local dir queue rx_count flow_cnt
    local tx_queue_count available_cpus queue_index cpu_bits xps_mask cpu
    local rx_dirs=() tx_dirs=()

    for dir in "/sys/class/net/$iface"/queues/rx-*; do
        if [ -d "$dir" ]; then rx_dirs+=("$dir"); fi
    done
    for dir in "/sys/class/net/$iface"/queues/tx-*; do
        if [ -d "$dir" ]; then tx_dirs+=("$dir"); fi
    done

    if ! apply_fq_qdisc "$iface" "${#tx_dirs[@]}"; then
        echo "[WARN] $iface fq qdisc 配置失败，继续配置 RPS/XPS" >&2
    fi

    rx_count=${#rx_dirs[@]}
    local rx_queue_count=$rx_count
    if [ "$rx_count" -eq 0 ]; then rx_count=1; fi
    flow_cnt=$((SOCK_FLOW_ENTRIES / rx_count))

    if [ -z "$cpu_mask" ]; then
        # 单核环境不启用软件 RPS/XPS，并清理旧配置可能遗留的掩码
        for dir in "${rx_dirs[@]}"; do
            queue=$(basename "$dir")
            { echo 0 > "$dir/rps_cpus"; } 2>/dev/null || echo "[WARN] $iface/$queue RPS CPU 配置不可写，已跳过" >&2
        done
        for dir in "${tx_dirs[@]}"; do
            queue=$(basename "$dir")
            { echo 0 > "$dir/xps_cpus"; } 2>/dev/null || echo "[WARN] $iface/$queue XPS CPU 配置不可写，已跳过" >&2
        done
        echo "[OK] $iface 单核环境，跳过 RPS/XPS 配置"
    else
        # 仅当硬件 RX 队列少于 CPU 数时启用 RPS；否则硬件 RSS 已分发，RPS 只会增加软中断开销
        if [ "$rx_queue_count" -gt 0 ] && [ "$rx_count" -lt "$cpu_count" ]; then
            for dir in "${rx_dirs[@]}"; do
                queue=$(basename "$dir")
                if ! { echo "$cpu_mask" > "$dir/rps_cpus"; } 2>/dev/null; then
                    echo "[WARN] $iface/$queue RPS CPU 配置不可写，已跳过" >&2
                fi
                if ! { echo "$flow_cnt" > "$dir/rps_flow_cnt"; } 2>/dev/null; then
                    echo "[WARN] $iface/$queue RPS flow count 配置不可写，已跳过" >&2
                fi
            done
            echo "[OK] $iface 已为 ${rx_queue_count} 个 RX 队列启用 RPS（CPU 掩码 ${cpu_mask}）"
        elif [ "$rx_queue_count" -eq 0 ]; then
            echo "[WARN] $iface 未找到 RX 队列，跳过 RPS" >&2
        else
            # 跳过 RPS 时清理旧配置可能遗留的 rps_cpus，确保关闭软件 RPS、保留硬件 RSS
            for dir in "${rx_dirs[@]}"; do
                queue=$(basename "$dir")
                if ! { echo 0 > "$dir/rps_cpus"; } 2>/dev/null; then
                    echo "[WARN] $iface/$queue RPS CPU 配置不可写，已跳过" >&2
                fi
            done
            echo "[OK] $iface RX 队列数 ${rx_queue_count} >= CPU 数 ${cpu_count}，跳过 RPS（保留硬件 RSS，已关闭软件 RPS）"
        fi

        tx_queue_count=${#tx_dirs[@]}
        available_cpus=$((cpu_count - 1))
        if [ "$tx_queue_count" -le 1 ] || [ "$tx_queue_count" -gt "$available_cpus" ]; then
            for dir in "${tx_dirs[@]}"; do
                queue=$(basename "$dir")
                { echo 0 > "$dir/xps_cpus"; } 2>/dev/null || echo "[WARN] $iface/$queue XPS CPU 配置不可写，已跳过" >&2
            done
            echo "[OK] $iface TX 队列数 ${tx_queue_count}（可用 CPU ${available_cpus}），不适合静态 XPS 绑定，已关闭 XPS"
        else
            # 按 TX 队列编号把 CPU1..N-1 轮询分配成互斥掩码，避免所有队列共用全 CPU 掩码
            for dir in "${tx_dirs[@]}"; do
                queue=$(basename "$dir")
                queue_index=${queue#tx-}
                cpu_bits=""
                for ((cpu = 1; cpu < cpu_count; cpu++)); do
                    if [ "$(( (cpu - 1) % tx_queue_count ))" -eq "$queue_index" ]; then
                        cpu_bits="${cpu_bits} ${cpu}"
                    fi
                done
                xps_mask=$(build_mask_from_cpus $cpu_bits)
                if ! { echo "${xps_mask:-0}" > "$dir/xps_cpus"; } 2>/dev/null; then
                    echo "[WARN] $iface/$queue XPS CPU 配置不可写，已跳过" >&2
                fi
            done
            echo "[OK] $iface 已为 ${tx_queue_count} 个 TX 队列分配互斥 XPS CPU 掩码"
        fi
    fi
    return 0
}

iface4=$(default_iface -4)
iface6=$(default_iface -6)
if [ "$iface6" = "$iface4" ]; then
    iface6=""
fi
if [ -z "$iface4" ] && [ -z "$iface6" ]; then
    echo "[ERROR] 未找到 IPv4/IPv6 默认出口网卡" >&2
    exit 1
fi

# 默认出口可能是 bond/bridge/VLAN/tun 等虚拟接口：解析到底层物理网卡；
# 无法解析（如 tun/wireguard）时退化为遍历所有物理网卡，避免只告警不调优
target_ifaces=""
need_fallback=0
for src_iface in "$iface4" "$iface6"; do
    [ -n "$src_iface" ] || continue
    resolved=$(resolve_physical_ifaces "$src_iface" | awk 'NF && !seen[$0]++')
    if [ -n "$resolved" ]; then
        target_ifaces="${target_ifaces}${resolved}
"
    else
        echo "[WARN] 默认出口 $src_iface 未解析到物理网卡，将遍历所有物理网卡" >&2
        need_fallback=1
    fi
done

if [ "$need_fallback" -eq 1 ] || [ -z "$target_ifaces" ]; then
    for net_dir in /sys/class/net/*; do
        [ -d "$net_dir/device" ] || continue
        target_ifaces="${target_ifaces}${net_dir##*/}
"
    done
fi
target_ifaces=$(printf '%s' "$target_ifaces" | awk 'NF && !seen[$0]++')

if [ -z "$target_ifaces" ]; then
    echo "[WARN] 未找到可调优的物理网卡，跳过 qdisc/RPS 配置" >&2
    exit 0
fi

configured=0
for iface in $target_ifaces; do
    if ! is_physical_iface "$iface"; then
        echo "[WARN] $iface 不是可配置的物理网卡，已跳过" >&2
        continue
    fi
    if tune_iface "$iface"; then
        configured=$((configured + 1))
    fi
done

echo "[OK] 已为 $configured 张物理网卡配置 qdisc/RPS/XPS"
EOF
  write_with_diff '/etc/systemd/system/vpn-network-tuning.service' 0644 NETWORK_SERVICE_CHANGED <<EOF
[Unit]
Description=VPN server network tuning
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vpn-network-tuning.sh
ExecStartPost=/usr/local/sbin/vpn-reapply-netfilter.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF


  # 网卡重建、netplan apply、驱动重载后由各网络管理器的 up/routable 事件重新应用调优
  echo_info "配置网络事件钩子（网卡重建/驱动重载后自动重新应用调优）..."
  write_with_diff '/etc/network/if-up.d/90-vpn-network-tuning' 0755 NETWORK_HOOK_CHANGED <<'EOF'
#!/bin/sh
[ -x /usr/local/sbin/vpn-network-tuning.sh ] || exit 0
/usr/local/sbin/vpn-network-tuning.sh >/dev/null 2>&1 || true
exit 0
EOF
  write_with_diff '/etc/NetworkManager/dispatcher.d/90-vpn-network-tuning' 0755 NETWORK_HOOK_CHANGED <<'EOF'
#!/bin/sh
case "${2:-}" in
    up|dhcp4-change|dhcp6-change|connectivity-change) ;;
    *) exit 0 ;;
esac
[ -x /usr/local/sbin/vpn-network-tuning.sh ] || exit 0
/usr/local/sbin/vpn-network-tuning.sh >/dev/null 2>&1 || true
exit 0
EOF
  write_with_diff '/etc/networkd-dispatcher/routable.d/50-vpn-network-tuning' 0755 NETWORK_HOOK_CHANGED <<'EOF'
#!/bin/sh
[ -x /usr/local/sbin/vpn-network-tuning.sh ] || exit 0
/usr/local/sbin/vpn-network-tuning.sh >/dev/null 2>&1 || true
exit 0
EOF
  echo_ok "网络事件钩子已配置（ifupdown / NetworkManager / networkd-dispatcher）"

  if ! systemd_running; then
      echo_err "非 systemd 运行环境（容器/CI），跳过网络调优服务与 conntrack 监控定时器的启用和启动；unit 文件已写入，重启进入 systemd 后生效"
  else
      if [ "$NETWORK_SERVICE_CHANGED" -eq 1 ] || [ "$DOCKER_DROPIN_CHANGED" -eq 1 ] || [ "$CONNTRACK_CHECK_CHANGED" -eq 1 ]; then
          systemctl daemon-reload || echo_err "systemctl daemon-reload 失败（稍后重启仍会加载 unit 文件）"
      fi
      systemctl enable vpn-network-tuning.service || echo_err "vpn-network-tuning.service 启用失败"
      systemctl enable vpn-conntrack-check.timer || echo_err "vpn-conntrack-check.timer 启用失败"
      if [ "$CONNTRACK_CHECK_CHANGED" -eq 1 ] || ! systemctl is-active --quiet vpn-conntrack-check.timer; then
          if systemctl restart vpn-conntrack-check.timer; then
              echo_ok "conntrack 监控定时器已启动"
          else
              echo_err "vpn-conntrack-check.timer 启动失败（查看: journalctl -u vpn-conntrack-check.timer）"
          fi
      fi
      # 网卡或脚本变化时重启；服务未运行时也启动。失败只告警，不中断整体优化
      if [ "$NETWORK_SCRIPT_CHANGED" -eq 1 ] || [ "$NETWORK_SERVICE_CHANGED" -eq 1 ] || [ "$NETWORK_HOOK_CHANGED" -eq 1 ] || ! systemctl is-active --quiet vpn-network-tuning.service; then
          if systemctl restart vpn-network-tuning.service; then
              echo_ok "网络调优服务已应用"
          else
              echo_err "网络调优服务启动失败，已跳过（查看: journalctl -u vpn-network-tuning.service）"
          fi
      else
          echo_ok "网络调优服务未变化，保持运行"
      fi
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
  write_with_diff '/etc/systemd/journald.conf.d/99-vpn.conf' 0644 JOURNALD_CHANGED <<EOF
[Journal]
SystemMaxUse=300M
SystemMaxFileSize=50M
RuntimeMaxUse=30M
RuntimeMaxFileSize=5M
ForwardToSyslog=no
EOF
  if [ "$JOURNALD_CHANGED" -eq 1 ]; then
      if systemd_running; then
          systemctl restart systemd-journald || echo_err "systemd-journald 重启失败，配置将在下次重启后生效"
      else
          echo_err "非 systemd 运行环境，Journald 配置已写入，重启后生效"
      fi
  else
      echo_ok "Journald 配置未变化，无需重启"
  fi

  echo_info "设置地址选择优先 IPv4 (/etc/gai.conf)..."
  prefer_ipv4_gai

  # 清理旧版本写入 /etc/profile 的 ulimit 行；资源限制已由 limits.d 和 pam_limits 提供，不再追加
  if [ -f /etc/profile ]; then
      backup_file_once /etc/profile
      sed -i '/ulimit -SHn/d' /etc/profile || echo_warn "清理 /etc/profile 中的旧 ulimit 行失败"
      sed -i '/ulimit -SHu/d' /etc/profile || echo_warn "清理 /etc/profile 中的旧 ulimit 行失败"
  fi

  # 仅在缺失时补充 PAM limits 模块（Debian 默认已包含）
  if [ -f /etc/pam.d/common-session ] && ! grep -q "pam_limits.so" /etc/pam.d/common-session; then
    echo "session required pam_limits.so" >>/etc/pam.d/common-session
  fi

  # system.conf.d 的 DefaultLimit* 需要 daemon-reexec 才能生效，daemon-reload 不够
  if systemd_running; then
      if [ "$SYSTEMD_CONF_CHANGED" -eq 1 ]; then
          systemctl daemon-reexec || echo_err "systemctl daemon-reexec 失败，资源限制将在下次重启后生效"
          echo_ok "systemd 已重新执行，资源限制已生效"
      fi
      systemctl daemon-reload || echo_err "systemctl daemon-reload 失败（配置已写入，重启后生效）"
  else
      echo_err "非 systemd 运行环境，Systemd 资源限制与 unit 已写入，重启进入 systemd 后生效"
  fi
  echo_ok "系统深度优化已全部应用完成！"
  echo_info "多数参数已即时生效；Hashsize 缩小与 Systemd 资源限制需重启才彻底生效，请在业务低峰择机重启，避免频繁重启造成代理断连"
}

optimizing_system