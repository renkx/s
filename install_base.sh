#!/bin/bash
# shellcheck disable=SC2329  # 步骤函数通过 run_required_step 间接调用，shellcheck 无法追踪
set -Eeuo pipefail

PATH="/bin:/sbin:/usr/bin:/usr/sbin:/usr/local/bin:/usr/local/sbin:${HOME}/bin"
export PATH
export DEBIAN_FRONTEND=noninteractive
INS="${INS:-apt-get}"

#fonts color
Green="\033[32m"
Red="\033[31m"
Yellow="\033[33m"
# 有背景的绿色
GreenBG="\033[42;37m"
# 有背景的红色
RedBG="\033[41;37m"
Font="\033[0m"

#notification information
Info="${Green}[信息]${Font}"
OK="${Green}[OK]${Font}"
Error="${Red}[错误]${Font}"
Warn="${Yellow}[警告]${Font}"

echo_info() {
  printf '%b %b %s %b\n' "$Info" "$GreenBG" "$*" "$Font"
}

echo_ok() {
  printf '%b %b %s %b\n' "$OK" "$GreenBG" "$*" "$Font"
}

echo_error() {
  printf '%b %b %s %b\n' "$Error" "$RedBG" "$*" "$Font" >&2
}

echo_warn() {
  printf '%b %s %b\n' "$Warn" "$*" "$Font" >&2
}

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
    for lock in /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock /var/cache/apt/archives/lock; do
      fuser -s "$lock" 2>/dev/null && busy=true
    done
    [[ "$busy" == false ]] && return 0
    if (( elapsed >= timeout)); then
      echo_error "等待 APT/DPKG 锁超过 ${timeout} 秒，仍被其他进程占用"
      return 1
    fi
    echo_info "检测到 APT/DPKG 正被占用，${interval} 秒后重试..."
    sleep "$interval"
    elapsed=$((elapsed + interval))
  done
}

# 第一个参数为 apt-get；保留已有配置文件，避免升级时卡在配置文件询问
apt_run() {
  wait_for_apt_lock || return 1
  local apt_bin=$1
  shift
  "$apt_bin" -o "DPkg::Lock::Timeout=${APT_LOCK_WAIT_TIMEOUT:-600}" \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"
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
  if ! mkdir -p "$target_dir"; then
      echo_error "创建目录失败: $target_dir"
      return 1
  fi
  # 临时文件放在目标同目录，写好后 chmod + mv 原子替换，避免中途被中断留下半截配置
  temp=$(mktemp "$target_dir/.renkx-write.XXXXXX") || {
      echo_error "无法创建临时文件: $target_dir"
      return 1
  }
  TEMP_FILES+=("$temp")
  if ! cat > "$temp"; then
      rm -f -- "$temp"
      echo_error "写入临时文件失败: $target"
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
      echo_error "设置临时文件权限失败: $target"
      rm -f -- "$temp"
      return 1
  fi
  if ! mv -f -- "$temp" "$target"; then
      echo_error "原子替换失败: $target"
      rm -f -- "$temp"
      return 1
  fi
  printf -v "$changed_var" 1
}

# shellcheck disable=SC1091
if [ -r /etc/os-release ]; then
  source '/etc/os-release'
else
  echo_error "无法读取 /etc/os-release"
  exit 1
fi

#从VERSION中提取发行版系统的英文名称，为了在debian/ubuntu下添加相对应的Nginx apt源
VERSION=$(echo "${VERSION:-}" | awk -F "[()]" '{print $2}')


