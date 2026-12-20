#!/usr/bin/env bash

# 保守的 TCP 调优：不修改网卡、路由、代理、软件源或系统资源限制。
set -euo pipefail

STATE=/var/lib/proxy-network-tuning
TX=$STATE/active
CONF=/etc/sysctl.d/90-proxy-network-tuning.conf
LOCK=/run/lock/proxy-network-tuning.lock
action=dry-run
bbr=0
mtu=0
persist=0
yes=0
passes=0
warns=0
fails=0

usage() {
  cat <<'EOF'
用法: bash proxy-network-tuning.sh [dry-run|verify|backup|apply|rollback]
       [--bbr] [--mtu-probing] [--persist] [--yes]

默认 dry-run。--bbr 和 --mtu-probing 只影响明确选择的 sysctl。
--persist 在 apply 时新建专用 sysctl 文件；绝不覆盖已有文件。
backup 保存只读诊断快照；apply 和 rollback 默认要求交互确认。
--yes 明确允许非交互写入。不会加载模块或修改 qdisc。
EOF
}

pass() { printf 'PASS: %s\n' "$*"; passes=$((passes + 1)); }
warn() { printf 'WARN: %s\n' "$*" >&2; warns=$((warns + 1)); }
fail() { printf 'FAIL: %s\n' "$*" >&2; fails=$((fails + 1)); }
have() { command -v "$1" >/dev/null 2>&1; }
read_key() {
  if have sysctl; then
    sysctl -n "$1" 2>/dev/null
  else
    cat "/proc/sys/${1//./\/}" 2>/dev/null
  fi
}

confirm() {
  (( yes )) && return 0
  if [[ ! -t 0 ]]; then
    printf 'ERROR: 非交互执行需要明确指定 --yes\n' >&2
    return 1
  fi
  printf '%s [y/N] ' "$1" >&2
  local answer
  read -r answer
  [[ $answer == y || $answer == Y || $answer == yes ]]
}

lock() {
  mkdir -p /run/lock
  if ! mkdir "$LOCK" 2>/dev/null; then
    printf 'ERROR: 锁存在或无法创建：%s；确认没有其他进程运行后人工检查\n' "$LOCK" >&2
    return 1
  fi
  trap 'rmdir "$LOCK"' EXIT
}

diagnose() {
  local key value iface path queue readable=0
  printf '=== 内核与环境 ===\n'
  uname -a
  if have systemd-detect-virt; then
    systemd-detect-virt 2>/dev/null || true
  fi
  have sysctl || warn "无 sysctl；尝试只读 /proc/sys"
  for key in net.ipv4.tcp_available_congestion_control \
    net.ipv4.tcp_congestion_control net.ipv4.tcp_mtu_probing \
    net.core.default_qdisc net.netfilter.nf_conntrack_count \
    net.netfilter.nf_conntrack_max net.netfilter.nf_conntrack_buckets; do
    if value=$(read_key "$key"); then
      printf '%s = %s\n' "$key" "$value"
      readable=$((readable + 1))
    else
      warn "$key 不可读或不存在；检查命名空间、权限和模块"
    fi
  done
  if (( readable )); then
    pass "已读取 $readable 项 sysctl；默认值不保证现存连接采用该值"
  else
    fail "无法读取任何目标 sysctl；检查 /proc 挂载与权限"
  fi
  if [[ -f $CONF ]]; then
    printf '持久化文件 %s（可能被其他文件覆盖）:\n' "$CONF"
    cat "$CONF"
  else
    printf '持久化文件不存在: %s\n' "$CONF"
  fi
  [[ -d $TX ]] && printf '未回滚事务: %s\n' "$TX"
  if [[ -d /sys/module/tcp_bbr ]]; then
    pass "tcp_bbr 模块目录存在（也可能是内建代码）"
  else
    warn "未发现 tcp_bbr 模块目录；不能排除内建，以上述可用算法为准"
  fi
  if have modinfo; then
    for key in tcp_bbr sch_fq sch_cake; do
      if modinfo "$key" >/dev/null 2>&1; then
        printf '%s: 模块文件可见，尚未验证可加载或可用于网卡\n' "$key"
      else
        printf '%s: 无模块文件信息，可能内建或不可用\n' "$key"
      fi
    done
  else
    warn "无 modinfo；模块支持状态未知"
  fi
  if have ip; then
    printf '\n=== 链路及默认路由（不等于已确认物理出口）===\n'
    ip -details link show || warn "无法读取链路信息"
    ip route show default || warn "无法读取 IPv4 默认路由"
    ip -6 route show default || warn "无法读取 IPv6 默认路由"
  else
    warn "无 ip；无法显示路由和链路类型"
  fi
  if have tc; then
    printf '\n=== 实际 qdisc（包含根与子队列）===\n'
    tc -s -d qdisc show || warn "无法读取 qdisc；检查权限"
  else
    warn "无 tc；无法确认网卡实际 qdisc 或测试 fq/CAKE"
  fi
  printf '\n=== 网卡队列、RPS/XPS ===\n'
  for path in /sys/class/net/*; do
    [[ -d $path ]] || continue
    iface=${path##*/}
    printf '%s: ' "$iface"
    [[ -e $path/device ]] && printf '有 device 链接（不证明是真实物理出口）' || printf '无 device 链接'
    printf '\n'
    for queue in "$path"/queues/rx-*/rps_cpus "$path"/queues/rx-*/rps_flow_cnt \
                 "$path"/queues/tx-*/xps_cpus; do
      [[ -e $queue ]] || continue
      if value=$(cat "$queue" 2>/dev/null); then
        printf '%s = %s\n' "${queue#"$path"/}" "$value"
      else
        warn "$queue 不可读或不受支持"
      fi
    done
    if have ethtool; then
      ethtool -l "$iface" 2>/dev/null || warn "$iface 的队列数不可用"
      ethtool -c "$iface" 2>/dev/null || warn "$iface 的中断合并信息不可用"
      ethtool -x "$iface" 2>/dev/null || warn "$iface 的 RSS 表不可用"
    fi
  done
  have ethtool || warn "无 ethtool；无法检查队列数、合并及 RSS"
  printf '\n=== 活动 TCP（最多展示前 40 行）===\n'
  if have ss; then
    if ! ss -tin state established | sed -n '1,40p'; then
      warn "无法读取活动连接；请检查权限"
    fi
    printf '算法、RTT、重传和 pacing 以每条连接的 ss -ti 输出为准。\n'
  else
    warn "无 ss；无法检查每条活动连接的算法"
  fi
  printf '\n=== 资源与计数器 ===\n'
  for path in /proc/loadavg /proc/meminfo /proc/net/dev /proc/net/softnet_stat \
              /proc/net/stat/nf_conntrack /proc/softirqs; do
    if [[ -r $path ]]; then
      printf '%s:\n' "$path"
      sed -n '1,15p' "$path"
    else
      warn "$path 不可读或不存在；相关计数器未知"
    fi
  done
  for path in /proc/net/snmp /proc/net/netstat; do
    if [[ -r $path ]]; then
      printf '%s（字段名和对应计数行）:\n' "$path"
      grep -E '^(Tcp|TcpExt):' "$path" || true
    else
      warn "$path 不可读；无法检查 TCP 计数器"
    fi
  done
  printf '\n汇总: PASS=%s WARN=%s FAIL=%s\n' "$passes" "$warns" "$fails"
  (( fails == 0 ))
}

