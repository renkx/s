#!/bin/bash
# -e 遇到未处理错误即退出，-u 拒绝未定义变量，pipefail 让管道报告内部命令失败。
# -E 使 ERR trap 在函数等上下文继承，便于后续增加统一错误处理。
set -Eeuo pipefail

# --- 工具函数 ---
# 蓝色表示进度，绿色表示成功，黄色表示警告
echo_info() { echo -e "\033[34m[INFO]\033[0m $1"; }
echo_ok() { echo -e "\033[32m[OK]\033[0m $1"; }
echo_warn() { echo -e "\033[33m[WARN]\033[0m $1"; }
# 检查紧邻的上一条命令状态；调用时应紧跟在需要检查的命令之后。
# apt 等安装命令的输出写入此日志，失败时便于排查。
LOG_FILE=/var/log/ufw-install.log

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

# 脚本要执行 apt/ufw/systemctl 等特权命令，独立运行时必须提前确认 root，
# 否则会一路到 apt purge 才失败，报错信息不友好。
root_need() {
  if [ "$(id -u)" -ne 0 ]; then
    echo "[ERROR] 请以 root 权限运行此脚本" >&2
    exit 1
  fi
}

# systemd 是否作为 PID 1 运行。容器/CI 等非 systemd 环境下配置文件仍会写入并在
# 重启后生效，但跳过 systemctl 运行时命令，避免 set -e 让脚本中途崩溃。
systemd_running() {
  [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1
}

# 执行命令并把其输出写入日志，成功打印 OK、失败打印日志位置后退出。
# 用 if 包裹命令使其豁免 set -e，从而保证失败分支可达（此前 judge 的失败提示是死代码）。
check_run() {
  local desc=$1
  shift
  if "$@" >>"$LOG_FILE" 2>&1; then
    echo_ok "$desc 成功"
  else
    echo "[ERROR] $desc 失败，详见 $LOG_FILE" >&2
    exit 1
  fi
}

# 等待常见 APT/DPKG 锁释放；不主动终止占锁进程，超时可用环境变量调整。
wait_for_apt_lock() {
  # 没有 fuser 时无法检查锁占用，交由 apt 自己处理锁冲突。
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
      echo_warn "等待 APT/DPKG 锁超过 ${timeout} 秒，仍被其他进程占用"
      return 1
    fi
    echo_info "检测到 APT/DPKG 正被占用，${interval} 秒后重试..."
    sleep "$interval"
    elapsed=$((elapsed + interval))
  done
}

# 等待包管理器锁后，以非交互模式执行传入的 apt 命令。
apt_run() {
  wait_for_apt_lock || return 1
  export DEBIAN_FRONTEND=noninteractive
  "$@"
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

# 将标准输入写入目标文件；同目录临时文件 chmod + mv 原子替换，内容变化时显示 diff 并设置变更标志。
# changed_var 是变量名，printf -v 会在调用作用域中更新对应标志。
write_with_diff() {
  local target=$1
  local mode=$2
  local changed_var=$3
  local target_dir temp
  target_dir=$(dirname "$target")
  if ! mkdir -p "$target_dir"; then
      echo "[ERROR] 创建目录失败: $target_dir" >&2
      return 1
  fi
  temp=$(mktemp "$target_dir/.renkx-write.XXXXXX") || {
      echo "[ERROR] 无法创建临时文件: $target_dir" >&2
      return 1
  }
  TEMP_FILES+=("$temp")
  if ! cat > "$temp"; then
      rm -f -- "$temp"
      echo "[ERROR] 写入临时文件失败: $target" >&2
      return 1
  fi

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
  if ! chmod "$mode" "$temp"; then
      echo "[ERROR] 设置临时文件权限失败: $target" >&2
      rm -f -- "$temp"
      return 1
  fi
  if ! mv -f -- "$temp" "$target"; then
      echo "[ERROR] 原子替换失败: $target" >&2
      rm -f -- "$temp"
      return 1
  fi
  printf -v "$changed_var" 1
}

# --- 全局变量获取 ---
# 获取当前 SSH 服务实际监听的端口；无法确认时失败，禁止猜测默认端口
get_current_ssh_ports() {
  local listeners ports

  if ! command -v ss >/dev/null 2>&1; then
    echo "[ERROR] 找不到 ss 命令（请安装 iproute2），无法确认 SSH 监听端口" >&2
    return 1
  fi

  if ! listeners=$(ss -H -ltnp 2>/dev/null); then
    echo "[ERROR] 读取监听端口失败，无法确认 SSH 监听端口" >&2
    return 1
  fi

  ports=$(awk '$0 ~ /sshd/ {
    address = $4
    sub(/^.*:/, "", address)
    if (address ~ /^[0-9]+$/) print address
  }' <<< "$listeners" | sort -un | paste -sd, -)

  # SSH 采用 socket 激活时，监听进程是 systemd 而非 sshd，此时从 socket 单元读取端口。
  if [ -z "$ports" ]; then
    local unit
    for unit in ssh.socket sshd.socket; do
      systemctl is-active --quiet "$unit" 2>/dev/null || continue
      ports=$(systemctl show -p Listen --value "$unit" 2>/dev/null | grep -oE ':[0-9]+ \(Stream\)' | grep -oE '[0-9]+' | sort -un | paste -sd, -) || ports=""
      [ -n "$ports" ] && break
    done
  fi

  if [ -z "$ports" ]; then
    echo "[ERROR] 未检测到 SSH 的 TCP 监听端口（sshd 或 ssh.socket），拒绝继续配置防火墙" >&2
    return 1
  fi

  printf '%s\n' "$ports"
}

# --- 同步 Filter 配置 ---
sync_filters() {
  # Fail2ban 根据 Nginx 错误日志和访问日志匹配探测、异常请求及高频访问。
  echo_info "写入 Nginx 异常拦截规则..."
  # 针对 Stream TCP 层探测（127.0.0.1:9）
  write_with_diff /etc/fail2ban/filter.d/nginx-stream-nine-tcp.conf 0644 FAIL2BAN_CHANGED <<EOF
[Definition]
# 正常业务绝不会转发到 9 端口，只有在 SNI 不匹配或空主机头时才触发
# 匹配不含 "udp" 字样但包含 "client: " 且指向 9 端口的报错
failregex = ^.*\[error\].*(?<!udp )client:\s*<HOST>.*127\.0\.0\.1:9
ignoreregex =
EOF

  # 针对 Stream UDP 层探测（127.0.0.1:9）
  write_with_diff /etc/fail2ban/filter.d/nginx-stream-nine-udp.conf 0644 FAIL2BAN_CHANGED <<EOF
[Definition]
# 正常业务绝不会转发到 9 端口，只有在 SNI 不匹配或空主机头时才触发
# 专门匹配带 "udp client" 且指向 9 端口的报错
failregex = ^.*\[error\].*udp client:\s*<HOST>.*127\.0\.0\.1:9
ignoreregex =
EOF

  # 针对 HTTP 层陷阱（444）
  write_with_diff /etc/fail2ban/filter.d/nginx-http-444.conf 0644 FAIL2BAN_CHANGED <<EOF
[Definition]
# 只要状态码是 444，不管请求的是什么路径，统统抓捕
failregex = ^<HOST> - \S+ \[.*\] "(?:GET|POST|HEAD|CONNECT|PUT|DELETE) [^"]+ HTTP[^"]*" 444
ignoreregex =
EOF

  # 防恶意扫描（Bad Request）
  write_with_diff /etc/fail2ban/filter.d/nginx-http-bad-request.conf 0644 FAIL2BAN_CHANGED <<EOF
[Definition]
# 仅匹配高置信度的探测：敏感文件探测和常见 CMS/监控面板扫描路径。
# 只计入 404，避免把正常的认证拒绝 (401/403) 或客户端错误当成扫描。
failregex = ^<HOST> - \S+ \[.*\] "(?:GET|HEAD) [^"]+\.(?:env|git|ya?ml|sql|bak|tar|gz|zip|rar|sh)(?:\?[^"]*)? HTTP[^"]*" 404
            ^<HOST> - \S+ \[.*\] "(?:GET|HEAD|POST) [^"]*/(?:phpmyadmin|wp-login(?:\.php)?|xmlrpc(?:\.php)?|actuator)(?:/[^"]*|\?[^"]*)? HTTP[^"]*" 404

ignoreregex =
EOF

  # 防高频 CC 攻击
  write_with_diff /etc/fail2ban/filter.d/nginx-http-cc.conf 0644 FAIL2BAN_CHANGED <<EOF
[Definition]
# 仅统计异常响应（403/404/429），不统计 200/3xx，避免误封正常的监控 agent 轮询和后台操作
# 高频 CC 由 nginx limit_req 处理
failregex = ^<HOST> - \S+ \[.*\] "(?:GET|POST|HEAD|OPTIONS) \S+ HTTP/\d(?:\.\d)?" (?:403|404|429)

# 覆盖所有常见的静态资源后缀
ignoreregex = \.(?:jpg|jpeg|png|gif|ico|css|js|woff2?|ttf|svg|mp4|webm|map|json|xml)(?:\?.*)?(?=\s|")
EOF

  echo_ok "fail2ban 过滤器同步完成"
}

# --- 同步 logrotate 配置 ---
sync_logrotate() {
  local nginx_container="${NGINX_CONTAINER:-nginx}"
  if [[ ! "$nginx_container" =~ ^[A-Za-z0-9_.-]+$ ]]; then
      echo "[ERROR] NGINX_CONTAINER 名称非法: $nginx_container" >&2
      return 1
  fi

  LOGROTATE_OVERRIDE_CHANGED=0
  # 幂等性创建 logrotate 定时执行配置补丁目录
  mkdir -p /etc/systemd/system/logrotate.timer.d/
  # 覆盖 /lib/systemd/system/logrotate.timer 的默认配置
  # 确保 logrotate 每小时检查一次，防止突发流量撑爆磁盘
  write_with_diff /etc/systemd/system/logrotate.timer.d/override.conf 0644 LOGROTATE_OVERRIDE_CHANGED <<EOF
[Unit]
# 覆盖描述
Description=Hourly rotation of log files

[Timer]
# 清除之前所有已定义的 OnCalendar 规则，否则每小时还会跑一次
OnCalendar=
# 每小时触发
OnCalendar=hourly
# 20 分钟内的随机执行
RandomizedDelaySec=20m
EOF

  if [ "$LOGROTATE_OVERRIDE_CHANGED" -eq 1 ]; then
      if systemd_running; then
          systemctl daemon-reload || echo_warn "systemctl daemon-reload 失败，配置将在重启后生效"
          systemctl restart logrotate.timer || echo_warn "logrotate.timer 重启失败，请检查: systemctl status logrotate.timer"
      else
          echo_warn "非 systemd 运行环境，logrotate 配置已写入，重启后生效"
      fi
      echo_ok "已将 logrotate.timer 检查频率提升至每小时 (带 20min 随机延迟)"
  else
      echo_ok "logrotate.timer 配置未变化"
  fi

  # 如果宿主机没有 Nginx 的轮转配置，则创建一个通用的；missingok 允许日志暂时不存在。
  echo_info "写入 logrotate 文件：/etc/logrotate.d/nginx-docker ..."
  LOGROTATE_CONFIG_CHANGED=0
  write_with_diff /etc/logrotate.d/nginx-docker 0644 LOGROTATE_CONFIG_CHANGED <<EOF
# http日志
/var/log/nginx/http_access.log /var/log/nginx/http_error.log {
  # 每天生成轮转
  daily
  # 如果日志超过 20M，提前轮转防止撑爆磁盘
  size 20M
  rotate 4
  missingok
  compress
  # 延迟压缩，确保 fail2ban 处理完最后的记录
  delaycompress
  notifempty
  # 666 确保容器内 nginx 用户和宿主机 fail2ban 都能读写新创建的文件
  create 666 root root
  sharedscripts
  postrotate
      # 容器内日志重开：仅在容器运行中执行，失败/跳过时写 syslog 便于排查
      if command -v docker >/dev/null 2>&1 && [ "\$(docker inspect -f '{{.State.Running}}' '$nginx_container' 2>/dev/null)" = "true" ]; then
          if ! docker exec '$nginx_container' nginx -s reopen >/dev/null 2>&1; then
              logger -t nginx-logrotate "nginx reopen failed in container $nginx_container" 2>/dev/null || true
          fi
      else
          logger -t nginx-logrotate "Nginx container $nginx_container not running, skip reopen" 2>/dev/null || true
      fi
      # 宿主机 Fail2Ban 文件句柄刷新
      fail2ban-client flushlogs 1>/dev/null || true
  endscript
}

# stream日志
/var/log/nginx/stream_access.log /var/log/nginx/stream_error.log {
  daily
  size 20M
  rotate 2
  missingok
  compress
  # 延迟压缩，确保 fail2ban 处理完最后的记录
  delaycompress
  notifempty
  create 666 root root
  sharedscripts
  postrotate
      if command -v docker >/dev/null 2>&1 && [ "\$(docker inspect -f '{{.State.Running}}' '$nginx_container' 2>/dev/null)" = "true" ]; then
          if ! docker exec '$nginx_container' nginx -s reopen >/dev/null 2>&1; then
              logger -t nginx-logrotate "nginx reopen failed in container $nginx_container" 2>/dev/null || true
          fi
      else
          logger -t nginx-logrotate "Nginx container $nginx_container not running, skip reopen" 2>/dev/null || true
      fi
      fail2ban-client flushlogs 1>/dev/null || true
  endscript
}
EOF
  if [ "$LOGROTATE_CONFIG_CHANGED" -eq 1 ]; then
      echo_ok "nginx 日志轮转配置已更新"
  else
      echo_info "nginx 日志轮转配置未变化"
  fi

  # 安装日志交给 logrotate 管理，防止反复执行后 /var/log/ufw-install.log 无限增长
  echo_info "写入 logrotate 文件：/etc/logrotate.d/renkx-ufw-install ..."
  LOGROTATE_INSTALL_LOG_CHANGED=0
  write_with_diff /etc/logrotate.d/renkx-ufw-install 0644 LOGROTATE_INSTALL_LOG_CHANGED <<'EOF'
/var/log/ufw-install.log {
  daily
  size 10M
  rotate 4
  missingok
  compress
  delaycompress
  notifempty
  # check_run 每次执行都重新打开日志，rename + create 即可安全工作
  create 0644 root root
}
EOF
  if [ "$LOGROTATE_INSTALL_LOG_CHANGED" -eq 1 ]; then
      echo_ok "安装日志轮转配置已更新"
  else
      echo_info "安装日志轮转配置未变化"
  fi
}

# 安装独立的端口同步脚本和 systemd timer；脚本会在启动时及周期运行时维护自动规则。
install_port_monitor() {
  PORT_HELPER_CHANGED=0
  PORT_SERVICE_CHANGED=0
  PORT_TIMER_CHANGED=0

  write_with_diff /usr/local/sbin/ufw-port-sync.sh 0755 PORT_HELPER_CHANGED < <(
  {
    printf '#!/usr/bin/env bash\nset -Eeuo pipefail\n\n'
    # 与主脚本共用同一份 SSH 端口检测函数，避免两处逻辑不一致。
    declare -f get_current_ssh_ports
    cat <<'EOF'
# 加锁，避免定时器与手动同步同时修改 UFW 规则。
exec 9>/run/ufw-port-sync.lock
flock -w 60 9 || { echo "[ERROR] 等待 UFW 同步锁超时" >&2; exit 1; }

ssh_ports=$(get_current_ssh_ports)

# 合并 SSH 端口与其他监听端口（过滤整个回环段 127.0.0.0/8 和 ::1），排序去重后用于和现有规则比较。
# 注意必须匹配整个 127. 段而非仅 127.0.0.1：systemd-resolved 监听 127.0.0.53、
# Debian 的 hostname 解析常用 127.0.1.1，这些只应本机使用，放行到公网会暴露 DNS 等服务。
desired_ports=$( {
  while IFS= read -r port; do
    [ -n "$port" ] && echo "$port/tcp"
  done < <(tr ',' '\n' <<< "$ssh_ports")
  ss -tunlpH 2>/dev/null |
    awk '$1 ~ /^(tcp|udp)$/ && $5 !~ /^127\./ && $5 !~ /^\[?::1\]?/ {print $1 "\t" $5}' |
    while read -r proto addr; do
      port=$(printf '%s' "$addr" | grep -oE '[0-9]+$') || port=""
      [ -n "$port" ] && echo "$port/$proto"
    done
} | sort -u)

# 只提取现有规则中的端口/协议，不区分 ALLOW/DENY 或方向；已有手工规则不会被改写。
current_all_ports=$(
  ufw status numbered 2>/dev/null |
    awk '
      {
        for (i=1; i<=NF; i++) {
          if ($i ~ /^[0-9]+\/(tcp|udp)$/) {
            print $i
            break
          }
        }
      }
    ' | sort -u
) || current_all_ports=""

# 只把带本 helper 标记的规则视作自动管理规则，后续仅清理这部分过期规则。
current_managed_ports=$(
  ufw status numbered 2>/dev/null |
    awk '
      {
        line=$0
        if (index(line, "# SSH (Auto-sync)") ||
            index(line, "# Auto-sync tcp") ||
            index(line, "# Auto-sync udp")) {
          for (i=1; i<=NF; i++) {
            if ($i ~ /^[0-9]+\/(tcp|udp)$/) {
              print $i
              break
            }
          }
        }
      }
    ' | sort -u
) || current_managed_ports=""

# desired_ports 中尚未出现的规则需要补齐；自动管理但已不再监听的规则需要删除。
missing_ports=$(comm -23 \
  <(printf '%s\n' "$desired_ports") \
  <(printf '%s\n' "$current_all_ports")) || missing_ports=""

stale_managed_ports=$(comm -23 \
  <(printf '%s\n' "$current_managed_ports") \
  <(printf '%s\n' "$desired_ports")) || stale_managed_ports=""

# 无规则差异时直接退出，避免定时器每次都重复修改规则。
if [ -z "$missing_ports" ] && [ -z "$stale_managed_ports" ]; then
  exit 0
fi

# 先添加缺失规则，再删除过期规则：若添加失败，已有的 SSH 放行规则不会被提前删除。
# SSH 监听端口使用专门注释标记，其余监听端口使用通用标记，便于后续识别和清理。
while read -r rule; do
  [ -n "$rule" ] || continue
  proto=${rule##*/}
  port=${rule%/*}
  if [ "$proto" = "tcp" ] && [[ ",$ssh_ports," == *,"$port",* ]]; then
      if ! ufw allow "$rule" comment "SSH (Auto-sync)" >/dev/null; then
          echo "[ERROR] 添加 UFW 自动规则失败: $rule" >&2
          exit 1
      fi
  else
      if ! ufw allow "$rule" comment "Auto-sync $proto" >/dev/null; then
          echo "[ERROR] 添加 UFW 自动规则失败: $rule" >&2
          exit 1
      fi
  fi
done <<< "$missing_ports"

managed_numbers=$(
  ufw status numbered 2>/dev/null |
    awk -v stale_ports="$stale_managed_ports" '
      BEGIN {
        stale_count=split(stale_ports, stale_list, "\n")
        for (i=1; i<=stale_count; i++) stale[stale_list[i]]=1
      }
      {
        line=$0
        if (index(line, "# SSH (Auto-sync)") ||
            index(line, "# Auto-sync tcp") ||
            index(line, "# Auto-sync udp")) {
          number=""
          if (line ~ /^\[[[:space:]]*[0-9]+\]/) {
            number=line
            sub(/^\[[[:space:]]*/, "", number)
            sub(/\].*$/, "", number)
          } else if (line ~ /^[0-9]+\./) {
            number=line
            sub(/\..*$/, "", number)
          }

          for (i=1; i<=NF; i++) {
            if ($i ~ /^[0-9]+\/(tcp|udp)$/ && ($i in stale) && number != "") {
              print number
              break
            }
          }
        }
      }
    ' | sort -rn
) || managed_numbers=""

# UFW 删除规则后编号会变化，因此按编号倒序删除，避免后续编号指向错误规则。
# 同时兼容输出为 "[编号]" 或 "编号." 的 UFW 版本。
while read -r number; do
  [ -n "$number" ] || continue
  if ! ufw --force delete "$number" >/dev/null; then
      echo "[ERROR] 删除 UFW 自动规则失败: $number" >&2
      exit 1
  fi
done <<< "$managed_numbers"

echo "[OK] UFW 自动端口规则已同步"
EOF
  }
  )

  write_with_diff /etc/systemd/system/ufw-port-sync.service 0644 PORT_SERVICE_CHANGED <<'EOF'