# 检测网络
check_network_env() {
  case "${RENKX_NTP_MODE:-auto}" in
    auto)
      ;;
    global)
      ENV_TIP="🌍 海外 (Global)"
      IsGlobal=1
      export IsGlobal
      echo_info "📍 网络定位: $ENV_TIP"
      return
      ;;
    cn)
      ENV_TIP="🇨🇳 国内 (Mainland China)"
      IsGlobal=0
      export IsGlobal
      echo_info "📍 网络定位: $ENV_TIP"
      return
      ;;
    *)
      echo_error "RENKX_NTP_MODE 无效，仅支持 auto、global 或 cn"
      return 1
      ;;
  esac

  [ -n "${IsGlobal:-}" ] && return

  echo_info "🔍 正在分析网络路由 ..."

  # 1. 核心判断：使用 Google 204 服务进行内容校验
  # -L: 跟踪重定向 (防止某些机房劫持到自己的登录页)
  # -w %{http_code}: 只输出 HTTP 状态码
  # --connect-timeout 2: 尝试建立连接的最长等待时间
  # -m 4: 整个请求（包括下载数据）的总限时
  local check_code
  check_code=$(curl -sL --connect-timeout 2 -m 4 -w "%{http_code}" "https://www.google.com/generate_204" -o /dev/null 2>/dev/null) || check_code=""

  if [ "$check_code" = "204" ]; then
    ENV_TIP="🌍 海外 (Global)"
    IsGlobal=1
  else
    # 2. 如果 Google 不通，尝试国内高可靠地址确认是否断网
    # 阿里或百度的 HTTPS 服务在国内是绝对稳定的
    local cn_code
    cn_code=$(curl -sL --connect-timeout 2 -m 3 -w "%{http_code}" "https://www.baidu.com" -o /dev/null 2>/dev/null) || cn_code=""

    if [ "$cn_code" = "200" ]; then
      ENV_TIP="🇨🇳 国内 (Mainland China)"
      IsGlobal=0
    else
      ENV_TIP="🚫 网络连接异常"
      IsGlobal=0
      echo_error "网络探测失败（Google 与百度均不可达），将按国内源配置；如不符合实际请设置 RENKX_NTP_MODE"
    fi
  fi

  export IsGlobal
  echo_info "📍 网络定位: $ENV_TIP"
}

check_system() {
  # 仅支持 Debian 12 / 13，与下方依赖包的版本分支保持一致
  if [[ "${ID:-}" == "debian" ]] && [[ "${VERSION_ID:-}" == "12" || "${VERSION_ID:-}" == "13" ]]; then
    echo_ok "当前系统为 Debian ${VERSION_ID:-} ${VERSION:-}"
    if apt_run "$INS" update; then
      echo_ok "更新软件包索引完成"
    else
      echo_error "更新软件包索引失败"
      return 1
    fi
  else
    echo_error "当前系统为 ${ID:-unknown} ${VERSION_ID:-unknown} ${VERSION:-} 不在支持的系统列表内，安装中断"
    return 1
  fi
}

is_root() {
  if [ "$UID" -eq 0 ]; then
    echo_ok "当前用户是root用户，进入安装流程"
  else
    echo_error "当前用户不是root用户，请切换到root用户后重新执行脚本"
    return 1
  fi
}

