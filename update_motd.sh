#!/bin/bash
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

WRITE_TMP=""
cleanup_write_tmp() {
  if [ -n "$WRITE_TMP" ]; then
    rm -f "$WRITE_TMP"
  fi
}
trap cleanup_write_tmp EXIT

write_with_diff() {
  local target=$1
  local mode=$2
  local temp
  temp=$(mktemp)
  WRITE_TMP=$temp
  cat > "$temp"

  if [ -f "$target" ] && cmp -s "$target" "$temp"; then
      echo -e "${OK} ${GreenBG} $target 内容未变化 ${Font}"
  else
      if [ -f "$target" ]; then
          echo -e "${OK} ${GreenBG} $target 将发生变化 ${Font}"
          diff -u "$target" "$temp" || true
      else
          echo -e "${OK} ${GreenBG} 新建 $target ${Font}"
      fi
      install -m "$mode" "$temp" "$target"
  fi
  rm -f "$temp"
  WRITE_TMP=""
}

ensure_motd_runtime() {
  install -d -m 0755 /run/update-motd
}

# 检查当前用户是否为 root 用户
if [ "$EUID" -ne 0 ]; then
  echo -e "${Error} ${RedBG} 请使用 root 用户身份运行此脚本 ${Font}" >&2
  exit 1
fi