[Unit]
Description=Synchronize UFW rules with listening ports
After=network.target ufw.service
ConditionPathExists=/usr/sbin/ufw

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ufw-port-sync.sh
EOF

  # 通过 oneshot 服务定时检查监听端口；60 秒间隔可兼顾端口变更响应与主机负载。
  write_with_diff /etc/systemd/system/ufw-port-sync.timer 0644 PORT_TIMER_CHANGED <<'EOF'
[Unit]
Description=Periodically synchronize UFW listening ports

[Timer]
OnBootSec=60s
OnUnitActiveSec=60s
AccuracySec=1s
Unit=ufw-port-sync.service

[Install]
WantedBy=timers.target
EOF

  if ! systemd_running; then
      echo_warn "非 systemd 运行环境，ufw-port-sync unit 已写入，重启后生效"
      return 0
  fi

  if [ "$PORT_SERVICE_CHANGED" -eq 1 ] || [ "$PORT_TIMER_CHANGED" -eq 1 ]; then
      systemctl daemon-reload || echo_warn "systemctl daemon-reload 失败，unit 将在重启后加载"
  fi

  systemctl enable ufw-port-sync.timer || echo_warn "ufw-port-sync.timer 启用失败"
  if [ "$PORT_TIMER_CHANGED" -eq 1 ] || ! systemctl is-active --quiet ufw-port-sync.timer; then
      systemctl restart ufw-port-sync.timer || echo_warn "ufw-port-sync.timer 重启失败"
  fi
  # helper 或 service 变化时立即执行一次同步，使新逻辑立刻生效
  if [ "$PORT_HELPER_CHANGED" -eq 1 ] || [ "$PORT_SERVICE_CHANGED" -eq 1 ]; then
      systemctl restart ufw-port-sync.service >/dev/null 2>&1 ||
          echo_warn "ufw-port-sync.service 立即同步失败，请查看: journalctl -u ufw-port-sync.service"
  fi
}