chrony_install() {
  # 网络探测依赖 curl，需先确保其已安装
  if ! command -v curl >/dev/null 2>&1; then
      if ! apt_run "$INS" install -y curl; then
          echo_error "安装 curl 失败，无法探测网络环境"
          return 1
      fi
  fi

  # 检查并安装 chrony
  if ! command -v chronyd &>/dev/null && ! command -v chrony &>/dev/null; then
      if ! apt_run "${INS}" -y install chrony; then
          echo_error "安装 chrony 时间同步服务失败"
          return 1
      fi
      echo_ok "安装 chrony 时间同步服务完成"
  fi

  if ! check_network_env; then
      return 1
  fi

  echo_info "正在根据网络环境配置 NTP 源..."

  # --- 核心改进：基于 IsGlobal 动态配置 NTP 源 ---
  if [[ "$IsGlobal" == "1" ]]; then
      # 海外机器：使用 Google 和 Debian 官方源
      local ntp_servers="pool time.google.com iburst
pool time.cloudflare.com iburst
pool 2.debian.pool.ntp.org iburst"
  else
      # 国内机器：首选阿里、腾讯、国家授时中心源
      local ntp_servers="pool ntp.aliyun.com iburst
pool ntp.tencent.com iburst
pool ntp.ntsc.ac.cn iburst"
  fi

  if [ ! -d /etc/chrony/conf.d ]; then
      mkdir -p /etc/chrony/conf.d
  fi

  CHRONY_CHANGED=0
  write_with_diff /etc/chrony/conf.d/renkx.conf 0644 CHRONY_CHANGED <<EOF
$ntp_servers

maxupdateskew 100.0
makestep 1.0 -1
rtcsync
EOF

  mkdir -p /var/log/chrony
  if ! chown _chrony:_chrony /var/log/chrony 2>/dev/null; then
      if ! chown chrony:chrony /var/log/chrony 2>/dev/null; then
          echo_error "设置 Chrony 日志目录权限失败"
          return 1
      fi
  fi

  local service_name="chrony"
  if ! systemctl unmask "$service_name" >/dev/null 2>&1; then
      echo_warn "systemctl unmask $service_name 失败，继续尝试启用服务"
  fi
  if ! systemctl enable "$service_name"; then
      echo_error "启用 $service_name 服务失败"
      return 1
  fi

  if [ "$CHRONY_CHANGED" -eq 1 ]; then
      if ! systemctl restart "$service_name"; then
          echo_error "配置已变化，但重新启动 $service_name 失败"
          return 1
      fi
      echo_ok "Chronyd 配置已变化并重新启动完成"
  elif ! systemctl is-active --quiet "$service_name"; then
      if ! systemctl start "$service_name"; then
          echo_error "启动 $service_name 失败"
          return 1
      fi
      echo_ok "Chronyd 启动完成"
  else
      echo_ok "Chrony 配置未变化，服务保持运行"
  fi

  if timedatectl set-ntp true; then
      echo_ok "设置系统时间同步服务完成"
  else
      echo_warn "timedatectl set-ntp true 失败（Chrony 已启用时不影响时间同步），继续以 Chrony 服务为准"
  fi

  local timezone="${RENKX_TIMEZONE:-Asia/Shanghai}"
  if [[ ! "$timezone" =~ ^[A-Za-z0-9_+./-]+$ ]]; then
      echo_error "RENKX_TIMEZONE 格式无效: $timezone"
      return 1
  fi
  if timedatectl set-timezone "$timezone"; then
      echo_ok "设置时区为 $timezone 完成"
  else
      echo_error "设置时区为 $timezone 失败"
      return 1
  fi

  chronyc burst 4/4 >/dev/null 2>&1 || true
  chronyc makestep >/dev/null 2>&1 || true

  echo_ok "等待 Chrony 同步时间中 ..."
  local max_wait="${RENKX_CHRONY_WAIT:-60}"
  if [[ ! "$max_wait" =~ ^[0-9]+$ ]]; then
      echo_error "RENKX_CHRONY_WAIT 必须是非负整数，当前值: $max_wait"
      return 1
  fi
  local interval=2
  local elapsed=0
  local tracking_info ref_id offset is_sync leap_status

  while true; do
    tracking_info=$(chronyc tracking 2>/dev/null || true)
    ref_id=$(echo "$tracking_info" | awk -F': ' '/Reference ID/ {print $2}' | awk '{print $1}')
    leap_status=$(echo "$tracking_info" | awk -F': ' '/Leap status/ {print $2}' | tr -d ' ')

    # 必须同时满足：Leap status=Normal 且 Reference ID 不是全零，避免未同步时误判为已完成
    if [[ "$leap_status" == "Normal" && -n "$ref_id" && "$ref_id" != "00000000" && "$ref_id" != "0.0.0.0" ]]; then
        offset=$(echo "$tracking_info" | awk '/System time/ {print $4}')
        if [[ -n "$offset" ]]; then
            is_sync=$(echo "$offset" | awk '{ abs = ($1 < 0 ? -$1 : $1); if (abs < 1.0) print "yes"; else print "no" }')

            if [[ "$is_sync" == "yes" ]]; then
                echo_ok "时间同步完成，当前服务器: ${ref_id}，偏差: ${offset} 秒"
                break
            fi
        fi
    fi

    sleep "$interval"
    elapsed=$((elapsed + interval))
    if [[ $elapsed -ge $max_wait ]]; then
        if [[ "$leap_status" == "Normal" && -n "$ref_id" && "$ref_id" != "00000000" && "$ref_id" != "0.0.0.0" ]]; then
            echo_error "达到等待上限，已连接源 ${ref_id}，但偏差仍为 ${offset:-未知} 秒，请稍后执行 chronyc tracking 复查"
            return 1
        fi
        echo_error "时间同步握手超时。建议检查机器 UDP 123 端口出站权限。"
        return 1
    fi
  done

  chronyc sources -v || true
  chronyc tracking -v || true
  date
  echo_ok "查看最终系统时间完成"
}

