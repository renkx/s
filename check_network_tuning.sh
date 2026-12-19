#!/usr/bin/env bash

set -uo pipefail

GREEN="\033[0;32m"
YELLOW="\033[1;33m"
RED="\033[0;31m"
CYAN="\033[0;36m"
NC="\033[0m"

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0

pass() {
  echo -e "${GREEN}[PASS]${NC} $*"
  PASS_COUNT=$((PASS_COUNT + 1))
}

warn() {
  echo -e "${YELLOW}[WARN]${NC} $*"
  WARN_COUNT=$((WARN_COUNT + 1))
}

fail() {
  echo -e "${RED}[FAIL]${NC} $*"
  FAIL_COUNT=$((FAIL_COUNT + 1))
}

info() {
  echo -e "${CYAN}[INFO]${NC} $*"
}

check_sysctl() {
  local key=$1
  local expected=$2
  local label=$3
  local actual normalized_actual normalized_expected

  if ! actual=$(sysctl -n "$key" 2>/dev/null); then
      warn "$label: 参数不存在或当前内核不支持 ($key)"
      return
  fi

  normalized_actual=$(printf '%s' "$actual" | awk '{$1=$1; print}')
  normalized_expected=$(printf '%s' "$expected" | awk '{$1=$1; print}')

  if [ "$normalized_actual" = "$normalized_expected" ]; then
      pass "$label: $key=$actual"
  else
      fail "$label: $key 当前=$actual，期望=$expected"
  fi
}

check_sysctl_optional() {
  local key=$1
  local expected=$2
  local label=$3
  local actual normalized_actual normalized_expected

  if ! actual=$(sysctl -n "$key" 2>/dev/null); then
      warn "$label: 参数不存在或当前内核不支持 ($key)"
      return
  fi

  normalized_actual=$(printf '%s' "$actual" | awk '{$1=$1; print}')
  normalized_expected=$(printf '%s' "$expected" | awk '{$1=$1; print}')

  if [ "$normalized_actual" = "$normalized_expected" ]; then
      pass "$label: $key=$actual"
  else
      warn "$label: $key 当前=$actual，期望=$expected"
  fi
}

