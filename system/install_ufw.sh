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
judge() { if [ $? -eq 0 ]; then echo_ok "$1 成功"; else echo "[ERROR] $1 失败"; exit 1; fi }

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

# 将标准输入写入目标文件；内容变化时显示 diff、安装指定权限，并设置调用方的变更标志。
# changed_var 是变量名，printf -v 会在调用作用域中更新对应标志。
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

# --- 全局变量获取 ---
# 获取当前 SSH 服务实际监听的端口；无法确认时失败，禁止猜测默认端口
get_current_ssh_ports() {
  local listeners ports

  if ! command -v ss >/dev/null 2>&1; then
    echo "[ERROR] 找不到 ss 命令，无法确认 SSH 监听端口" >&2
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

  if [ -z "$ports" ]; then
    echo "[ERROR] 未检测到 sshd 的 TCP 监听端口，拒绝继续配置防火墙" >&2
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
# 1. 增加了对 HTTP 版本的匹配，更加严谨
# 2. 依然保留 200/3xx，作为 CC 的兜底逻辑
failregex = ^<HOST> - \S+ \[.*\] "(?:GET|POST|HEAD|OPTIONS) \S+ HTTP/\d(?:\.\d)?" (?:200|301|302|404|403|429)

# 覆盖所有常见的静态资源后缀
ignoreregex = \.(?:jpg|jpeg|png|gif|ico|css|js|woff2?|ttf|svg|mp4|webm|map|json|xml)(?:\?.*)?(?=\s|")
EOF

  echo_ok "fail2ban 过滤器同步完成"
}

# --- 同步 logrotate 配置 ---
sync_logrotate() {
  LOGROTATE_CHANGED=0
  # 冥等性 创建logrotate定时执行配置补丁目录
  mkdir -p /etc/systemd/system/logrotate.timer.d/
  # 覆盖 /lib/systemd/system/logrotate.timer 的默认配置
  # 确保 logrotate 每小时检查一次，防止突发流量撑爆磁盘
  write_with_diff /etc/systemd/system/logrotate.timer.d/override.conf 0644 LOGROTATE_CHANGED <<EOF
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

  if [ "$LOGROTATE_CHANGED" -eq 1 ]; then
      systemctl daemon-reload
      systemctl restart logrotate.timer
      echo_ok "已将 logrotate.timer 检查频率提升至每小时 (带 20min 随机延迟)"
  else
      echo_ok "logrotate.timer 配置未变化"
  fi

  # 如果宿主机没有 Nginx 的轮转配置，则创建一个通用的；missingok 允许日志暂时不存在。
  echo_info "写入 logrotate 文件：/etc/logrotate.d/nginx-docker ..."
  write_with_diff /etc/logrotate.d/nginx-docker 0644 LOGROTATE_CHANGED <<EOF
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
      # 容器内日志重开
      docker exec nginx nginx -s reopen 2>/dev/null || true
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
  notifempty
  create 666 root root
  sharedscripts
  postrotate
      docker exec nginx nginx -s reopen 2>/dev/null || true
      fail2ban-client flushlogs 1>/dev/null || true
  endscript
}
EOF
}