# 设定自动更新
update_unattended_upgrades() {
  local file_20="/etc/apt/apt.conf.d/20auto-upgrades"
  local file_99="/etc/apt/apt.conf.d/99-renkx-unattended-upgrades"
  local timer_conf_dir="/etc/systemd/system/apt-daily-upgrade.timer.d"
  local timer_conf_file="$timer_conf_dir/override.conf"
  local upgrade_time="${RENKX_UPGRADE_TIME:-02:00}"
  local upgrade_delay="${RENKX_UPGRADE_DELAY:-0}"
  local unattended_days="${RENKX_UNATTENDED_DAYS:-3}"

  if [[ ! "$upgrade_time" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
    echo_error "RENKX_UPGRADE_TIME 格式无效，应为 HH:MM"
    return 1
  fi
  if [[ ! "$upgrade_delay" =~ ^[0-9]+$ ]] || [[ ! "$unattended_days" =~ ^[0-9]+$ ]]; then
    echo_error "RENKX_UPGRADE_DELAY 与 RENKX_UNATTENDED_DAYS 必须为非负整数"
    return 1
  fi

  if ! apt_run "$INS" install -y unattended-upgrades; then
    echo_error "安装 unattended-upgrades 失败"
    return 1
  fi

  write_with_diff "$file_20" 0644 AUTO_UPGRADE_CHANGED <<EOF
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "$unattended_days";
APT::Periodic::AutocleanInterval "1";
APT::Periodic::CleanInterval "1";
EOF

  write_with_diff "$file_99" 0644 UNATTENDED_UPGRADE_CHANGED <<EOF
Unattended-Upgrade::AutoFixInterruptedDpkg "true";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-New-Unused-Dependencies "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
EOF

  if ! unattended-upgrades --dry-run >/dev/null 2>&1; then
      echo_error "unattended-upgrades 配置校验失败，请检查 $file_20 和 $file_99"
      return 1
  fi

  if ! mkdir -p "$timer_conf_dir"; then
      echo_error "创建自动更新 Timer 配置目录失败"
      return 1
  fi

  write_with_diff "$timer_conf_file" 0644 TIMER_CHANGED <<EOF
[Timer]
OnCalendar=
OnCalendar=$upgrade_time
RandomizedDelaySec=$upgrade_delay
EOF

  if ! systemctl daemon-reload ||
     ! systemctl enable --now apt-daily-upgrade.timer ||
     ! systemctl restart apt-daily-upgrade.timer; then
      echo_error "配置或启动 apt-daily-upgrade.timer 失败"
      return 1
  fi

  echo "--- 定时器下次执行预测 ---"
  systemctl list-timers apt-daily-upgrade.timer --no-pager || true
  echo_ok "配置自动更新工具 unattended-upgrades 完成"
}

# 依赖安装
dependency_install() {
  # 预设 iperf3 不启动 daemon（自动选择 N）
  if command -v debconf-set-selections >/dev/null 2>&1; then
      echo "iperf3 iperf3/start_daemon boolean false" | debconf-set-selections || echo_warn "iperf3 preseed 写入失败，继续安装"
  else
      echo_warn "debconf-set-selections 不存在，跳过 iperf3 preseed"
  fi

  local core_packages=(
    wget zsh vim curl net-tools lsof screen jq bc vnstat
    bind9-dnsutils iperf3 git cron
  )

  if dpkg --compare-versions "${VERSION_ID:-0}" ge "13"; then
    core_packages+=(libpcre2-dev zlib1g-dev)
  else
    core_packages+=(libpcre3 libpcre3-dev zlib1g-dev)
  fi

  local package
  for package in "${core_packages[@]}"; do
    if ! apt-cache show "$package" >/dev/null 2>&1; then
      echo_error "核心软件包 $package 在当前软件源中不可用"
      return 1
    fi
  done

  if apt_run "${INS}" install -y "${core_packages[@]}"; then
    echo_ok "安装核心基础依赖完成"
  else
    echo_error "安装核心基础依赖失败"
    return 1
  fi

  local optional_packages=() package
  for package in htop iftop btop gdu; do
    if apt-cache show "$package" >/dev/null 2>&1; then
      optional_packages+=("$package")
    else
      echo_error "可选工具 $package 在当前软件源中不可用，已跳过"
    fi
  done

  if [ "${#optional_packages[@]}" -gt 0 ]; then
    if apt_run "${INS}" install -y "${optional_packages[@]}"; then
      echo_ok "安装可选工具 ${optional_packages[*]} 完成"
    else
      echo_error "批量安装可选工具失败，逐个重试"
      for package in "${optional_packages[@]}"; do
        if apt_run "${INS}" install -y "$package"; then
          echo_ok "安装可选工具 $package 完成"
        else
          echo_error "安装可选工具 $package 失败，已跳过"
        fi
      done
    fi
  fi

  if systemctl enable --now cron; then
    echo_ok "启动 cron 服务完成"
  else
    echo_error "启动 cron 服务失败"
    return 1
  fi
}

# /etc/rc.local 开启启动程序开启
rc_local_enable() {
# 不存在才处理
if [[ ! -f /etc/rc.local ]]; then
  if ! cat <<EOF >/etc/rc.local
#!/bin/sh -e
#
# rc.local
#
# This script is executed at the end of each multiuser runlevel.
# Make sure that the script will "exit 0" on success or any other
# value on error.
#
# In order to enable or disable this script just change the execution
# bits.
#
# By default this script does nothing.

exit 0
EOF
  then
    echo_error "创建 /etc/rc.local 文件失败"
    return 1
  fi

fi

# 权限单独检查：即使 rc.local 已存在也要保证可执行
if [[ ! -x /etc/rc.local ]]; then
  if chmod +x /etc/rc.local; then
    echo_ok "设置 /etc/rc.local 可执行权限完成"
  else
    echo_error "设置 /etc/rc.local 可执行权限失败"
    return 1
  fi
fi

if ! systemctl enable --now rc-local >/dev/null 2>&1; then
  echo_warn "rc-local 服务不可用或启用失败，跳过开机启动配置"
else
  echo_ok "rc-local 设置开机启动完成"
fi

##### /etc/resolv.conf 防覆盖（仅 dhclient 环境需要；Debian 13 默认不使用 dhclient，此处自动跳过）#####
if ! command -v dhclient >/dev/null 2>&1; then
  echo "dhclient 未安装，跳过 resolv.conf hook"
else
# 使用 DHCP 钩子，禁止修改 /etc/resolv.conf
  if [[ ! -f /etc/dhcp/dhclient-enter-hooks.d/nodnsupdate ]]; then
    if ! mkdir -p /etc/dhcp/dhclient-enter-hooks.d ||
       ! cat <<EOF >/etc/dhcp/dhclient-enter-hooks.d/nodnsupdate
#!/bin/sh
# 禁止 dhclient 修改 /etc/resolv.conf
make_resolv_conf(){
    :
}
EOF
    then
      echo_error "创建 dhclient DNS 防覆盖钩子失败"
      return 1
    fi

    if chmod +x /etc/dhcp/dhclient-enter-hooks.d/nodnsupdate; then
      echo_ok "创建 dhclient DNS 防覆盖钩子完成"
    else
      echo_error "设置 dhclient DNS 防覆盖钩子权限失败"
      return 1
    fi
  fi
fi

}

# 步骤直接调用（不放在 if/|| 中），使 set -e 生效；任何未处理的失败都会触发 ERR 陷阱并以 1 退出
on_error() {
  echo_error "执行失败 (退出码: $1, 行: $2): $3"
  echo_error "基础环境初始化失败，统一退出码: 1"
  exit 1
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

run_required_step() {
  local description=$1
  shift

  echo_info "正在执行: $description"
  "$@"
  echo_ok "$description 完成"
}

install_base() {
  run_required_step "检查 root 用户" is_root
  run_required_step "检查并更新系统" check_system
  run_required_step "配置 Chrony 时间同步" chrony_install
  run_required_step "安装基础依赖" dependency_install
  run_required_step "配置自动安全更新" update_unattended_upgrades
  run_required_step "配置 rc.local 和 DHCP DNS 策略" rc_local_enable

  echo_ok "基础环境初始化全部完成"
}

install_base
exit 0
