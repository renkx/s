#!/bin/bash
# 可选环境变量：
#   KEEP_UNAME=1   保留发行版自带的 /etc/update-motd.d/10-uname
#   KEEP_NEWS=1    保留发行版自带的 /etc/update-motd.d/50-motd-news
set -Eeuo pipefail

PATH=/bin:/sbin:/usr/bin:/usr/sbin:/usr/local/bin:/usr/local/sbin:"${HOME:-/root}/bin"
export PATH

Green="\033[32m"
Red="\033[31m"
# 有背景的绿色
GreenBG="\033[42;37m"
# 有背景的红色
RedBG="\033[41;37m"
Font="\033[0m"

OK="${Green}[OK]${Font}"
Error="${Red}[错误]${Font}"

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

# 首次覆盖已有 MOTD 文件时保存一份原始副本，便于回滚
BACKUP_DIR="/var/backups/renkx"

backup_file_once() {
  local target=$1
  local backup="$BACKUP_DIR/${target#/}"
  [ -f "$target" ] || return 0
  [ -e "$backup" ] && return 0
  if mkdir -p "$(dirname "$backup")" && cp -a -- "$target" "$backup"; then
      echo -e "${OK} ${GreenBG} 已备份原文件到: $backup ${Font}"
  else
      echo -e "${Error} ${RedBG} 备份原文件失败: $target ${Font}" >&2
  fi
  return 0
}

write_with_diff() {
  local target=$1
  local mode=$2
  local target_dir temp
  target_dir=$(dirname "$target")
  if ! mkdir -p "$target_dir"; then
      echo -e "${Error} ${RedBG} 创建目录失败: $target_dir ${Font}" >&2
      return 1
  fi
  # 临时文件放在目标同目录，写好后 chmod + mv 原子替换，避免中断留下半截脚本
  temp=$(mktemp "$target_dir/.renkx-write.XXXXXX") || {
      echo -e "${Error} ${RedBG} 无法创建临时文件: $target_dir ${Font}" >&2
      return 1
  }
  TEMP_FILES+=("$temp")
  if ! cat > "$temp"; then
      rm -f -- "$temp"
      echo -e "${Error} ${RedBG} 写入临时文件失败: $target ${Font}" >&2
      return 1
  fi

  if [ -f "$target" ] && cmp -s "$target" "$temp"; then
      echo -e "${OK} ${GreenBG} $target 内容未变化 ${Font}"
      rm -f -- "$temp"
      return 0
  fi

  if [ -f "$target" ]; then
      echo -e "${OK} ${GreenBG} $target 将发生变化 ${Font}"
      diff -u "$target" "$temp" || true
      backup_file_once "$target"
  else
      echo -e "${OK} ${GreenBG} 新建 $target ${Font}"
  fi
  if ! chmod "$mode" "$temp"; then
      echo -e "${Error} ${RedBG} 设置临时文件权限失败: $target ${Font}" >&2
      rm -f -- "$temp"
      return 1
  fi
  if ! mv -f -- "$temp" "$target"; then
      echo -e "${Error} ${RedBG} 原子替换失败: $target ${Font}" >&2
      rm -f -- "$temp"
      return 1
  fi
}

ensure_motd_runtime() {
  install -d -m 0755 /run/update-motd
}