normalize_hex() {
  local value=${1,,}
  value=${value#0x}
  value=$(printf '%s' "$value" | tr -d ' ,')
  value=$(printf '%s' "$value" | sed 's/^0*//')
  printf '%s' "${value:-0}"
}

cpu_mask() {
  local count=$1
  local mask=""
  local full_nibbles=$((count / 4))
  local remainder=$((count % 4))

  if [ "$remainder" -gt 0 ]; then
      printf -v mask '%x' "$(( (1 << remainder) - 1 ))"
  fi
  for ((i = 0; i < full_nibbles; i++)); do
      mask="${mask}f"
  done
  printf '%s' "$mask"
}

get_current_channel() {
  local iface=$1
  local channel=$2
  ethtool -l "$iface" 2>/dev/null |
    awk -v channel="$channel" '
      /Current hardware settings:/ { in_current=1; next }
      in_current && $1 == channel ":" {
        print $2
        exit
      }
    '
}

check_interface() {
  local iface=$1
  local cpu_count=$2
  local expected_mask=$3
  local combined rx tx rps_cpus rps_flow_cnt qdisc
  local queue_dir queue queue_count=0 queue_fail=0

  info "检查网卡 $iface"

  if command -v ethtool >/dev/null 2>&1; then
      combined=$(get_current_channel "$iface" "Combined")
      rx=$(get_current_channel "$iface" "RX")
      tx=$(get_current_channel "$iface" "TX")

      if [[ "$combined" =~ ^[0-9]+$ ]]; then
          if [ "$combined" -ge "$cpu_count" ]; then
              pass "$iface RSS/多队列: Combined=$combined，CPU=$cpu_count"
          else
              warn "$iface RSS/多队列: Combined=$combined，小于 CPU=$cpu_count；网卡可能不支持更多队列"
          fi
      elif [[ "$rx" =~ ^[0-9]+$ ]] && [[ "$tx" =~ ^[0-9]+$ ]]; then
          if [ "$rx" -ge "$cpu_count" ] && [ "$tx" -ge "$cpu_count" ]; then
              pass "$iface RSS/多队列: RX=$rx TX=$tx，CPU=$cpu_count"
          else
              warn "$iface RSS/多队列: RX=$rx TX=$tx，小于 CPU=$cpu_count"
          fi
      else
          warn "$iface RSS/多队列: 网卡不支持读取 channel 参数或当前未启用"
      fi
  else
      fail "$iface RSS/多队列: 未找到 ethtool"
  fi

  for queue_dir in "/sys/class/net/$iface"/queues/rx-*; do
      [ -d "$queue_dir" ] || continue
      queue=$(basename "$queue_dir")
      queue_count=$((queue_count + 1))

      rps_cpus=$(cat "$queue_dir/rps_cpus" 2>/dev/null) || rps_cpus=""
      if [ -n "$rps_cpus" ] && [ "$(normalize_hex "$rps_cpus")" = "$(normalize_hex "$expected_mask")" ]; then
          :
      elif [ -n "$rps_cpus" ]; then
          fail "$iface RPS: $queue/rps_cpus=$rps_cpus，期望=$expected_mask"
          queue_fail=$((queue_fail + 1))
      else
          fail "$iface RPS: 无法读取 $queue/rps_cpus"
          queue_fail=$((queue_fail + 1))
      fi

      rps_flow_cnt=$(cat "$queue_dir/rps_flow_cnt" 2>/dev/null) || rps_flow_cnt=""
      if [ "$rps_flow_cnt" = "2048" ]; then
          :
      elif [ -n "$rps_flow_cnt" ]; then
          fail "$iface RPS flow: $queue/rps_flow_cnt=$rps_flow_cnt，期望=2048"
          queue_fail=$((queue_fail + 1))
      else
          fail "$iface RPS flow: 无法读取 $queue/rps_flow_cnt"
          queue_fail=$((queue_fail + 1))
      fi
  done

  if [ "$queue_count" -eq 0 ]; then
      fail "$iface RPS: 未发现 RX 队列"
  elif [ "$queue_fail" -eq 0 ]; then
      pass "$iface RPS: $queue_count 个 RX 队列均为 mask=$expected_mask，flow=2048"
  fi

  qdisc=$(tc qdisc show dev "$iface" 2>/dev/null) || qdisc=""
  if printf '%s\n' "$qdisc" | grep -qE 'qdisc fq .*root'; then
      pass "$iface qdisc: root fq 已生效"
  elif [ -n "$qdisc" ]; then
      fail "$iface qdisc: 当前不是 root fq: $(printf '%s' "$qdisc" | head -n1)"
  else
      fail "$iface qdisc: 无法读取"
  fi
}

echo -e "${CYAN}=== VPN 网络调优生效检测 ===${NC}"
echo "检测时间: $(date '+%Y-%m-%d %H:%M:%S')"
echo "主机: $(hostname)"
echo

if [ ! -d /proc/sys/net ]; then
  fail "当前系统不是 Linux/proc/sys 环境"
  exit 1
fi

CPU_COUNT=$(nproc)
MEM_MB=$(free -m 2>/dev/null | awk '/^Mem:/ {print $2}')
MEM_MB=${MEM_MB:-0}
EXPECTED_MASK=$(cpu_mask "$CPU_COUNT")

info "CPU 数量: $CPU_COUNT"
info "物理内存: ${MEM_MB}MB"
info "RPS 期望 CPU mask: $EXPECTED_MASK"
echo

check_sysctl net.ipv4.tcp_congestion_control bbr "BBR拥塞控制"
check_sysctl net.core.default_qdisc fq "默认 qdisc"
check_sysctl net.core.rps_sock_flow_entries 65536 "全局 RPS flow table"
check_sysctl net.ipv4.tcp_slow_start_after_idle 0 "空闲后不慢启动"
check_sysctl net.ipv4.tcp_tw_reuse 1 "TIME_WAIT复用"
check_sysctl net.ipv4.tcp_moderate_rcvbuf 1 "自动接收缓冲"
check_sysctl net.ipv4.tcp_notsent_lowat 16384 "notsent_lowat"
check_sysctl_optional net.ipv4.tcp_pacing_ss_ratio 330 "BBR慢启动 pacing"
check_sysctl_optional net.ipv4.tcp_pacing_ca_ratio 136 "BBR拥塞避免 pacing"
check_sysctl net.ipv4.ip_local_port_range "10000 65535" "本地端口范围"
echo

if [ "$MEM_MB" -le 600 ] && [ "$MEM_MB" -gt 0 ]; then
  EXPECTED_CONNTRACK=524288
  EXPECTED_HASHSIZE=65536
elif [ "$MEM_MB" -le 2048 ] && [ "$MEM_MB" -gt 0 ]; then
  EXPECTED_CONNTRACK=1048576
  EXPECTED_HASHSIZE=131072
else
  EXPECTED_CONNTRACK=2621440
  EXPECTED_HASHSIZE=327680
fi

check_sysctl net.netfilter.nf_conntrack_max "$EXPECTED_CONNTRACK" "Conntrack最大条目"
if [ -f /sys/module/nf_conntrack/parameters/hashsize ]; then
  ACTUAL_HASHSIZE=$(cat /sys/module/nf_conntrack/parameters/hashsize)
  if [ "$ACTUAL_HASHSIZE" = "$EXPECTED_HASHSIZE" ]; then
      pass "Conntrack hashsize=$ACTUAL_HASHSIZE"
  else
      fail "Conntrack hashsize 当前=$ACTUAL_HASHSIZE，期望=$EXPECTED_HASHSIZE"
  fi
else
  fail "Conntrack hashsize: /sys/module/nf_conntrack/parameters/hashsize 不存在"
fi
echo

if systemctl is-enabled vpn-network-tuning.service >/dev/null 2>&1; then
  pass "vpn-network-tuning.service 已启用"
else
  fail "vpn-network-tuning.service 未启用"
fi

if systemctl is-active --quiet vpn-network-tuning.service; then
  pass "vpn-network-tuning.service 当前运行中"
else
  fail "vpn-network-tuning.service 未运行"
fi
echo

INTERFACE_COUNT=0
for iface_path in /sys/class/net/*; do
  iface=$(basename "$iface_path")
  [ "$iface" = "lo" ] && continue
  [ -d "/sys/class/net/$iface/device" ] || continue
  INTERFACE_COUNT=$((INTERFACE_COUNT + 1))
  check_interface "$iface" "$CPU_COUNT" "$EXPECTED_MASK"
  echo
done

if [ "$INTERFACE_COUNT" -eq 0 ]; then
  fail "未发现可检测的物理网卡"
fi

echo -e "${CYAN}=== 检测总结 ===${NC}"
echo -e "${GREEN}PASS: $PASS_COUNT${NC}"
echo -e "${YELLOW}WARN: $WARN_COUNT${NC}"
echo -e "${RED}FAIL: $FAIL_COUNT${NC}"

if [ "$FAIL_COUNT" -gt 0 ]; then
  echo -e "${RED}结论: 至少有一项关键配置未生效。${NC}"
  exit 1
fi

if [ "$WARN_COUNT" -gt 0 ]; then
  echo -e "${YELLOW}结论: 关键配置基本生效，但部分参数/硬件能力不可检测或不匹配。${NC}"
  exit 0
fi

echo -e "${GREEN}结论: 所有检测项均已生效。${NC}"