plan() {
  local key wanted old available path
  PLAN=()
  for key in net.ipv4.tcp_congestion_control net.ipv4.tcp_mtu_probing; do
    case "$key" in
      net.ipv4.tcp_congestion_control) (( bbr )) || continue; wanted=bbr ;;
      *) (( mtu )) || continue; wanted=1 ;;
    esac
    path=/proc/sys/${key//./\/}
    if [[ ! -e $path ]]; then
      warn "$key 不存在，跳过"
      continue
    fi
    if ! old=$(read_key "$key"); then
      printf 'ERROR: %s 存在但不可读；请检查权限/容器限制\n' "$key" >&2
      return 1
    fi
    if [[ $wanted == bbr ]]; then
      if ! available=$(read_key net.ipv4.tcp_available_congestion_control); then
        printf 'ERROR: 无法读取可用拥塞算法\n' >&2
        return 1
      fi
      if [[ " $available " != *" bbr "* ]]; then
        warn "BBR 未注册，跳过；需另行检查内核和模块"
        continue
      fi
    fi
    PLAN+=("$key $old $wanted")
    printf '计划: %s: %s -> %s\n' "$key" "$old" "$wanted"
  done
  if (( ${#PLAN[@]} == 0 )); then
    warn "没有可应用的选项；使用 --bbr 和/或 --mtu-probing"
  fi
  (( persist )) && printf '计划: 新建 %s；不覆盖现有文件\n' "$CONF"
  return 0
}

case "${1:-}" in
  dry-run|verify|backup|apply|rollback) action=$1; shift ;;
  -h|--help) usage; exit 0 ;;
  ""|--*) ;;
  *) usage >&2; exit 2 ;;
esac
while (( $# )); do
  case "$1" in
    --bbr) bbr=1 ;;
    --mtu-probing) mtu=1 ;;
    --persist) persist=1 ;;
    --yes) yes=1 ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'ERROR: 未知参数 %s\n' "$1" >&2; exit 2 ;;
  esac
  shift
done

[[ $(uname -s) == Linux ]] || { printf 'ERROR: 仅支持 Linux\n' >&2; exit 1; }
if [[ $action == verify ]]; then diagnose; exit $?; fi
have sysctl || { printf 'ERROR: 缺少 sysctl（procps）\n' >&2; exit 1; }
if [[ $action == dry-run ]]; then plan; exit $?; fi
[[ $(id -u) -eq 0 ]] || { printf 'ERROR: 此操作需要 root\n' >&2; exit 1; }