# --- 核心同步与维护逻辑 ---
sync_all() {
  FAIL2BAN_CHANGED=0
  local current_ssh_ports
  echo -e "\n\033[1m>>> 正在启动自动化安全配置同步 <<<\033[0m\n"
  # 在改动系统配置或防火墙策略前确认 SSH 监听端口，避免探测失败时继续操作。
  if ! current_ssh_ports=$(get_current_ssh_ports); then
      return 1
  fi

  # --- 环境清理 (幂等性保障) ---
  # 如果检测到旧的 iptables-persistent/netfilter-persistent，则彻底卸载清理，避免干扰 UFW
  # 必须清理 netfilter-persistent，否则重启后旧规则可能覆盖 UFW 规则
  local old_pkgs=""
  for p in iptables-persistent netfilter-persistent; do
    status=$(dpkg-query -W -f='${Status}' "$p" 2>/dev/null) || status=""
    case "$status" in
      "install ok installed"|"deinstall ok config-files") old_pkgs+="$p " ;;
    esac
  done
  if [ -n "$old_pkgs" ]; then
    echo_info "检测到旧的防火墙工具 ($old_pkgs), 正在卸载并迁移至 UFW..."
    check_run "旧防火墙工具卸载" apt_run apt purge -y iptables-persistent netfilter-persistent
    rm -f /etc/iptables/rules.v4 /etc/iptables/rules.v6
  fi

  # --- 核心组件安装 ---
  # 安装 UFW、Fail2ban 和 ipset 工具（ipset 是实现高性能封禁的关键）
  # 自动检测安装缺失组件 (装过了就不再重复安装)
  local deps=(ufw fail2ban ipset python3-pyinotify python3-systemd logrotate iproute2)
  local missing=()
  for pkg in "${deps[@]}"; do
    if [ "$(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null)" != "install ok installed" ]; then missing+=("$pkg"); fi
  done

  if [ ${#missing[@]} -gt 0 ]; then
    echo_info "正在安装缺失组件: ${missing[*]}..."
    # 拆成两次调用：此前 update && install 在同一 AND-list 里，update 失败会让整条 list
    # 非零返回、被 set -e 直接终止，install 根本没跑却无从得知；分开后各自有明确成败
    check_run "软件源更新" apt_run apt update
    check_run "核心组件安装" apt_run apt install -y "${missing[@]}"
  fi

  # 依赖安装完成后再同步 logrotate 配置（logrotate 已在上方依赖中安装）
  sync_logrotate

  # 不执行 reset，避免重复运行时清空自定义规则或中断现有连接
  # UFW 未开启 IPv6 时不会过滤 IPv6 流量，这里自动开启
  if [ -f /etc/default/ufw ] && grep -q '^IPV6=no' /etc/default/ufw; then
      echo_info "开启 UFW IPv6 支持..."
      UFW_DEFAULTS_CHANGED=0
      if write_with_diff /etc/default/ufw 0644 UFW_DEFAULTS_CHANGED < <(sed 's/^IPV6=no/IPV6=yes/' /etc/default/ufw); then
          if [ "$UFW_DEFAULTS_CHANGED" -eq 1 ]; then
              echo_ok "已开启 UFW IPv6 支持"
          fi
      else
          echo_warn "更新 /etc/default/ufw 失败，请手动将 IPV6=no 改为 IPV6=yes"
      fi
  fi

  install_port_monitor

  # 先同步端口放行规则，再应用默认策略并启用，避免新连接在放行规则生效前被拒绝。
  echo_info "正在同步当前监听端口..."
  if ! /usr/local/sbin/ufw-port-sync.sh; then
      echo_warn "UFW 监听端口同步失败，请检查: journalctl -u ufw-port-sync.service"
      return 1
  fi

  echo_info "正在应用 UFW 默认策略并启用..."
  check_run "设置 UFW 默认拒绝入站" ufw --force default deny incoming
  check_run "设置 UFW 默认允许出站" ufw --force default allow outgoing
  # 代理节点需要转发客户端与上游之间的流量，放行 routed（转发）流量。
  # 这与 optimizing_system.sh 里 IP_FORWARD_ENABLED=1 开启内核转发相配套：内核允许转发后，
  # UFW 默认策略也需放行 routed，否则转发连接会被 DROP。
  check_run "设置 UFW 默认允许转发" ufw --force default allow routed
  check_run "启用 UFW" ufw --force enable
  # 重新加载以应用可能变更的 IPv6 设置
  check_run "重新加载 UFW" ufw reload

  echo_info "正在同步 Fail2ban 配置..."

  # 只有当日志文件不存在时才初始化，避免截断或替换 Fail2ban 正在读取的日志。
  if [ ! -f /var/log/fail2ban.log ]; then
      echo_info "初始化 Fail2ban 日志文件..."
      touch /var/log/fail2ban.log
      chmod 640 /var/log/fail2ban.log
      # 确保属组正确（在 Debian/Ubuntu 下通常是 adm 组有权查看日志）；adm 组不存在时
      # chown 会失败，加 || true 避免 set -e 中断后续 fail2ban 配置写入
      chown root:adm /var/log/fail2ban.log 2>/dev/null || true
  fi

  # 幂等修复本机 Hostname 解析，防止 Fail2ban 启动时报“无法解析主机”。
  hn=$(hostname)
  if ! awk -v h="$hn" '$1 == "127.0.0.1" { for (i = 2; i <= NF; i++) if ($i == h) found = 1 } END { exit !found }' /etc/hosts; then
      echo_info "修复 Hostname 解析 ..."
      echo "127.0.0.1    $hn" >> /etc/hosts
  fi

  # --- Nginx 环境预热与存量对齐 ---
  # 预先创建日志目录和文件，使 Fail2ban 能立即启动并监控容器后续写入的日志。
  local nginx_log_dir="/var/log/nginx"
  local nginx_http_error_log="$nginx_log_dir/http_error.log"
  local nginx_http_access_log="$nginx_log_dir/http_access.log"
  local nginx_stream_error_log="$nginx_log_dir/stream_error.log"
  local nginx_stream_access_log="$nginx_log_dir/stream_access.log"
  echo_info "同步 Nginx 日志环境 (处理存量与预热)..."
  [ ! -d "$nginx_log_dir" ] && mkdir -p "$nginx_log_dir"
  chmod 755 "$nginx_log_dir"
  # 当前 666 权限允许容器内 Nginx 写入、宿主机 Fail2ban 读取；同时也允许本机其他用户写入。
  [ ! -f "$nginx_http_error_log" ] && touch "$nginx_http_error_log"
  chmod 666 "$nginx_http_error_log"
  [ ! -f "$nginx_http_access_log" ] && touch "$nginx_http_access_log"
  chmod 666 "$nginx_http_access_log"
  [ ! -f "$nginx_stream_error_log" ] && touch "$nginx_stream_error_log"
  chmod 666 "$nginx_stream_error_log"
  [ ! -f "$nginx_stream_access_log" ] && touch "$nginx_stream_access_log"
  chmod 666 "$nginx_stream_access_log"

  # 同步 Filter 配置
  sync_filters

  # --- Fail2ban jail 配置 ---
  # allowipv6=auto 配合全局 banaction，确保所有同步开启的端口都受 ipset 高性能保护
  write_with_diff /etc/fail2ban/jail.d/00-default.local 0644 FAIL2BAN_CHANGED <<EOF
[DEFAULT]
# 开启对 IPv6 地址的自动检测和封禁支持
allowipv6 = auto
# auto 会按顺序尝试 pyinotify 和 polling 来处理日志文件
# pyinotify 更好，是一个 Python 库，需要安装
backend = auto
# 全局默认动作：使用 ipset 进行精准端口拦截 (不限端口可用 iptables-ipset[type=allports])
banaction = iptables-ipset-proto6[blocktype=DROP]
# 白名单 IP，避免封禁本地或局域网段
ignoreip = 127.0.0.1/8 ::1 192.168.0.0/16 10.0.0.0/8 172.16.0.0/12

[sshd]
enabled = true
# 使用已确认的全部 sshd 监听端口，避免多端口部署只保护其中一个端口。
port = $current_ssh_ports
# 设定日志抓取后端为 systemd，去读取系统的 journald，sshd需要这个
backend = systemd
# 封禁时长：1天
bantime = 1d
# 检测窗口：30分钟内达到 maxretry 次则执行封禁
findtime = 30m
# 允许失败的最大次数：密钥登录下密码失败风险低，放宽以免误操作自锁
maxretry = 5

# 针对 Stream TCP 层探测（127.0.0.1:9）
[nginx-stream-nine-tcp]
enabled = true
action = iptables-ipset[name=nginx-stream-nine-tcp, type=allports, protocol="tcp,udp", blocktype=DROP]
filter = nginx-stream-nine-tcp
logpath = $nginx_stream_error_log
backend = pyinotify
bantime = 1h
findtime = 10m
maxretry = 10

# 针对 Stream UDP 层探测（127.0.0.1:9）
[nginx-stream-nine-udp]
enabled = true
action = iptables-ipset[name=nginx-stream-nine-udp, type=allports, protocol="tcp,udp", blocktype=DROP]
filter = nginx-stream-nine-udp
logpath = $nginx_stream_error_log
backend = pyinotify
bantime = 1h
findtime = 10m
maxretry = 10

# 针对 HTTP 层陷阱（444）
[nginx-444]
enabled = true
action = iptables-ipset[name=nginx-444, type=allports, protocol="tcp,udp", blocktype=DROP]
filter = nginx-http-444
logpath = $nginx_http_access_log
backend = pyinotify
# 444 既包括扫描器，也包括不在白名单内的 UA 访问 /sub/；家人偶发的 444 不应立即封禁，因此阈值放宽到 5 次/10 分钟，封禁 1 天
bantime = 1d
findtime = 10m
maxretry = 5

[nginx-bad-request]
enabled = true
action = iptables-ipset[name=nginx-bad-request, type=allports, protocol="tcp,udp", blocktype=DROP]
filter = nginx-http-bad-request
logpath = $nginx_http_access_log
backend = pyinotify
bantime = 1h
findtime = 10m
maxretry = 5

[nginx-cc]
enabled = true
action = iptables-ipset[name=nginx-cc, type=allports, protocol="tcp,udp", blocktype=DROP]
filter = nginx-http-cc
logpath = $nginx_http_access_log
backend = pyinotify
# 封禁 2 小时
bantime = 2h
# 10 分钟观察期
findtime = 10m
# 允许 100 次请求；高频 CC 主要由 nginx limit_req 兜底，此处仅作为 fail2ban 层的二道防线
maxretry = 100
EOF

  # 重启前先做配置语法校验，避免把正在运行的保护停掉；再确保服务处于运行状态。
  local fail2ban_config_ok=1
  if command -v fail2ban-client >/dev/null 2>&1; then
      if ! fail2ban-client -t >>"$LOG_FILE" 2>&1; then
          echo_warn "Fail2ban 配置校验失败，详见 $LOG_FILE；跳过本次重启/启动"
          fail2ban_config_ok=0
      fi
  fi

  # 确保开机自启：脚本此前只 restart 从不 enable，服务器重启后 fail2ban 不会拉起，
  # SSH 爆破防护随之失效。enable 幂等，重复执行无副作用。
  systemctl enable fail2ban >/dev/null 2>&1 || echo_warn "fail2ban 设置开机自启失败，请手动 systemctl enable fail2ban"
  if [ "$fail2ban_config_ok" -eq 1 ]; then
      if [ "$FAIL2BAN_CHANGED" -eq 1 ] || ! systemctl is-active --quiet fail2ban; then
          if systemctl restart fail2ban >/dev/null 2>&1; then
              if [ "$FAIL2BAN_CHANGED" -eq 1 ]; then
                  echo_ok "Fail2ban 配置已变化并完成重载"
              else
                  echo_ok "Fail2ban 服务未运行，已启动"
              fi
          else
              echo_warn "fail2ban 重启失败，请检查: journalctl -u fail2ban"
          fi
      else
          echo_ok "Fail2ban 配置未变化且服务运行中，无需重启"
      fi
  fi

  # 展示最终 UFW 状态，便于核对脚本同步后的规则。
  echo -e "\n\033[1m--- 当前 UFW 生效规则清单 ---\033[0m"
  ufw status | sed 's/^/  /'
  echo -e "\033[1m-----------------------------\033[0m\n"
  echo_ok "所有加固与端口同步操作已完成！"
}

# --- 执行入口 ---
root_need
sync_all