# 更新motd
update_motd() {
  ensure_motd_runtime
  # 只替换本脚本管理的文件，保留 Debian 自带的其他 MOTD 脚本
  mkdir -p /etc/update-motd.d/
  rm -f /run/motd.dynamic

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
printf "${GREEN}Welcome to %s${RESET}\n" "$DISTRIB_DESCRIPTION"
printf "${CYAN}OS: %s %s (%s)${RESET}\n" "$OS_NAME" "$KERNEL_VERSION" "$ARCH"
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
read load1 load5 load15 _ < /proc/loadavg 2>/dev/null || load1=0 load5=0 load15=0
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
echo -e " > 系统已运行: $(uptime -p | sed 's/^up //')"
echo -e " > 系统负载: ${load_color}${load1} ${load5} ${load15} (1/5/15 min, ${load_percent}% CPU负载)${RESET} (基于 $core_count 核心 CPU)"
echo -e " > 登录情况: ${CYAN}${total_login}${RESET} (总登录记录数), ${CYAN}${unique_user}${RESET} (不同用户名), ${CYAN}${session_count}${RESET} (真实会话数: 用户名+终端+远程IP)"

# ---------- 1b. Debian 内核状态 ----------
running_kernel=$(uname -r)
dpkg_arch=$(dpkg --print-architecture 2>/dev/null || true)
kernel_flavor=""
kernel_pattern=""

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

if [ -n "$kernel_pattern" ]; then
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
        echo -e " > 内核状态: ${RED}需要重启${RESET}，当前运行: ${running_kernel}，已安装: ${latest_kernel}"
    elif [ -n "$latest_kernel" ]; then
        echo -e " > 内核状态: ${GREEN}已运行最新 ${kernel_flavor} 内核${RESET} (${running_kernel})"
    elif [ -f /var/run/reboot-required ]; then
        echo -e " > 内核状态: ${RED}需要重启${RESET}，当前运行: ${running_kernel}"
    fi
fi

# ---------- 1c. 默认出口网卡与 Qdisc ----------
print_egress_status() {
    local family=$1
    local label=$2
    local iface qdisc_type

    iface=$(ip "-$family" route show default 2>/dev/null |
        awk 'NR == 1 { for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')

    if [ -z "$iface" ]; then
        echo -e " > ${label}出口: ${YELLOW}未配置默认路由${RESET}"
        return
    fi

    qdisc_type=$(tc qdisc show dev "$iface" root 2>/dev/null |
        awk 'NR == 1 { print $2 }')
    qdisc_type=${qdisc_type:-未知}

    if [ "$iface" = "lo" ] || [ ! -d "/sys/class/net/$iface/device" ]; then
        echo -e " > ${label}出口: ${CYAN}${iface}${RESET} (虚拟/隧道接口, Qdisc: ${CYAN}${qdisc_type}${RESET})"
    elif [ "$qdisc_type" = "fq" ]; then
        echo -e " > ${label}出口: ${CYAN}${iface}${RESET} (物理网卡, Qdisc: ${GREEN}${qdisc_type}${RESET})"
    else
        echo -e " > ${label}出口: ${CYAN}${iface}${RESET} (物理网卡, Qdisc: ${YELLOW}${qdisc_type}${RESET})"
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
echo -e " > 内网 IP: ${CYAN}${ip_list:-未获取到}${RESET}"

# ---------- 5. 公网 IP (带缓存逻辑) ----------
PUBIP_DIR="/run/update-motd"
PUBIP_FILE="$PUBIP_DIR/pubip"
PUBIP_TIME_FILE="$PUBIP_DIR/pubip_time"
PUBIP_TIMESTAMP_FILE="$PUBIP_DIR/pubip_timestamp"
PUBIP_LOCK="$PUBIP_DIR/pubip.lock"
install -d -m 0755 "$PUBIP_DIR" 2>/dev/null || true

get_pubip_from_net() {
    local ipv4 ipv6 pubip
    ipv4=$(curl -4fsS --connect-timeout 2 --max-time 3 https://icanhazip.com 2>/dev/null | tr -d '[:space:]') || ipv4=""
    if [ -z "$ipv4" ]; then
        ipv4=$(curl -4fsS --connect-timeout 2 --max-time 3 https://api.ipify.org 2>/dev/null | tr -d '[:space:]') || ipv4=""
    fi

    ipv6=$(curl -6fsS --connect-timeout 2 --max-time 3 https://icanhazip.com 2>/dev/null | tr -d '[:space:]') || ipv6=""
    if [ -z "$ipv6" ]; then
        ipv6=$(curl -6fsS --connect-timeout 2 --max-time 3 https://api64.ipify.org 2>/dev/null | tr -d '[:space:]') || ipv6=""
    fi

    pubip=""
    [ -n "$ipv4" ] && pubip="$ipv4"
    [ -n "$ipv6" ] && pubip="${pubip:+$pubip }$ipv6"
    echo "$pubip"
}

fetch_pubip() {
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

fetch_pubip_locked() {
    local pubip temp
    pubip=$(get_pubip_from_net)

    # 抓取失败时保留上一次的有效结果；若从未成功过，则显示“未获取到”
    if [ -n "$pubip" ] || [ ! -f "$PUBIP_FILE" ]; then
        [ -n "$pubip" ] || pubip="未获取到"
        temp=$(mktemp "$PUBIP_DIR/.pubip.XXXXXX") || return 0
        printf '%s\n' "$pubip" > "$temp"
        chmod 0644 "$temp"
        mv -f "$temp" "$PUBIP_FILE"

        temp=$(mktemp "$PUBIP_DIR/.pubip_time.XXXXXX") || return 0
        date '+%Y-%m-%d %H:%M:%S' > "$temp"
        chmod 0644 "$temp"
        mv -f "$temp" "$PUBIP_TIME_FILE"
    fi

    # 时间戳始终更新，失败时也能按 300 秒间隔重试，避免每次登录都重新抓取
    temp=$(mktemp "$PUBIP_DIR/.pubip_timestamp.XXXXXX") || return 0
    date +%s > "$temp"
    chmod 0644 "$temp"
    mv -f "$temp" "$PUBIP_TIMESTAMP_FILE"
}

get_cached_pubip() { cat "$PUBIP_FILE" 2>/dev/null || echo "获取中..."; }
get_cached_pubip_time() { cat "$PUBIP_TIME_FILE" 2>/dev/null || echo "未知时间"; }

# 后台进程必须脱离 MOTD 的输出管道，否则 SSH 登录或 update-motd 会一直等待它结束
if [ ! -f "$PUBIP_FILE" ]; then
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
echo -e " > 公网 IP: ${CYAN}${pubip}${RESET} (${YELLOW}抓取时间: ${pubip_time}${RESET})"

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