if [[ $action == backup ]]; then
  confirm "将保存系统诊断快照至 $STATE，可能包含连接地址；继续？" || exit 1
  umask 077
  mkdir -p "$STATE"
  snapshot=$(mktemp -d "$STATE/snapshot.XXXXXXXX")
  if diagnose >"$snapshot/diagnostics.txt" 2>&1; then
    printf '诊断快照: %s/diagnostics.txt（不包含可自动恢复的 qdisc 配置）\n' "$snapshot"
  else
    printf 'ERROR: 诊断不完整，检查 %s/diagnostics.txt\n' "$snapshot" >&2
    exit 1
  fi
  exit 0
fi

if [[ $action == apply ]]; then
  plan
  (( ${#PLAN[@]} > 0 )) || exit 1
  printf '警告: 新连接可能采用不同算法；不保证业务无影响。'
  printf ' 持久化可能被其他 sysctl 配置覆盖。\n'
  confirm "应用以上变更？" || exit 1
  umask 077
  lock
  if [[ -e $TX ]]; then
    printf 'ERROR: 已存在未回滚的事务 %s；请先 verify/rollback\n' "$TX" >&2
    exit 1
  fi
  if (( persist )) && [[ -e $CONF || -L $CONF ]]; then
    printf 'ERROR: %s 已存在，不会覆盖\n' "$CONF" >&2
    exit 1
  fi
  mkdir -p "$STATE"
  mkdir "$TX"
  printf '%s\n' "${PLAN[@]}" >"$TX/plan"
  : >"$TX/values"
  if (( persist )); then
    : >"$TX/config"
    for entry in "${PLAN[@]}"; do
      read -r key old wanted <<<"$entry"
      printf '%s = %s\n' "$key" "$wanted" >>"$TX/config"
    done
    printf 'yes\n' >"$TX/persist"
  fi
  for entry in "${PLAN[@]}"; do
    read -r key old wanted <<<"$entry"
    current=$(read_key "$key") || { printf 'ERROR: 无法读取 %s；运行 rollback\n' "$key" >&2; exit 1; }
    if [[ $current != "$old" ]]; then
      printf 'ERROR: %s 在预览后发生变化；运行 rollback 检查事务\n' "$key" >&2
      exit 1
    fi
    if [[ $old != "$wanted" ]]; then
      printf '%s\n' "$entry" >>"$TX/values"
      if ! sysctl -w "$key=$wanted"; then
        printf 'ERROR: 写入 %s 失败；运行 rollback 检查事务\n' "$key" >&2
        exit 1
      fi
    fi
    current=$(read_key "$key") || { printf 'ERROR: 读取 %s 失败；运行 rollback\n' "$key" >&2; exit 1; }
    [[ $current == "$wanted" ]] || { printf 'ERROR: %s 校验失败；运行 rollback\n' "$key" >&2; exit 1; }
  done
  if (( persist )); then
    if ! (set -o noclobber; cat "$TX/config" >"$CONF"); then
      printf 'ERROR: 创建 %s 失败；运行 rollback 检查事务\n' "$CONF" >&2
      exit 1
    fi
    stat -c '%d:%i' "$CONF" >"$TX/config-inode"
    chmod 0644 "$CONF"
  fi
  printf '应用完成；备份位于 %s。请运行 verify 并检查启动后覆盖。\n' "$TX"
  exit 0
fi

if [[ $action == rollback ]]; then
  printf '将仅恢复本工具事务；不会撤销原脚本或其他程序的更改。\n'
  confirm "继续回滚？" || exit 1
  lock
  [[ -f $TX/values ]] || { printf 'ERROR: 无可用事务\n' >&2; exit 1; }
  bad=0
  if [[ -f $TX/persist && ( -e $CONF || -L $CONF ) ]]; then
    if [[ -f $TX/config-inode && ! -L $CONF ]] &&
       [[ $(stat -c '%d:%i' "$CONF") == "$(cat "$TX/config-inode")" ]] &&
       cmp -s "$CONF" "$TX/config"; then
      rm "$CONF"
      printf '已删除本工具创建的 %s\n' "$CONF"
    else
      printf 'ERROR: %s 已被其他程序修改；保留文件并人工处理\n' "$CONF" >&2
      bad=1
    fi
  fi
  while read -r key old wanted; do
    if ! current=$(read_key "$key"); then
      printf 'ERROR: %s 不可读，无法回滚\n' "$key" >&2
      bad=1
    elif [[ $current == "$old" ]]; then
      printf '%s 已是原值 %s\n' "$key" "$old"
    elif [[ $current != "$wanted" ]]; then
      printf 'ERROR: %s 已变为 %s，不覆盖第三方更改\n' "$key" "$current" >&2
      bad=1
    elif ! sysctl -w "$key=$old"; then
      printf 'ERROR: 恢复 %s 失败\n' "$key" >&2
      bad=1
    elif [[ $(read_key "$key") != "$old" ]]; then
      printf 'ERROR: 恢复 %s 后校验失败\n' "$key" >&2
      bad=1
    fi
  done <"$TX/values"
  if (( bad )); then
    printf 'ERROR: 回滚不完整；保留 %s，人工处理后重试\n' "$TX" >&2
    exit 1
  fi
  mv "$TX" "$STATE/rolled-back.$(date +%Y%m%d%H%M%S).$$"
  printf '回滚完成；活动连接及其他服务可能保留各自的设置。\n'
fi