# 探测 motd 运行时依赖的命令。此前完全没检查：例如裸镜像无 curl 时公网 IP 永远显示
# "未获取到"，用户会误以为是网络问题而非缺命令。必需命令缺失直接报错，可选命令缺失只提示降级。
check_dependencies() {
  local missing=() optional_missing=() cmd
  for cmd in dpkg awk sed grep sort df uname mktemp find date cat chmod mv rm; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done
  for cmd in curl ip tc uptime who nproc lsb_release; do
    command -v "$cmd" >/dev/null 2>&1 || optional_missing+=("$cmd")
  done

  if [ ${#missing[@]} -gt 0 ]; then
    echo -e "${Error} ${RedBG} 缺少 motd 必需命令: ${missing[*]} ${Font}" >&2
    exit 1
  fi
  if [ ${#optional_missing[@]} -gt 0 ]; then
    echo -e "${OK} ${GreenBG} 提示：缺少 ${optional_missing[*]}，对应信息项将降级或留空（uptime 缺失会自动回退 /proc/uptime）${Font}"
  fi
  return 0
}

# 目标文件若是 dpkg 维护的 conffile，覆盖后 apt 升级该包会提示冲突或还原定制。
# 仅提醒，不阻断（Debian 上 00-header/90-footer 通常不存在，不会触发；Ubuntu 上属 base-files）。
warn_if_conffile() {
  local target=$1 pkg=""
  command -v dpkg >/dev/null 2>&1 || return 0
  [ -e "$target" ] || return 0
  pkg=$(dpkg -S "$target" 2>/dev/null | sed 's/:.*//') || pkg=""
  [ -n "$pkg" ] || return 0
  # 避免 grep -q 在 pipefail 管道中的 SIGPIPE 竞态。Conffiles 每行格式为 " 路径 哈希"，
  # 用 awk 提取第一列路径后按整行精确匹配，避免 /etc/motd 误配 /etc/motd.d 之类前缀
  local conffile_paths=""
  conffile_paths=$(dpkg-query -W -f='${Conffiles}\n' "$pkg" 2>/dev/null | awk 'NF {print $1}') || conffile_paths=""
  case $'\n'"$conffile_paths"$'\n' in
    *$'\n'"$target"$'\n'*)
      echo -e "${OK} ${GreenBG} 注意：$target 是 $pkg 的 conffile，覆盖后 apt 升级该包可能提示冲突${Font}"
      ;;
  esac
  return 0
}

# 禁用发行版自带的冗余 motd 脚本：去掉可执行位即可让 run-parts 跳过，不删除文件、便于恢复。
# keep_var 指定的环境变量设为 1 时保留该脚本。
disable_distro_script() {
  local script=$1 keep_var=$2
  local path="/etc/update-motd.d/$script"
  [ -e "$path" ] || [ -L "$path" ] || return 0
  if [ "${!keep_var:-0}" = "1" ]; then
    echo -e "${OK} ${GreenBG} 按 $keep_var=1 保留 $path${Font}"
    return 0
  fi
  if [ -L "$path" ]; then
    echo -e "${Error} ${RedBG} 跳过符号链接 $path（避免 chmod 修改链接目标）${Font}" >&2
    return 0
  fi
  if [ ! -x "$path" ]; then
    echo -e "${OK} ${GreenBG} 脚本 $path 已处于禁用状态${Font}"
    return 0
  fi
  if ! chmod -x "$path" 2>/dev/null; then
    echo -e "${Error} ${RedBG} 无法禁用 $path${Font}" >&2
    return 1
  fi
  echo -e "${OK} ${GreenBG} 已禁用冗余脚本 $path（设 $keep_var=1 可恢复）${Font}"
  return 0
}

# 检查当前用户是否为 root 用户
if [ "$EUID" -ne 0 ]; then
  echo -e "${Error} ${RedBG} 请使用 root 用户身份运行此脚本 ${Font}" >&2
  exit 1
fi

# 更新motd
update_motd() {
  check_dependencies
  ensure_motd_runtime
  # 只替换本脚本管理的文件，保留 Debian 自带的其他 MOTD 脚本
  mkdir -p /etc/update-motd.d/
  rm -f /run/motd.dynamic
  # 目标若是 dpkg conffile，覆盖前提示升级冲突风险
  warn_if_conffile /etc/update-motd.d/00-header
  warn_if_conffile /etc/update-motd.d/90-footer
  # Debian base-files 自带的 10-uname 与本脚本 00-header 的 OS/内核行重复，默认禁用
  disable_distro_script 10-uname KEEP_UNAME
  # Ubuntu 的 50-motd-news 会拉取 Canonical 广告，默认禁用
  disable_distro_script 50-motd-news KEEP_NEWS

    write_with_diff /etc/update-motd.d/00-header 0755 <<'EOF'
#!/bin/sh

# ---------- 彩色设置 ----------
GREEN="\033[0;32m"
CYAN="\033[0;36m"
RESET="\033[0m"

# ---------- 系统信息 ----------
# 系统发行版描述
if [ -z "${DISTRIB_DESCRIPTION:-}" ] && [ -x /usr/bin/lsb_release ]; then
    DISTRIB_DESCRIPTION=$(/usr/bin/lsb_release -s -d 2>/dev/null || true)
fi
if [ -z "${DISTRIB_DESCRIPTION:-}" ] && [ -r /etc/os-release ]; then
    # 在子 shell 中读取，避免 os-release 中的变量泄漏到本脚本
    DISTRIB_DESCRIPTION=$(. /etc/os-release && printf '%s' "${PRETTY_NAME:-}")
fi
DISTRIB_DESCRIPTION=${DISTRIB_DESCRIPTION:-$(uname -s)}

# 内核版本、系统名、架构
OS_NAME=$(uname -s)
KERNEL_VERSION=$(uname -r)
ARCH=$(uname -m)

# ---------- 输出系统信息 ----------
printf "\n"
printf "%bWelcome to %s%b\n" "$GREEN" "$DISTRIB_DESCRIPTION" "$RESET"
printf "%bOS: %s %s (%s)%b\n" "$CYAN" "$OS_NAME" "$KERNEL_VERSION" "$ARCH" "$RESET"
printf "\n"
EOF

    write_with_diff /etc/update-motd.d/10-sysinfo 0755 <<'EOF'
#!/bin/bash

# ===============================================================
#                    系统状态概览 (彩色版 + 异步公网 IP)
# ===============================================================

# ---------- 颜色 ----------
GREEN="\033[0;32m"
YELLOW="\033[1;33m"
RED="\033[0;31m"
CYAN="\033[0;36m"
RESET="\033[0m"

# ---------- 1. 系统负载 ----------
core_count=$(nproc 2>/dev/null || echo 1)
core_count=$(awk -v c="$core_count" 'BEGIN { print (c ~ /^[0-9]+$/ && c > 0) ? c : 1 }')
read -r load1 load5 load15 _ < /proc/loadavg 2>/dev/null || load1=0 load5=0 load15=0
# 转换为百分比整数
load_percent=$(awk -v l="$load1" -v c="$core_count" 'BEGIN { printf "%d", (l/c)*100 }')

if [ "$load_percent" -gt 90 ]; then
    load_color=$RED
elif [ "$load_percent" -gt 70 ]; then
    load_color=$YELLOW
else
    load_color=$GREEN
fi

# ---------- 1a. 登录信息 ----------
# 安全统计：
# 1. 总登录记录数（用户名不去重，但只统计真正终端 pts/tty）
# 2. 不同用户名数（去重用户名）
# 3. 真实在线会话数（用户名 + 终端 + 远程IP，只统计真正终端 pts/tty）

# 筛选真正终端的 who 输出
who_term_filtered=$(who 2>/dev/null | awk '$2 ~ /^pts/ || $2 ~ /^tty/')

total_login=$(printf '%s\n' "$who_term_filtered" | awk 'NF { n++ } END { print n + 0 }')
unique_user=$(printf '%s\n' "$who_term_filtered" | awk 'NF { print $1 }' | sort -u | awk 'NF { n++ } END { print n + 0 }')
session_count=$(printf '%s\n' "$who_term_filtered" | awk 'NF {
    ip="本地"
    for(i=1;i<=NF;i++){
        if($i ~ /^\(.+\)$/){ ip=$i; break }
    }
    print $1,$2,ip
}' | sort -u | awk 'NF { n++ } END { print n + 0 }')

echo -e "==============================================================="
echo -e "                   系统状态概览"
echo -e "==============================================================="
# uptime 属 procps，裸系统可能未安装；命令替换若不重定向 stderr，"command not found"
# 会继承 sshd 的 stderr 写进 journal/auth 日志。优先用 uptime -p，缺失时回退读 /proc/uptime。
format_uptime() {
    if command -v uptime >/dev/null 2>&1; then
        local up
        up=$(uptime -p 2>/dev/null | sed 's/^up //') || up=""
        [ -n "$up" ] && { printf '%s' "$up"; return; }
    fi
    # 回退：/proc/uptime 首字段是开机秒数，无需任何外部包
    local secs
    secs=$(awk '{printf "%d", $1}' /proc/uptime 2>/dev/null) || secs=""
    if [ -n "$secs" ]; then
        local d h m
        d=$((secs / 86400)); h=$(((secs % 86400) / 3600)); m=$(((secs % 3600) / 60))
        local out=""
        [ "$d" -gt 0 ] && out="${out}${d} days, "
        [ "$h" -gt 0 ] && out="${out}${h} hours, "
        out="${out}${m} minutes"
        printf '%s' "${out%, }"
    else
        printf '未知'
    fi
}
echo -e " > 系统已运行: $(format_uptime)"
echo -e " > 系统负载: ${load_color}${load1} ${load5} ${load15} (1/5/15 min, ${load_percent}% CPU负载)${RESET} (基于 $core_count 核心 CPU)"
echo -e " > 登录情况: ${CYAN}${total_login}${RESET} (总登录记录数), ${CYAN}${unique_user}${RESET} (不同用户名), ${CYAN}${session_count}${RESET} (真实会话数: 用户名+终端+远程IP)"

# ---------- 1b. Debian 内核状态 ----------
running_kernel=$(uname -r)
dpkg_arch=$(dpkg --print-architecture 2>/dev/null || true)
kernel_flavor=""
kernel_pattern=""
running_kernel_managed=0
kernel_reboot_needed=0
latest_kernel=""
reboot_required=0
if [ -f /run/reboot-required ] || [ -f /var/run/reboot-required ]; then
    reboot_required=1
fi

if [[ "$running_kernel" == *-cloud-amd64 ]]; then
    kernel_flavor="Debian cloud"
    kernel_pattern='linux-image-*-cloud-amd64'
else
    case "$dpkg_arch" in
        amd64|arm64)
            kernel_flavor="Debian"
            kernel_pattern="linux-image-*-$dpkg_arch"
            ;;
    esac
fi

# 仅当运行内核本身是 Debian 内核包安装的，才比较“运行版本 vs 已安装最新版本”；
# 自定义内核（Xanmod/第三方内核）跳过版本比较，避免误报“需要重启”。
if command -v dpkg-query >/dev/null 2>&1; then
    running_status=$(dpkg-query -W -f='${Status}' "linux-image-$running_kernel" 2>/dev/null || true)
    if [ "$running_status" = "install ok installed" ]; then
        running_kernel_managed=1
    fi
fi

if [ "$running_kernel_managed" -eq 1 ] && [ -n "$kernel_pattern" ]; then
    installed_kernel_packages=$(dpkg -l "$kernel_pattern" 2>/dev/null |
        awk '$1 == "ii" {print $2}')

    if [ "$kernel_flavor" = "Debian" ]; then
        installed_kernel_packages=$(printf '%s\n' "$installed_kernel_packages" |
            grep -v -- '-cloud-amd64$')
    fi

    latest_kernel=$(printf '%s\n' "$installed_kernel_packages" |
        sed 's/^linux-image-//' |
        sort -V |
        tail -n 1)

    normalize_kernel_release() {
        printf '%s\n' "$1" |
            sed -E 's/\+deb[0-9]+//; s/-deb[0-9]+//; s/-cloud-amd64$//; s/-amd64$//; s/-arm64$//'
    }
    running_kernel_normalized=$(normalize_kernel_release "$running_kernel")
    latest_kernel_normalized=$(normalize_kernel_release "$latest_kernel")

    if [ -n "$latest_kernel" ] && [ "$running_kernel_normalized" != "$latest_kernel_normalized" ]; then
        kernel_reboot_needed=1
        echo -e " > 内核状态: ${RED}需要重启${RESET}，当前运行: ${running_kernel}，已安装: ${latest_kernel}"
    elif [ -n "$latest_kernel" ]; then
        echo -e " > 内核状态: ${GREEN}已运行最新 ${kernel_flavor} 内核${RESET} (${running_kernel})"
    fi
fi

if [ "$kernel_reboot_needed" -eq 0 ]; then
    if [ "$reboot_required" -eq 1 ]; then
        echo -e " > 内核状态: ${RED}需要重启${RESET}（系统存在 reboot-required 标记），当前运行: ${running_kernel}"
    elif [ "$running_kernel_managed" -eq 0 ]; then
        echo -e " > 内核状态: ${CYAN}当前运行: ${running_kernel}${RESET}（非 Debian 内核包，跳过版本比较）"
    elif [ -z "$latest_kernel" ]; then
        echo -e " > 内核状态: ${CYAN}当前运行: ${running_kernel}${RESET}（未找到已安装内核包版本）"
    fi
fi

# ---------- 1c. 默认出口网卡与 Qdisc ----------
print_egress_status() {
    local family=$1
    local label=$2
    local iface all_qdiscs qdisc_type qdisc_display qdisc_good mq_total mq_fq

    iface=$(ip "-$family" route show default 2>/dev/null |
        awk 'NR == 1 { for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')

    if [ -z "$iface" ]; then
        echo -e " > ${label}出口: ${YELLOW}未配置默认路由${RESET}"
        return
    fi

    all_qdiscs=$(tc qdisc show dev "$iface" 2>/dev/null || true)
    qdisc_type=$(printf '%s\n' "$all_qdiscs" | awk 'NR == 1 { print $2 }')
    qdisc_type=${qdisc_type:-未知}
    qdisc_display=$qdisc_type
    qdisc_good=0

    if [ "$qdisc_type" = "fq" ]; then
        qdisc_good=1
    elif [ "$qdisc_type" = "mq" ]; then
        mq_total=$(printf '%s\n' "$all_qdiscs" | awk '
            $1 == "qdisc" {
                parent=""
                for (i = 1; i < NF; i++) if ($i == "parent") parent = $(i + 1)
                if (parent ~ /^(:|[0-9]+:)[0-9]+$/) total++
            }
            END { print total + 0 }')
        mq_fq=$(printf '%s\n' "$all_qdiscs" | awk '
            $1 == "qdisc" && $2 == "fq" {
                parent=""
                for (i = 1; i < NF; i++) if ($i == "parent") parent = $(i + 1)
                if (parent ~ /^(:|[0-9]+:)[0-9]+$/) fq++
            }
            END { print fq + 0 }')
        if [ "$mq_total" -gt 0 ] && [ "$mq_fq" -eq "$mq_total" ]; then
            qdisc_display="mq (每队列 fq)"
            qdisc_good=1
        elif [ "$mq_total" -gt 0 ]; then
            qdisc_display="mq (${mq_fq}/${mq_total} 队列为 fq)"
        fi
    fi

    if [ "$iface" = "lo" ] || [ ! -d "/sys/class/net/$iface/device" ]; then
        echo -e " > ${label}出口: ${CYAN}${iface}${RESET} (虚拟/隧道接口, Qdisc: ${CYAN}${qdisc_display}${RESET})"
    elif [ "$qdisc_good" -eq 1 ]; then
        echo -e " > ${label}出口: ${CYAN}${iface}${RESET} (物理网卡, Qdisc: ${GREEN}${qdisc_display}${RESET})"
    else
        echo -e " > ${label}出口: ${CYAN}${iface}${RESET} (物理网卡, Qdisc: ${YELLOW}${qdisc_display}${RESET})"
    fi
}

print_egress_status 4 "IPv4 "
print_egress_status 6 "IPv6 "

# ---------- 2. 内存使用 (含 Swap) ----------
print_mem_usage() {
    local type=$1
    local total_kb avail_kb used_kb total_mb used_mb avail_mb percent_float percent_int label color

    if [ "$type" = "RAM" ]; then
        total_kb=$(grep MemTotal /proc/meminfo | awk '{print $2}') || total_kb=""
        avail_kb=$(grep MemAvailable /proc/meminfo | awk '{print $2}') || avail_kb=""
        if [ -z "$avail_kb" ]; then
            avail_kb=$(grep MemFree /proc/meminfo | awk '{print $2}') || avail_kb="" # 老内核兼容
        fi
        label="内存占用"
    else
        total_kb=$(grep SwapTotal /proc/meminfo | awk '{print $2}') || total_kb=""
        avail_kb=$(grep SwapFree /proc/meminfo | awk '{print $2}') || avail_kb=""
        label="Swap占用"
    fi

    total_kb=${total_kb:-0}
    avail_kb=${avail_kb:-0}
    if [ "$total_kb" -gt 0 ]; then
        [ "$avail_kb" -gt "$total_kb" ] && avail_kb=$total_kb
        used_kb=$((total_kb - avail_kb))
        total_mb=$((total_kb / 1024))
        used_mb=$((used_kb / 1024))
        avail_mb=$((avail_kb / 1024))

        # 计算百分比并取整进行逻辑判断
        percent_float=$(awk -v u="$used_kb" -v t="$total_kb" 'BEGIN{printf "%.1f", (u/t)*100}')
        percent_int=${percent_float%.*}

        if [ "$percent_int" -ge 90 ]; then color=$RED
        elif [ "$percent_int" -ge 70 ]; then color=$YELLOW
        else color=$GREEN; fi

        echo -e " > ${label}: ${color}${used_mb}MB / ${total_mb}MB (${percent_float}% 已用, 剩余: ${avail_mb}MB)${RESET}"
    elif [ "$type" = "RAM" ]; then
        echo -e " > ${label}: ${RED}获取失败${RESET}"
    else
        echo -e " > Swap占用: ${CYAN}未启用${RESET}"
    fi
}

print_mem_usage "RAM"
print_mem_usage "SWAP"

# ---------- 2a. zram 压缩交换 ----------
# 仅在 zram 已作为 swap 启用时显示；压缩统计来自 sysfs mm_stat（重启即清零属正常）
print_zram_status() {
    local zram_dev zram_sys zram_size_kb zram_prio comp_line comp mm_orig mm_comp ratio orig_mb comp_mb
    read -r zram_dev zram_size_kb zram_prio _ < <(LC_ALL=C awk '$1 ~ /^\/dev\/zram[0-9]+$/ {print $1, $3, $5; exit}' /proc/swaps 2>/dev/null)
    [ -n "${zram_dev:-}" ] || return 0
    case "$zram_size_kb$zram_prio" in
        ''|*[!0-9]*) zram_size_kb=0; zram_prio=0 ;;
    esac
    zram_sys="/sys/block/${zram_dev#/dev/}"

    comp="未知"
    if [ -r "$zram_sys/comp_algorithm" ]; then
        comp_line=$(cat "$zram_sys/comp_algorithm" 2>/dev/null || true)
        comp=$(printf '%s\n' "$comp_line" | LC_ALL=C sed -n 's/.*\[\([^]]*\)\].*/\1/p')
        [ -n "$comp" ] || comp="未知"
    fi

    mm_orig=0; mm_comp=0
    if [ -r "$zram_sys/mm_stat" ]; then
        read -r mm_orig mm_comp _ < "$zram_sys/mm_stat" 2>/dev/null || { mm_orig=0; mm_comp=0; }
        case "$mm_orig$mm_comp" in
            ''|*[!0-9]*) mm_orig=0; mm_comp=0 ;;
        esac
    fi

    if [ "$mm_orig" -gt 0 ] && [ "$mm_comp" -gt 0 ]; then
        ratio=$(LC_ALL=C awk -v o="$mm_orig" -v c="$mm_comp" 'BEGIN{printf "%.2f", o/c}')
        orig_mb=$(LC_ALL=C awk -v v="$mm_orig" 'BEGIN{printf "%.1f", v/1048576}')
        comp_mb=$(LC_ALL=C awk -v v="$mm_comp" 'BEGIN{printf "%.1f", v/1048576}')
        echo -e " > zram 压缩交换: ${GREEN}${zram_dev}${RESET} ($((zram_size_kb / 1024))MB, ${comp}, 优先级 ${zram_prio}) 压缩率 ${CYAN}${ratio}:1${RESET} (原始 ${orig_mb}MB → 占用 ${comp_mb}MB)"
    else
        echo -e " > zram 压缩交换: ${GREEN}${zram_dev}${RESET} ($((zram_size_kb / 1024))MB, ${comp}, 优先级 ${zram_prio}) (暂无压缩数据)"
    fi
}
print_zram_status

# ---------- 3. 磁盘使用 (排除虚拟/容器磁盘) ----------
echo -e " > 磁盘使用情况:"
df -hP -x tmpfs -x devtmpfs -x overlay -x squashfs -x loop 2>/dev/null | tail -n +2 | while read -r _ size used avail pcent mount; do
    # 使用 -P 固定列格式；挂载点放在最后，read 会把其中的空格保留在 mount 中
    pct_num=${pcent%\%}
    case "$pct_num" in
        ''|*[!0-9]*) disk_color=$RESET ;;
        *)
            if [ "$pct_num" -ge 90 ]; then disk_color=$RED
            elif [ "$pct_num" -ge 70 ]; then disk_color=$YELLOW
            else disk_color=$GREEN; fi
            ;;
    esac

    printf "    %-12s %s / %s (%b%s%b)  可用: %s\n" "$mount" "$used" "$size" "$disk_color" "$pcent" "$RESET" "$avail"
done

# ---------- 4. 内网 IP ----------
ip_list=$(ip -o addr show scope global 2>/dev/null | awk '{
    split($4, a, "/")
    addr = a[1]
    if (addr ~ /^10\./ || addr ~ /^172\.(1[6-9]|2[0-9]|3[0-1])\./ || addr ~ /^192\.168\./ || addr ~ /^f[cd][0-9a-f][0-9a-f]:/) printf "%s ", addr
}') || ip_list=""
ip_list=${ip_list% }
printf ' > 内网 IP: %b%s%b\n' "$CYAN" "${ip_list:-未获取到}" "$RESET"

# ---------- 5. 公网 IP (带缓存逻辑) ----------
PUBIP_DIR="/run/update-motd"
PUBIP_FILE="$PUBIP_DIR/pubip"
PUBIP_TIME_FILE="$PUBIP_DIR/pubip_time"
PUBIP_TIMESTAMP_FILE="$PUBIP_DIR/pubip_timestamp"
PUBIP_LOCK="$PUBIP_DIR/pubip.lock"
pubip_dir_ok=1
if [ ! -d "$PUBIP_DIR" ]; then
    if ! install -d -m 0755 "$PUBIP_DIR" 2>/dev/null; then
        pubip_dir_ok=0
    fi
fi
if [ "$pubip_dir_ok" -eq 1 ] && [ ! -w "$PUBIP_DIR" ]; then
    pubip_dir_ok=0
fi

is_valid_ipv4() {
    local ip=$1
    local IFS=.
    local octet
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    for octet in $ip; do
        [ "$octet" -le 255 ] || return 1
    done
    return 0
}

is_valid_ipv6() {
    local ip=$1
    [[ "$ip" =~ ^[0-9A-Fa-f:]+$ ]] || return 1
    [[ "$ip" =~ [0-9A-Fa-f] ]] || return 1
    [ "${#ip}" -ge 2 ] && [ "${#ip}" -le 45 ] || return 1
    [[ "$ip" == *:*:* ]] || return 1
    [[ "$ip" != *:::* ]] || return 1
    return 0
}

get_ipv4_from_net() {
    local ip
    ip=$(curl -4fsS --connect-timeout 2 --max-time 3 https://icanhazip.com 2>/dev/null | tr -d '[:space:]') || ip=""
    if ! is_valid_ipv4 "$ip"; then
        ip=$(curl -4fsS --connect-timeout 2 --max-time 3 https://api.ipify.org 2>/dev/null | tr -d '[:space:]') || ip=""
    fi
    if is_valid_ipv4 "$ip"; then printf '%s\n' "$ip"; fi
}

get_ipv6_from_net() {
    local ip
    ip=$(curl -6fsS --connect-timeout 2 --max-time 3 https://icanhazip.com 2>/dev/null | tr -d '[:space:]') || ip=""
    if ! is_valid_ipv6 "$ip"; then
        ip=$(curl -6fsS --connect-timeout 2 --max-time 3 https://api64.ipify.org 2>/dev/null | tr -d '[:space:]') || ip=""
    fi
    if is_valid_ipv6 "$ip"; then printf '%s\n' "$ip"; fi
}

get_pubip_from_net() {
    local ipv4="" ipv6="" pubip="" tmp4="" tmp6="" p4="" p6=""
    if [ "$pubip_dir_ok" -eq 1 ]; then
        tmp4=$(mktemp "$PUBIP_DIR/.pubip_v4.XXXXXX") || tmp4=""
        tmp6=$(mktemp "$PUBIP_DIR/.pubip_v6.XXXXXX") || tmp6=""
    fi
    if [ -n "$tmp4" ] && [ -n "$tmp6" ]; then
        ( get_ipv4_from_net > "$tmp4" ) &
        p4=$!
        ( get_ipv6_from_net > "$tmp6" ) &
        p6=$!
        wait "$p4" 2>/dev/null || true
        wait "$p6" 2>/dev/null || true
        ipv4=$(cat "$tmp4" 2>/dev/null || true)
        ipv6=$(cat "$tmp6" 2>/dev/null || true)
        rm -f -- "$tmp4" "$tmp6"
    else
        [ -n "$tmp4" ] && rm -f -- "$tmp4"
        [ -n "$tmp6" ] && rm -f -- "$tmp6"
        ipv4=$(get_ipv4_from_net)
        ipv6=$(get_ipv6_from_net)
    fi
    is_valid_ipv4 "$ipv4" || ipv4=""
    is_valid_ipv6 "$ipv6" || ipv6=""
    [ -n "$ipv4" ] && pubip="$ipv4"
    [ -n "$ipv6" ] && pubip="${pubip:+$pubip }$ipv6"
    printf '%s\n' "$pubip"
}

write_cache_file() {
    local target=$1 content=$2 temp
    [ "$pubip_dir_ok" -eq 1 ] || return 0
    temp=$(mktemp "$PUBIP_DIR/.${target##*/}.XXXXXX") || return 0
    if ! printf '%s\n' "$content" > "$temp"; then
        rm -f -- "$temp"
        return 0
    fi
    chmod 0644 "$temp" 2>/dev/null || true
    if ! mv -f -- "$temp" "$target"; then
        rm -f -- "$temp"
        return 0
    fi
    return 0
}

fetch_pubip() {
    [ "$pubip_dir_ok" -eq 1 ] || return 0
    # 锁目录超过 2 分钟视为上次异常退出遗留的锁，予以清理
    if [ -d "$PUBIP_LOCK" ] && [ -n "$(find "$PUBIP_LOCK" -maxdepth 0 -mmin +2 2>/dev/null)" ]; then
        rmdir "$PUBIP_LOCK" 2>/dev/null || true
    fi
    if ! mkdir "$PUBIP_LOCK" 2>/dev/null; then
        return 0
    fi
    # 后台子进程中 EXIT trap 不可靠，因此直接显式释放锁
    fetch_pubip_locked || true
    rmdir "$PUBIP_LOCK" 2>/dev/null || true
}

pubip_cache_valid() {
    local cached token
    [ -f "$PUBIP_FILE" ] || return 1
    cached=$(cat "$PUBIP_FILE" 2>/dev/null || true)
    [ "$cached" = "未获取到" ] && return 0
    [ -n "$cached" ] || return 1
    for token in $cached; do
        if ! is_valid_ipv4 "$token" && ! is_valid_ipv6 "$token"; then
            return 1
        fi
    done
    return 0
}

fetch_pubip_locked() {
    local pubip
    pubip=$(get_pubip_from_net)

    # 抓取失败时保留上一次的有效结果；若从未成功过或旧缓存非法，则写入“未获取到”
    if [ -n "$pubip" ] || ! pubip_cache_valid; then
        [ -n "$pubip" ] || pubip="未获取到"
        write_cache_file "$PUBIP_FILE" "$pubip"
        write_cache_file "$PUBIP_TIME_FILE" "$(date '+%Y-%m-%d %H:%M:%S')"
    fi

    # 时间戳始终更新，失败时也能按 300 秒间隔重试，避免每次登录都重新抓取
    write_cache_file "$PUBIP_TIMESTAMP_FILE" "$(date +%s)"
}

get_cached_pubip() {
    if pubip_cache_valid; then
        cat "$PUBIP_FILE" 2>/dev/null || true
    else
        echo "获取中..."
    fi
}
get_cached_pubip_time() { cat "$PUBIP_TIME_FILE" 2>/dev/null || echo "未知时间"; }

# 后台进程必须脱离 MOTD 的输出管道，否则 SSH 登录或 update-motd 会一直等待它结束
if [ "$pubip_dir_ok" -eq 1 ]; then
    if ! pubip_cache_valid; then
        fetch_pubip </dev/null >/dev/null 2>&1 &
    else
        (
            now=$(date +%s)
            last_ts=$(cat "$PUBIP_TIMESTAMP_FILE" 2>/dev/null || echo 0)
            case "$last_ts" in (*[!0-9]*|"") last_ts=0 ;; esac
            delta=$((now - last_ts))
            if [ "$delta" -ge 300 ]; then
                fetch_pubip
            fi
        ) </dev/null >/dev/null 2>&1 &
    fi
    pubip=$(get_cached_pubip)
    pubip_time=$(get_cached_pubip_time)
else
    pubip="缓存目录不可用"
    pubip_time="未知时间"
fi
printf ' > 公网 IP: %b%s%b (%b抓取时间: %s%b)\n' "$CYAN" "$pubip" "$RESET" "$YELLOW" "$pubip_time" "$RESET"

echo -e "==============================================================="
EOF

    write_with_diff /etc/update-motd.d/90-footer 0755 <<'EOF'
#!/bin/sh
echo " > 服务器当前时间: $(date '+%Y-%m-%d %H:%M:%S %A')"
printf "\n"
EOF

}

update_motd

echo -e "${OK} ${GreenBG} 目录 /etc/update-motd.d/ 更新完成 ${Font}"