# 安装独立的端口同步脚本和 systemd timer；脚本会在启动时及周期运行时维护自动规则。
install_port_monitor() {
  PORT_HELPER_CHANGED=0
  PORT_SERVICE_CHANGED=0
  PORT_TIMER_CHANGED=0

  write_with_diff /usr/local/sbin/ufw-port-sync.sh 0755 PORT_HELPER_CHANGED <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail

# 此函数随独立 helper 一起安装，因此不能依赖主安装脚本中的函数定义。
get_current_ssh_ports() {
  local listeners ports

  if ! command -v ss >/dev/null 2>&1; then
    echo "[ERROR] 找不到 ss 命令，无法确认 SSH 监听端口" >&2
    return 1
  fi

  if ! listeners=$(ss -H -ltnp 2>/dev/null); then
    echo "[ERROR] 读取监听端口失败，无法确认 SSH 监听端口" >&2
    return 1
  fi

  # ss 的本地地址在第 4 列；提取 sshd 进程的端口并去重，输出逗号分隔列表。
  ports=$(awk '$0 ~ /sshd/ {
    address = $4
    sub(/^.*:/, "", address)
    if (address ~ /^[0-9]+$/) print address
  }' <<< "$listeners" | sort -un | paste -sd, -)

  if [ -z "$ports" ]; then
    echo "[ERROR] 未检测到 sshd 的 TCP 监听端口，拒绝继续同步 UFW 规则" >&2
    return 1
  fi

  printf '%s\n' "$ports"
}

ssh_ports=$(get_current_ssh_ports)

# 若 UFW 尚未启用，在规则添加完成后启用，避免先启用再补 SSH 放行规则。
ensure_ufw_enabled() {
  if ! ufw status 2>/dev/null | grep -q '^Status: active'; then
      printf 'y\n' | ufw enable >/dev/null
  fi
}

# 合并 SSH 端口与其他监听端口（过滤 127.0.0.1 和 ::1），排序去重后用于和现有规则比较。
desired_ports=$( {
  while IFS= read -r port; do
    [ -n "$port" ] && echo "$port/tcp"
  done < <(tr ',' '\n' <<< "$ssh_ports")
  ss -tunlpH 2>/dev/null |
    awk '$1 ~ /^(tcp|udp)$/ && $5 !~ /127\.0\.0\.1/ && $5 !~ /::1/ {print $1 "\t" $5}' |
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

  # 无规则差异时避免重复修改规则，但仍确保 UFW 处于启用状态。
if [ -z "$missing_ports" ] && [ -z "$stale_managed_ports" ]; then
  echo "[INFO] UFW 自动端口规则未变化"
  ensure_ufw_enabled
  exit 0
fi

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

ensure_ufw_enabled
echo "[OK] UFW 自动端口规则已同步"
EOF

  write_with_diff /etc/systemd/system/ufw-port-sync.service 0644 PORT_SERVICE_CHANGED <<'EOF'
[Unit]
Description=Synchronize UFW rules with listening ports
After=network.target ufw.service
ConditionPathExists=/usr/sbin/ufw

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/ufw-port-sync.sh
EOF

  # 通过 oneshot 服务定时检查监听端口；30 秒间隔可兼顾端口变更响应与主机负载。
  write_with_diff /etc/systemd/system/ufw-port-sync.timer 0644 PORT_TIMER_CHANGED <<'EOF'
[Unit]
Description=Periodically synchronize UFW listening ports

[Timer]
OnBootSec=30s
OnUnitActiveSec=30s
AccuracySec=1s
Unit=ufw-port-sync.service

[Install]
WantedBy=timers.target
EOF

  if [ "$PORT_SERVICE_CHANGED" -eq 1 ] || [ "$PORT_TIMER_CHANGED" -eq 1 ]; then
      systemctl daemon-reload
  fi

  if [ "$PORT_TIMER_CHANGED" -eq 1 ]; then
      systemctl enable ufw-port-sync.timer
      systemctl restart ufw-port-sync.timer
  else
      systemctl enable --now ufw-port-sync.timer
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

  # 同步 logrotate 配置
  sync_logrotate

  # --- 环境清理 (幂等性保障) ---
  # 如果检测到旧的 iptables-persistent/netfilter-persistent，则彻底卸载清理，避免干扰 UFW
  # 必须清理 netfilter-persistent，否则重启后旧规则可能覆盖 UFW 规则
  if dpkg -l | grep -Eq '^(ii|rc)[[:space:]]+(iptables-persistent|netfilter-persistent)[[:space:]]'; then
    echo_info "检测到旧的防火墙工具，正在卸载并迁移至 UFW..."
    export DEBIAN_FRONTEND=noninteractive
    apt_run apt purge iptables-persistent netfilter-persistent -y >/dev/null 2>&1
    rm -f /etc/iptables/rules.v4 /etc/iptables/rules.v6
  fi

  # --- 核心组件安装 ---
  # 安装 UFW、Fail2ban 和 ipset 工具（ipset 是实现高性能封禁的关键）
  # 自动检测安装缺失组件 (装过了就不再重复安装)
  local deps=(ufw fail2ban ipset python3-pyinotify)
  local missing=()
  for pkg in "${deps[@]}"; do
    if ! dpkg -l | grep -q "ii  $pkg "; then missing+=("$pkg"); fi
  done

  if [ ${#missing[@]} -gt 0 ]; then
    echo_info "正在安装缺失组件: ${missing[*]}..."
    apt_run apt update >/dev/null 2>&1 && apt_run apt install -y "${missing[@]}" >/dev/null 2>&1
    judge "核心组件安装"
  fi

  # 不执行 reset，避免重复运行时清空自定义规则或中断现有连接
  echo_info "正在应用 UFW 默认策略..."
  ufw --force default deny incoming > /dev/null
  ufw --force default allow outgoing > /dev/null

  install_port_monitor

  echo_info "正在同步当前监听端口..."
  if ! /usr/local/sbin/ufw-port-sync.sh; then
      echo_warn "UFW 监听端口同步失败，请检查: journalctl -u ufw-port-sync.service"
      return 1
  fi

  echo_info "正在同步 Fail2ban 配置..."

  # 只有当日志文件不存在时才初始化，避免截断或替换 Fail2ban 正在读取的日志。
  if [ ! -f /var/log/fail2ban.log ]; then
      echo_info "初始化 Fail2ban 日志文件..."
      touch /var/log/fail2ban.log
      chmod 640 /var/log/fail2ban.log
      # 确保属组正确（在 Debian/Ubuntu 下通常是 adm 组有权查看日志）
      chown root:adm /var/log/fail2ban.log 2>/dev/null
  fi

  # 幂等修复本机 Hostname 解析，防止 Fail2ban 启动时报“无法解析主机”。
  hn=$(hostname)
  if ! grep -q "127.0.0.1.*$hn" /etc/hosts; then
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
[Definition]
# 开启对 IPv6 地址的自动检测和封禁支持
allowipv6 = auto

[DEFAULT]
# auto 会按顺序尝试 pyinotify 和 polling 来处理日志文件
# pyinotify 更好，是一个 Python 库，需要安装
backend = auto
# 全局默认动作：使用 ipset 进行精准端口拦截 (不限端口则使用 iptables-ipset-proto6-allports)
banaction = iptables-ipset-proto6[blocktype=DROP]
# 白名单 IP，避免封禁本地或局域网段
ignoreip = 127.0.0.1/8 ::1 192.168.0.0/16 10.0.0.0/8 172.16.0.0/12

[sshd]
enabled = true
# 使用已确认的全部 sshd 监听端口，避免多端口部署只保护其中一个端口。
port = $current_ssh_ports
# 设定日志抓取后端为 systemd，去读取系统的 journald，sshd需要这个
backend = systemd
# 封禁时长：30天
bantime = 30d
# 检测窗口：30分钟内达到 maxretry 次则执行封禁
findtime = 30m
# 允许失败的最大次数
maxretry = 2

# 针对 Stream TCP 层探测（127.0.0.1:9）
[nginx-stream-nine-tcp]
enabled = true
# 1. 显式拆分 Action，确保同时封锁 TCP 和 UDP (HTTP/3)
# 2. 使用数字端口 80,443 避免服务名解析失败
action = iptables-ipset-proto6[name=nginx-stream-nine, protocol=tcp, port="80,443", actname=nginx-stream-nine-tcp-t, blocktype=DROP]
         iptables-ipset-proto6[name=nginx-stream-nine, protocol=udp, port="80,443", actname=nginx-stream-nine-udp-t, blocktype=DROP]
filter = nginx-stream-nine-tcp
logpath = $nginx_stream_error_log
backend = pyinotify
bantime = 1h
findtime = 10m
maxretry = 10

# 针对 Stream UDP 层探测（127.0.0.1:9）
[nginx-stream-nine-udp]
enabled = true
# 1. 显式拆分 Action，确保同时封锁 TCP 和 UDP (HTTP/3)
# 2. 使用数字端口 80,443 避免服务名解析失败
action = iptables-ipset-proto6[name=nginx-stream-nine, protocol=tcp, port="80,443", actname=nginx-stream-nine-tcp-u, blocktype=DROP]
         iptables-ipset-proto6[name=nginx-stream-nine, protocol=udp, port="80,443", actname=nginx-stream-nine-udp-u, blocktype=DROP]
filter = nginx-stream-nine-udp
logpath = $nginx_stream_error_log
backend = pyinotify
bantime = 1h
findtime = 10m
maxretry = 100

# 针对 HTTP 层陷阱（444）
[nginx-444]
enabled = true
# 1. 显式拆分 Action，确保同时封锁 TCP 和 UDP (HTTP/3)
# 2. 使用数字端口 80,443 避免服务名解析失败
action = iptables-ipset-proto6[name=nginx-444, protocol=tcp, port="80,443", actname=nginx-444-tcp, blocktype=DROP]
         iptables-ipset-proto6[name=nginx-444, protocol=udp, port="80,443", actname=nginx-444-udp, blocktype=DROP]
filter = nginx-http-444
logpath = $nginx_http_access_log
backend = pyinotify
# 既然是手动 return 444 的，误伤概率极低，可以设得严一点
bantime = 30d
findtime = 10m
maxretry = 2

[nginx-bad-request]
enabled = true
# 1. 显式拆分 Action，确保同时封锁 TCP 和 UDP (HTTP/3)
# 2. 使用数字端口 80,443 避免服务名解析失败
action = iptables-ipset-proto6[name=nginx-bad-request, protocol=tcp, port="80,443", actname=nginx-bad-request-tcp, blocktype=DROP]
         iptables-ipset-proto6[name=nginx-bad-request, protocol=udp, port="80,443", actname=nginx-bad-request-udp, blocktype=DROP]
filter = nginx-http-bad-request
logpath = $nginx_http_access_log
backend = pyinotify
bantime = 1h
findtime = 10m
maxretry = 5

[nginx-cc]
enabled = true
# 1. 显式拆分 Action，确保同时封锁 TCP 和 UDP (HTTP/3)
# 2. 使用数字端口 80,443 避免服务名解析失败
action = iptables-ipset-proto6[name=nginx-cc, protocol=tcp, port="80,443", actname=nginx-cc-tcp, blocktype=DROP]
         iptables-ipset-proto6[name=nginx-cc, protocol=udp, port="80,443", actname=nginx-cc-udp, blocktype=DROP]
filter = nginx-http-cc
logpath = $nginx_http_access_log
backend = pyinotify
# 封禁 2 小时
bantime = 2h
# 10 分钟观察期
findtime = 10m
# 允许 1000 次请求 (排除掉图片 js 后，1000 次足以应对绝大多数高频)
maxretry = 1000
EOF

  # recidive 累犯封禁配置目前刻意禁用：以下内容只输出到 /dev/null，不会写入配置或生效。
  # 若要启用，应将其写入独立 jail 文件，并先验证 action 与协议设置。
  cat <<EOF >/dev/null
[recidive]
enabled = true
logpath = /var/log/fail2ban.log
filter = recidive
# 既然是惯犯，直接封锁所有端口，不给任何试探机会，所以用的 allports
banaction = iptables-ipset-proto6-allports
# 默认只有tcp，这块需要封禁全协议，把udp也阻挡了
protocol = all
# 封禁时长：365天
bantime  = 365d
# 检测窗口：7天内达到 maxretry 次则执行封禁
findtime  = 7d
maxretry = 2
EOF

  # 仅在 Fail2ban 配置文件发生变化时重启服务，避免无意义的中断。
  if [ "$FAIL2BAN_CHANGED" -eq 1 ]; then
      systemctl restart fail2ban >/dev/null 2>&1
      echo_ok "Fail2ban 配置已变化并完成重载"
  else
      echo_ok "Fail2ban 配置未变化，无需重启"
  fi

  # 展示最终 UFW 状态，便于核对脚本同步后的规则。
  echo -e "\n\033[1m--- 当前 UFW 生效规则清单 ---\033[0m"
  ufw status | sed 's/^/  /'
  echo -e "\033[1m-----------------------------\033[0m\n"
  echo_ok "所有加固与端口同步操作已完成！"
}

# --- 执行入口 ---
case "${1:-}" in
  *)
    sync_all
    ;;
esac