#!/bin/bash
set -Eeuo pipefail

PATH=/bin:/sbin:/usr/bin:/usr/sbin:/usr/local/bin:/usr/local/sbin:~/bin
export PATH

#fonts color
Green="\033[32m"
Red="\033[31m"
# Yellow="\033[33m"
# 有背景的绿色
GreenBG="\033[42;37m"
# 有背景的红色
RedBG="\033[41;37m"
Font="\033[0m"

#notification information
Info="${Green}[信息]${Font}"
OK="${Green}[OK]${Font}"
Error="${Red}[错误]${Font}"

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
  printf '%b %s %b\n' "$Info" "⚠️ $*" "$Font" >&2
}

declare -a TEMP_FILES=()
declare -a TEMP_DIRS=()

cleanup_temp_resources() {
  local path
  for path in "${TEMP_FILES[@]}"; do
    [[ -n "$path" ]] && rm -f -- "$path"
  done
  for path in "${TEMP_DIRS[@]}"; do
    [[ -n "$path" && -d "$path" ]] && rm -rf -- "$path"
  done
}

trap cleanup_temp_resources EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# APT 可能正在由 unattended-upgrades 等进程占用。
# 使用临时包装器拦截 apt/apt-get，使远程关联脚本也会等待锁释放。
setup_apt_lock_wrapper() {
  local wrapper_dir
  wrapper_dir=$(mktemp -d "${TMPDIR:-/tmp}/renkx-apt-lock-bin.XXXXXX") || {
    echo_error "无法创建安全的 APT 包装目录"
    return 1
  }
  TEMP_DIRS+=("$wrapper_dir")

  cat > "$wrapper_dir/apt" <<'EOF'
#!/bin/bash
set -uo pipefail

# 同一脚本通过符号链接同时作为 apt 和 apt-get 使用，按调用名选择真实命令
real_apt="/usr/bin/$(basename "$0")"
timeout="${APT_LOCK_WAIT_TIMEOUT:-600}"
interval=5
elapsed=0

locks=(/var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock)
wait_for_lock() {
  command -v fuser >/dev/null 2>&1 || return 0
  while true; do
    busy=false
    for lock in "${locks[@]}"; do
      if fuser -s "$lock" 2>/dev/null; then
        busy=true
      fi
    done
    if [[ "$busy" == false ]]; then
      return 0
    fi
    if (( elapsed >= timeout )); then
      echo "[ERROR] 等待 APT/DPKG 锁超过 ${timeout} 秒，仍被其他进程占用" >&2
      return 1
    fi
    echo "[INFO] 检测到 APT/DPKG 正被占用，${interval} 秒后重试..." >&2
    sleep "$interval"
    elapsed=$((elapsed + interval))
  done
}

wait_for_lock || exit 1
export DEBIAN_FRONTEND=noninteractive
exec "$real_apt" -o "DPkg::Lock::Timeout=$timeout" "$@"
EOF

  ln -s apt "$wrapper_dir/apt-get"
  chmod 0755 "$wrapper_dir/apt"
  export PATH="$wrapper_dir:$PATH"
  export APT_LOCK_WAIT_TIMEOUT="${APT_LOCK_WAIT_TIMEOUT:-600}"
}

current_timestamp() {
  date '+%Y-%m-%d %H:%M:%S'
}

run_step() {
  local cmd=${1:-}
  if [ -z "$cmd" ]; then
      echo_error "缺少要执行的函数"
      return 1
  fi
  shift
  local start_seconds=$SECONDS
  local start_time
  start_time=$(current_timestamp)
  echo "------------------------------------------------------"
  echo_info "正在执行: $cmd $*"
  echo_info "开始时间: $start_time"
  if "$cmd" "$@"; then
      echo_ok "$cmd 执行成功"
      echo_info "耗时: $((SECONDS - start_seconds)) 秒"
  else
      echo_error "$cmd 执行失败"
      echo_info "耗时: $((SECONDS - start_seconds)) 秒"
      return 1
  fi
}

# 检查当前用户是否为 root 用户
if [ "$EUID" -ne 0 ]; then
  echo_error "请使用 root 用户身份运行此脚本"
  exit 1
fi

# 在修改系统之前完成发行版检查。
if [ ! -r /etc/os-release ]; then
  echo_error "无法读取 /etc/os-release，无法识别操作系统"
  exit 1
fi
# shellcheck disable=SC1091
source '/etc/os-release'

OS_ID="${ID:-}"
OS_ID_LIKE="${ID_LIKE:-}"
if [[ "$OS_ID" != "debian" && "$OS_ID" != "ubuntu" &&
      " $OS_ID_LIKE " != *" debian "* &&
      " $OS_ID_LIKE " != *" ubuntu "* ]]; then
  echo_error "此脚本仅支持 Debian/Ubuntu 系统，当前系统: ${PRETTY_NAME:-$OS_ID}"
  exit 1
fi

setup_apt_lock_wrapper

# 确保 sudo 命令可用，部分最小化 Debian/Ubuntu 镜像不会预装 sudo
ensure_sudo_command() {
  if command -v sudo >/dev/null 2>&1; then
      return 0
  fi

  if ! command -v apt-get >/dev/null 2>&1; then
      echo_error "当前系统缺少 apt-get，无法安装 sudo"
      return 1
  fi

  echo_info "检测到 sudo 未安装，正在更新软件包索引..."
  if ! apt-get update; then
      echo_error "软件包索引更新失败，无法安装 sudo"
      return 1
  fi

  echo_info "正在安装 sudo..."
  if ! apt-get install -y sudo; then
      echo_error "sudo 安装失败"
      return 1
  fi

  echo_ok "sudo 安装完成"
}

ensure_sudo_command

# 缺少 fuser 时 APT 锁包装器无法检测锁，需要先安装 psmisc
ensure_fuser() {
  command -v fuser >/dev/null 2>&1 && return 0
  echo_info "正在安装 psmisc（提供 fuser，用于等待 APT 锁）..."
  if ! apt-get install -y psmisc; then
      apt-get update >/dev/null 2>&1 && apt-get install -y psmisc
  fi
}

ensure_fuser || echo_error "psmisc 安装失败，APT 锁等待功能不可用，将继续执行"

# remote_execute 下载与网络探测都依赖 curl；裸 Debian/Ubuntu 镜像不预装，需提前安装
# ca-certificates 保证 HTTPS 校验可用（--proto '=https' 场景）
ensure_curl() {
  command -v curl >/dev/null 2>&1 && command -v update-ca-certificates >/dev/null 2>&1 && return 0
  echo_info "正在安装 curl 与 ca-certificates（远程脚本下载与网络探测依赖）..."
  if ! apt-get install -y curl ca-certificates; then
      apt-get update >/dev/null 2>&1 && apt-get install -y curl ca-certificates
  fi
}

ensure_curl || echo_error "curl 安装失败，远程脚本下载功能不可用，将继续执行"

# 检测网络
check_network_env() {
  [ -n "${IsGlobal:-}" ] && return

  echo_info "🔍 正在分析网络路由 ..."

  # 1. 核心判断：使用 Google 204 服务进行内容校验
  # -L: 跟踪重定向 (防止某些机房劫持到自己的登录页)
  # -w %{http_code}: 只输出 HTTP 状态码
  # --connect-timeout 2: 尝试建立连接的最长等待时间
  # -m 4: 整个请求（包括下载数据）的总限时
  local check_code
  check_code=$(curl -sL --proto '=https' --tlsv1.2 --connect-timeout 2 -m 4 -w "%{http_code}" "https://www.google.com/generate_204" -o /dev/null 2>/dev/null) || check_code=""

  if [ "$check_code" = "204" ]; then
    ENV_TIP="🌍 海外 (Global)"
    IsGlobal=1
  else
    # 2. 如果 Google 不通，尝试国内高可靠地址确认是否断网
    # 阿里或百度的 HTTPS 服务在国内是绝对稳定的
    local cn_code
    cn_code=$(curl -sL --proto '=https' --tlsv1.2 --connect-timeout 2 -m 3 -w "%{http_code}" "https://www.baidu.com" -o /dev/null 2>/dev/null) || cn_code=""

    if [ "$cn_code" = "200" ]; then
      ENV_TIP="🇨🇳 国内 (Mainland China)"
      IsGlobal=0
    else
      ENV_TIP="🚫 网络连接异常"
      IsGlobal=0
    fi
  fi

  export IsGlobal
  echo_info "📍 网络定位: $ENV_TIP"
}

# 远程脚本预期内容标记：不固定版本/哈希，只校验脚本中的稳定身份标识，
# 用于拦截被截断成“语法合法前缀”的下载或其它脚本/错误页冒充
expected_script_marker() {
  case "$1" in
    install_base.sh) echo "install_base" ;;
    install_docker.sh) echo "install_docker" ;;
    myzsh.sh) echo "fix_ownership" ;;
    optimizing_system.sh) echo "daemon-reexec" ;;
    swap.sh) echo "ensure_swapfile" ;;
    update_motd.sh) echo "update_motd" ;;
    acme/acme.sh) echo "generate_acme" ;;
    system/install_ufw.sh) echo "sync_all" ;;
    system/supervisor_auto.sh) echo "stop_idle_supervisor" ;;
    *) echo "" ;;
  esac
}

# 校验下载的脚本：非空 + shebang + 语法检查 + 预期内容标记
validate_remote_script() {
  local file=$1
  local file_path=$2
  local first_line=""
  local marker=""

  if [ ! -s "$file" ]; then
      echo_error "脚本下载内容为空: ${file_path}"
      return 1
  fi

  IFS= read -r first_line < "$file" || true
  if [[ "$first_line" != "#!"* ]]; then
      echo_error "下载内容不是有效的脚本（缺少 shebang）: ${file_path}"
      return 1
  fi

  if ! bash -n "$file"; then
      echo_error "远程脚本语法检查失败: ${file_path}"
      return 1
  fi

  marker=$(expected_script_marker "$file_path")
  if [[ -n "$marker" ]] && ! grep -qF -- "$marker" "$file"; then
      echo_error "下载内容缺少预期标记 [${marker}]，可能不完整或被替换: ${file_path}"
      return 1
  fi
  return 0
}

# 远程脚本执行函数
remote_execute() {
    local file_path=${1:-}
    if [ -z "$file_path" ]; then
        echo_error "缺少远程脚本路径"
        return 1
    fi
    shift # 移除 file_path，剩下的就是传给脚本的参数

    if [[ "$file_path" == *".."* || "$file_path" == /* ]]; then
        echo_error "远程脚本路径非法: ${file_path}"
        return 1
    fi

    # curl | bash 时 BASH_SOURCE[0] 不是文件，不能误用当前目录下的同名文件
    local local_file=""
    if [[ -f "${BASH_SOURCE[0]:-}" ]]; then
        local script_dir
        script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
        local_file="${script_dir}/${file_path}"
    fi
    if [[ -n "$local_file" && -f "$local_file" ]]; then
        echo_info "使用本地脚本: ${local_file}"
        if ! bash -n "$local_file"; then
            echo_error "本地脚本语法检查失败: ${file_path}"
            return 1
        fi
        if bash "$local_file" "$@"; then
            return 0
        else
            local status=$?
            return "$status"
        fi
    fi

    # 检查网络
    check_network_env

    local temp_file
    temp_file=$(mktemp "${TMPDIR:-/tmp}/install_tool.XXXXXX") || {
        echo_error "无法创建临时文件"
        return 1
    }
    TEMP_FILES+=("$temp_file")

    local github_url="https://raw.githubusercontent.com/renkx/s/main"
    local gitee_url="https://gitee.com/renkx/ss/raw/main"
    local base_urls=("$github_url" "$gitee_url")
    [[ "$IsGlobal" != "1" ]] && base_urls=("$gitee_url" "$github_url")

    # 源站偶发 503 等临时错误：每个源最多尝试 3 次，失败后切换到另一个源；
    # 重试由脚本自己完成，便于在日志中说明异常后又成功的情况
    local downloaded=0 base_url attempt max_attempts=3
    for base_url in "${base_urls[@]}"; do
        echo_info "正在获取脚本: ${file_path} (${base_url}) ..."
        for ((attempt = 1; attempt <= max_attempts; attempt++)); do
            # -L: Gitee 等镜像会 302 跳转到带签名的真实地址，不跟随就会拿到跳转页；
            # 下载后由 validate_remote_script 统一校验 shebang/语法/预期标记，任一不满足则视为失败
            if curl -fsSL --proto '=https' --tlsv1.2 \
                --connect-timeout 10 --max-time 120 \
                -o "$temp_file" "${base_url}/${file_path}" 2>/dev/null \
                && validate_remote_script "$temp_file" "$file_path"; then
                downloaded=1
                if ((attempt > 1)); then
                    echo_info "第 ${attempt} 次尝试下载成功（前面的临时错误已自动重试）"
                fi
                break 2
            fi
            if ((attempt < max_attempts)); then
                # 指数退避：第 1 次失败等 1 秒，第 2 次失败等 2 秒（避免算术左移，兼容各类语法高亮）
                local delay=1
                local retry_idx
                for ((retry_idx = 1; retry_idx < attempt; retry_idx++)); do
                    delay=$((delay * 2))
                done
                echo_warn "下载失败（第 ${attempt}/${max_attempts} 次），${delay} 秒后重试..."
                sleep "$delay"
            fi
        done
        echo_warn "从 ${base_url} 下载失败，尝试备用源..."
    done

    if [[ "$downloaded" != "1" ]]; then
        rm -f -- "$temp_file"
        echo_error "脚本下载失败，请检查网络连接或稍后重试。"
        return 1
    fi

    if bash "$temp_file" "$@"; then
        local status=0
    else
        local status=$?
    fi
    rm -f -- "$temp_file"
    return "$status"
}

# 检查是否有本地 DNS 监听在 127.0.0.1:53（或通配地址 0.0.0.0/:: 的 53 端口）
local_dns_listening() {
  if command -v ss >/dev/null 2>&1; then
      local ss_out
      if ss_out=$(ss -H -lnu -t 2>/dev/null) && [ -n "$ss_out" ]; then
          local dns_listen_regex='(^|[[:space:]])(0\.0\.0\.0|127\.0\.0\.1|\*|\[::\]|\[::1\]):53([[:space:]]|$)'
          if [[ "$ss_out" =~ $dns_listen_regex ]]; then
              return 0
          fi
          return 1
      fi
  fi

  # 无 ss 时回退读取 /proc/net/{tcp,udp}：端口 53 = 0035，0.0.0.0 = 00000000，127.0.0.1 = 0100007F
  local proto
  for proto in tcp udp; do
      [ -r "/proc/net/$proto" ] || continue
      if awk 'NR > 1 { split($2, a, ":"); if (a[2] == "0035" && (a[1] == "00000000" || a[1] == "0100007F")) found = 1 } END { exit !found }' "/proc/net/$proto" 2>/dev/null; then
          return 0
      fi
  done
  return 1
}

# 为文件加 immutable 锁；已带 i 属性时也视为成功，保证重复执行幂等
lock_file_immutable() {
  local file=$1
  if chattr +i "$file" 2>/dev/null; then
      return 0
  fi
  command -v lsattr >/dev/null 2>&1 || return 1
  lsattr "$file" 2>/dev/null | awk 'NR == 1 && $1 ~ /i/ { found = 1 } END { exit !found }'
}

# 更新 nameserver
update_nameserver() {
  check_network_env

  if ! command -v chattr >/dev/null 2>&1; then
      echo_error "当前系统缺少 chattr，无法安全更新并锁定 resolv.conf"
      return 1
  fi

  local resolv_conf="/etc/resolv.conf"
  local resolv_backup="/etc/resolv.conf.renkx.bak"

  # 锁定DNS解析（第一个异常会请求第二个，为了防止docker容器还没启动。比如warp就会出问题）
  local dns_server="8.8.8.8"
  [[ "$IsGlobal" != "1" ]] && dns_server="223.5.5.5"

  if ! local_dns_listening; then
      echo_warn "未检测到本地 DNS 正在监听 53 端口（127.0.0.1:53），仍将写入 127.0.0.1；请确认 smartdns/dnsmasq 等本地 DNS 服务已启动"
  fi

  local desired
  desired=$(printf 'nameserver 127.0.0.1\nnameserver %s\n' "$dns_server")

  # 幂等：已是目标内容的普通文件直接跳过重写（符号链接仍替换为普通文件以便加锁）
  if [ -f "$resolv_conf" ] && [ ! -L "$resolv_conf" ] && [ "$(cat "$resolv_conf" 2>/dev/null || true)" = "$desired" ]; then
      if lock_file_immutable "$resolv_conf"; then
          echo_ok "$resolv_conf 内容未变化，已保持锁定"
          return 0
      fi
      echo_error "$resolv_conf 内容未变化，但无法锁定（chattr +i 失败）"
      return 1
  fi

  # 备份原文件到固定路径，仅首次创建，重复执行不会产生多份备份
  if [ ! -e "$resolv_backup" ] && { [ -e "$resolv_conf" ] || [ -L "$resolv_conf" ]; }; then
      if cat "$resolv_conf" > "$resolv_backup" 2>/dev/null; then
          chmod 0644 "$resolv_backup" 2>/dev/null || true
          echo_info "已备份原 $resolv_conf 到 $resolv_backup"
      else
          rm -f -- "$resolv_backup"
          echo_warn "备份 $resolv_conf 失败，将继续替换"
      fi
  fi

  # 已存在 immutable 属性时先解锁，否则后续 rename 覆盖会失败
  if [ -e "$resolv_conf" ] || [ -L "$resolv_conf" ]; then
      chattr -i "$resolv_conf" 2>/dev/null || true
  fi

  # 先写同目录临时文件再原子 mv 替换，任一步失败都不破坏原有 resolv.conf
  local tmp_file
  tmp_file=$(mktemp "$(dirname "$resolv_conf")/.resolv.conf.renkx.XXXXXX") || {
      echo_error "无法创建临时文件，未修改 $resolv_conf"
      return 1
  }
  if ! printf 'nameserver 127.0.0.1\nnameserver %s\n' "$dns_server" > "$tmp_file"; then
      rm -f -- "$tmp_file"
      echo_error "写入临时文件失败，未修改 $resolv_conf"
      return 1
  fi
  chmod 0644 "$tmp_file" 2>/dev/null || true
  if ! mv -f -- "$tmp_file" "$resolv_conf"; then
      rm -f -- "$tmp_file"
      echo_error "替换 $resolv_conf 失败，原文件保持不变"
      return 1
  fi
  echo_info "$resolv_conf 已原子替换（符号链接会替换为普通文件）"

  if lock_file_immutable "$resolv_conf"; then
      echo_ok "DNS 已更新为 $dns_server 并加锁"
  else
      echo_error "DNS 已更新，但无法锁定 $resolv_conf（chattr +i 失败）"
      return 1
  fi
}

# 移除云厂商软件
remove_cloud_pkg() {
  if ! command -v dpkg-query >/dev/null 2>&1 || ! command -v apt-get >/dev/null 2>&1; then
      echo_error "当前系统缺少 dpkg 或 apt-get"
      return 1
  fi

  # 清理云厂商组件 (qemu-guest-agent 等)
  local CLOUD_PACKS="qemu-guest-agent cloud-init"
  for pkg in $CLOUD_PACKS; do
      local pkg_status
      pkg_status=$(dpkg-query -W -f='${db:Status-Abbrev}' "$pkg" 2>/dev/null || true)
      if [[ "$pkg_status" == ii* ]]; then
          echo_info "检测到残留组件: ${pkg}，正在彻底卸载..."
          if ! apt-get purge -y "$pkg"; then
              echo_error "卸载组件失败: $pkg"
              return 1
          fi
      else
          echo_info "未检测到已安装组件: $pkg"
      fi
  done
}

# 清理系统垃圾
clean_system_rubbish() {
  echo_info "开始系统保养与深度清理..."
  export DEBIAN_FRONTEND=noninteractive

  local dry_run=false
  case "${1:-}" in
      --dry-run|-n) dry_run=true ;;
  esac

  local cleanup_failed=0
  local tmp_days="${CLEAN_TMP_DAYS:-1}"
  local journal_days="${CLEAN_JOURNAL_DAYS:-7}"
  local journal_size="${CLEAN_JOURNAL_SIZE:-100M}"
  local docker_cache_hours="${CLEAN_DOCKER_CACHE_HOURS:-168}"
  local core_days="${CLEAN_CORE_DAYS:-7}"

  if [[ ! "$tmp_days" =~ ^[0-9]+$ ]]; then
      echo_error "CLEAN_TMP_DAYS 必须是非负整数，当前值: $tmp_days"
      return 1
  fi
  if [[ ! "$journal_days" =~ ^[0-9]+$ ]]; then
      echo_error "CLEAN_JOURNAL_DAYS 必须是非负整数，当前值: $journal_days"
      return 1
  fi
  if [[ ! "$journal_size" =~ ^[1-9][0-9]*[KMG]?$ ]]; then
      echo_error "CLEAN_JOURNAL_SIZE 格式无效，当前值: $journal_size"
      return 1
  fi
  if [[ ! "$docker_cache_hours" =~ ^[0-9]+$ ]]; then
      echo_error "CLEAN_DOCKER_CACHE_HOURS 必须是非负整数，当前值: $docker_cache_hours"
      return 1
  fi
  if [[ ! "$core_days" =~ ^[0-9]+$ ]]; then
      echo_error "CLEAN_CORE_DAYS 必须是非负整数，当前值: $core_days"
      return 1
  fi

  if [[ "$dry_run" == true ]]; then
      echo_info "预览模式：不会实际删除或卸载任何内容"
  fi

  local disk_before disk_after
  disk_before=$(LC_ALL=C df -B1 / 2>/dev/null | awk 'NR == 2 {print $4}')
  disk_before=${disk_before:-0}

  if command -v dpkg-query >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1; then
      # 清理残余配置文件 (rc状态)
      local -a rc_packages=()
      mapfile -t rc_packages < <(
          dpkg-query -W -f='${db:Status-Abbrev}\t${binary:Package}\n' 2>/dev/null |
          awk '$1 == "rc" {print $2}'
      )
      if ((${#rc_packages[@]} > 0)); then
          echo_info "清理残余配置文件..."
          if [[ "$dry_run" == true ]]; then
              printf '  %s\n' "${rc_packages[@]}"
          elif ! apt-get purge -y -- "${rc_packages[@]}"; then
              echo_error "残余配置文件清理失败"
              cleanup_failed=$((cleanup_failed + 1))
          fi
      fi

      # 基础包管理清理
      echo_info "清理冗余软件包及缓存..."
      if [[ "$dry_run" == true ]]; then
          apt-get --simulate autoremove --purge
      elif ! apt-get autoremove --purge -y; then
          echo_error "apt autoremove 执行失败"
          cleanup_failed=$((cleanup_failed + 1))
      fi
      if [[ "$dry_run" == false ]]; then
          if ! apt-get autoclean -y; then
              echo_error "apt autoclean 执行失败"
              cleanup_failed=$((cleanup_failed + 1))
          fi
          if ! apt-get clean -y; then
              echo_error "apt clean 执行失败"
              cleanup_failed=$((cleanup_failed + 1))
          fi
      fi
  else
      echo_info "未检测到完整的 Debian/APT 工具，跳过软件包清理"
  fi

  # 日志清理
  # /run/systemd/system 存在即表示 systemd 在运行；is-system-running 在 degraded 状态下返回非 0，不能用于判断
  if command -v journalctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
      echo_info "压缩并清理系统日志..."
      if [[ "$dry_run" == false ]]; then
          if ! journalctl --rotate; then
              echo_error "journal 日志轮转失败"
              cleanup_failed=$((cleanup_failed + 1))
          fi
          if ! journalctl --vacuum-size="${journal_size}"; then
              echo_error "journal 日志大小清理失败"
              cleanup_failed=$((cleanup_failed + 1))
          fi
          if ! journalctl --vacuum-time="${journal_days}d"; then
              echo_error "journal 日志时间清理失败"
              cleanup_failed=$((cleanup_failed + 1))
          fi
      else
          journalctl --disk-usage
          echo "  保留策略：最近 ${journal_days} 天，最大 ${journal_size}"
      fi
  else
      echo_info "未检测到可用的 systemd journal，跳过系统日志清理"
  fi

  # 临时文件和空目录清理
  if command -v find >/dev/null 2>&1; then
      echo_info "清理 ${tmp_days} 天前的临时文件..."
      if [[ "$dry_run" == true ]]; then
          find /tmp /var/tmp -xdev -mindepth 1 -type f -mtime +"${tmp_days}" -print 2>/dev/null
      elif ! find /tmp /var/tmp -xdev -mindepth 1 -type f -mtime +"${tmp_days}" -delete 2>/dev/null; then
          echo_error "临时文件清理失败"
          cleanup_failed=$((cleanup_failed + 1))
      fi
      if [[ "$dry_run" == false ]]; then
          find /tmp /var/tmp -xdev -mindepth 1 -depth -type d -empty -mtime +"${tmp_days}" -delete 2>/dev/null
      fi
  fi

  # 清理旧系统崩溃转储，避免误删目录或正在使用的进程文件
  if [[ -d /var/crash ]] && command -v find >/dev/null 2>&1; then
      echo_info "清理 ${core_days} 天前的系统崩溃转储..."
      if [[ "$dry_run" == true ]]; then
          find /var/crash -xdev -mindepth 1 -type f -mtime +"${core_days}" -print 2>/dev/null
      elif ! find /var/crash -xdev -mindepth 1 -type f -mtime +"${core_days}" -delete 2>/dev/null; then
          echo_error "系统崩溃转储清理失败"
          cleanup_failed=$((cleanup_failed + 1))
      fi
  fi

  # 只清理超过指定时长的 Docker 构建缓存，不删除容器、镜像或卷
  if command -v docker >/dev/null 2>&1 && command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet docker; then
      echo_info "检测到 Docker 运行中，清理旧构建缓存..."
      if [[ "$dry_run" == true ]]; then
          echo "  保留策略：超过 ${docker_cache_hours} 小时的构建缓存"
      elif ! docker builder prune -f --filter "until=${docker_cache_hours}h"; then
          echo_error "Docker 构建缓存清理失败"
          cleanup_failed=$((cleanup_failed + 1))
      fi
  fi

  disk_after=$(LC_ALL=C df -B1 / 2>/dev/null | awk 'NR == 2 {print $4}')
  disk_after=${disk_after:-0}
  local freed=$((disk_after > disk_before ? disk_after - disk_before : 0))

  if [[ "$dry_run" == true ]]; then
      echo_ok "预览完成，未修改系统"
  elif ((cleanup_failed > 0)); then
      echo_error "系统清理完成，但有 ${cleanup_failed} 项失败"
  else
      echo_ok "系统清理完成"
  fi

  if ((freed > 0)); then
      echo_info "根分区本次可用空间增加约 $((freed / 1024 / 1024)) MB"
  elif [[ "$dry_run" == false ]]; then
      echo_info "根分区可用空间未发生明显变化"
  fi
}

# 获取操作系统名称
get_opsy() {
    echo "${PRETTY_NAME:-$OS_ID}"
}

# 检查虚拟化环境
virt_check() {
  local virt_type="none"
  if command -v systemd-detect-virt >/dev/null 2>&1; then
      virt_type=$(systemd-detect-virt 2>/dev/null || true)
  elif command -v virt-what >/dev/null 2>&1; then
      virt_type=$(virt-what 2>/dev/null | tail -n1)
  fi

  case "${virt_type:-none}" in
      qemu)           virtual="QEMU" ;;
      kvm)            virtual="KVM" ;;
      vmware)         virtual="VMware" ;;
      microsoft)      virtual="Hyper-V" ;;
      openvz)         virtual="OpenVZ" ;;
      lxc*)           virtual="LXC" ;;
      docker)         virtual="Docker" ;;
      wsl)            virtual="WSL" ;;
      none)           virtual="Dedicated" ;;
      *)              virtual="Unknown" ;;
  esac
}

# 检查内核与加速状态
check_status() {
  opsy=$(get_opsy)
  virt_check
  kern=$(uname -r 2>/dev/null || echo "未知")
  arch=$(uname -m 2>/dev/null || echo "未知")
  if command -v sysctl >/dev/null 2>&1; then
      net_congestion_control=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "unknown")
      net_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "unknown")
      available_congestion_control=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || echo "")
  else
      net_congestion_control="unknown"
      net_qdisc="unknown"
      available_congestion_control=""
  fi

  interface_qdiscs=""
  if command -v ip >/dev/null 2>&1 && command -v tc >/dev/null 2>&1; then
      local iface qdisc
      while IFS= read -r iface; do
          iface=${iface%%@*}
          [[ -n "$iface" && "$iface" != "lo" ]] || continue
          qdisc=$(tc qdisc show dev "$iface" 2>/dev/null | awk 'NR == 1 { print $2 }')
          qdisc=${qdisc:-unknown}
          if [[ -n "$interface_qdiscs" ]]; then
              interface_qdiscs="${interface_qdiscs}, "
          fi
          interface_qdiscs="${interface_qdiscs}${iface}:${qdisc}"
      done < <(ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | awk '{print $1}')
  fi
  interface_qdiscs=${interface_qdiscs:-unknown}

  ipv4_egress="未配置"
  ipv6_egress="未配置"
  if command -v ip >/dev/null 2>&1 && command -v tc >/dev/null 2>&1; then
      local iface4 iface6 qdisc4 qdisc6
      iface4=$(ip -4 route show default 2>/dev/null |
          awk 'NR == 1 { for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')
      iface6=$(ip -6 route show default 2>/dev/null |
          awk 'NR == 1 { for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')

      if [[ -n "$iface4" ]]; then
          qdisc4=$(tc qdisc show dev "$iface4" root 2>/dev/null | awk 'NR == 1 { print $2 }')
          qdisc4=${qdisc4:-unknown}
          ipv4_egress="${iface4}:${qdisc4}"
      fi
      if [[ -n "$iface6" ]]; then
          qdisc6=$(tc qdisc show dev "$iface6" root 2>/dev/null | awk 'NR == 1 { print $2 }')
          qdisc6=${qdisc6:-unknown}
          ipv6_egress="${iface6}:${qdisc6}"
      fi
  fi

  active_tcp_congestion=""
  if command -v ss >/dev/null 2>&1; then
      active_tcp_congestion=$(ss -tinH 2>/dev/null |
          grep -Eio '(^|[[:space:]])(bbr[[:alnum:]_]*|bbr2|cubic|reno|vegas|htcp|cdg|dctcp|bic|westwood|veno|illinois|lp|yeah)([[:space:]]|$)' |
          tr '[:upper:]' '[:lower:]' |
          sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//' |
          sort -u |
          paste -sd, -)
  fi
  active_tcp_congestion=${active_tcp_congestion:-无活跃连接}

  # 1. 内核类型判定
  if [[ "$kern" == *bbrplus* ]]; then
      kernel_status="BBRplus"
  elif [[ $(echo "${kern%%-*}" | awk -F. '{if($1>4 || ($1==4 && $2>=9)) print "yes"}') == "yes" ]]; then
      kernel_status="BBR"
  else
      kernel_status="noinstall"
  fi

  # 2. 运行状态判定 (通过 case 简化)
  case "$kernel_status" in
      "BBR"|"BBRplus")
          # 检查当前算法是否匹配内核类型，或者是否为常见的 bbr 变体
          local congestion_available=false algorithm
          for algorithm in $available_congestion_control; do
              if [[ "$algorithm" == "$net_congestion_control" ]]; then
                  congestion_available=true
                  break
              fi
          done
          if [[ "$net_congestion_control" =~ ^(bbr|bbrplus|bbr2|tsunami|nanqinlang) ]] &&
             [[ "$congestion_available" == true ]]; then
              run_status="${net_congestion_control} 启动成功"
          else
              run_status="插件未启动"
          fi
          ;;
      *)
          run_status="未安装加速模块"
          ;;
  esac
}

install_base() {
  remote_execute "install_base.sh"
}

install_docker() {
  remote_execute "install_docker.sh"
}

install_on_my_zsh() {
  remote_execute "myzsh.sh"
}

# 系统优化
optimizing_system() {
  remote_execute "optimizing_system.sh"
}

# 虚拟内存设置
update_swap() {
  remote_execute "swap.sh" "$@"
}

# 更新motd
update_motd() {
  remote_execute "update_motd.sh"
}

# 安装acme命令动态配置域名证书
install_acme() {
  remote_execute "acme/acme.sh" ~/ag/conf/default/acme.conf
}

# 安装 UFW、Fail2ban 和 ipSet
install_ufw() {
  remote_execute "system/install_ufw.sh"
}

install_supervisor() {
  remote_execute "system/supervisor_auto.sh" deploy
}

# 菜单项注册表：编号、菜单文字和执行函数分别维护。
declare -a MENU_IDS=(
    "0" "1" "2" "3" "4" "5" "6" "7" "8" "9"
    "10" "100" "110" "666"
)

declare -A MENU_LABELS=(
    ["0"]="退出"
    ["1"]="系统优化"
    ["2"]="安装 系统基础"
    ["3"]="安装 ufw、fail2ban"
    ["4"]="安装 docker"
    ["5"]="安装 on-my-zsh"
    ["6"]="更新 motd"
    ["7"]="更新 nameserver"
    ["8"]="部署 supervisor"
    ["9"]="清理系统垃圾"
    ["10"]="移除云厂商软件"
    ["100"]="虚拟内存设置"
    ["110"]="安装acme命令动态配置域名证书"
    ["666"]="一键 9、100、1、2、3、4、5、6、8"
)

declare -A MENU_ACTIONS=(
    ["0"]="exit_menu"
    ["1"]="optimizing_system"
    ["2"]="install_base"
    ["3"]="install_ufw"
    ["4"]="install_docker"
    ["5"]="install_on_my_zsh"
    ["6"]="update_motd"
    ["7"]="update_nameserver"
    ["8"]="install_supervisor"
    ["9"]="clean_system_rubbish"
    ["10"]="remove_cloud_pkg"
    ["100"]="update_swap"
    ["110"]="install_acme"
    ["666"]="run_all"
)

exit_menu() {
    exit 0
}
run_all() {
    echo_info "🚀 开始全自动化安装与优化..."
    echo_info "将依次运行以下步骤:"
    echo "  9. 清理系统垃圾"
    echo "  100. 虚拟内存设置（自动推荐）"
    echo "  1. 系统优化"
    echo "  2. 安装 系统基础"
    echo "  3. 安装 ufw、fail2ban"
    echo "  4. 安装 docker"
    echo "  5. 安装 on-my-zsh"
    echo "  6. 更新 motd"
    echo "  8. 部署 supervisor"

    # 先清理，给后续安装和 swap 文件腾出空间，避免小硬盘上中途因空间不足失败
    run_step clean_system_rubbish || { echo_error "666 流程在 clean_system_rubbish 处失败，已停止"; return 1; }
    # swap 不是后续步骤的前置条件，失败或跳过只警告，不中断整个流程
    run_step update_swap auto || echo_warn "虚拟内存设置失败，已跳过，继续后续步骤"
    for cmd in optimizing_system install_base install_ufw install_docker install_on_my_zsh update_motd install_supervisor; do
        run_step "$cmd" || { echo_error "666 流程在 $cmd 处失败，已停止"; return 1; }
    done
    echo_ok "✅ 所有任务已完成！"
}

action_logic() {
    local cmd_num=${1:-}
    [[ -n "$cmd_num" ]] || {
        echo_error "缺少指令"
        return 1
    }
    shift

    local action="${MENU_ACTIONS[$cmd_num]:-}"
    if [[ -n "$action" ]]; then
        if ! declare -F "$action" >/dev/null; then
            echo_error "未找到指令对应的函数 [$action]"
            return 1
        fi

        local start_seconds=$SECONDS
        local start_time
        start_time=$(current_timestamp)
        echo_info "开始时间: $start_time"
        if "$action" "$@"; then
            echo_ok "$action 执行成功"
            echo_info "耗时: $((SECONDS - start_seconds)) 秒"
            return 0
        else
            # 必须写成 local status=$?：若拆成 "local status" 再 "status=$?"，$? 会被
            # local 自身的返回值 0 覆盖，导致失败码被吞掉、恒返回成功
            local status=$?
            echo_error "$action 执行失败"
            echo_info "耗时: $((SECONDS - start_seconds)) 秒"
            return "$status"
        fi
    fi

    echo_error "无效的指令 [$cmd_num]"
    return 1
}

# 交互式菜单界面
menu() {
    echo
    echo -e "—————————————— 返回菜单 ——————————————"
    echo -e "${GreenBG}—————————————— 安装向导 ——————————————${Font}"
    local menu_id
    for menu_id in "${MENU_IDS[@]}"; do
        echo -e "${Green}${menu_id}.${Font} ${MENU_LABELS[$menu_id]}"
    done
    echo -e "————————————————————————————————————————————————————————————————"

    # 在 || 中运行：个别探测命令失败时不让 set -e 直接退出菜单
    check_status || true

    echo -e " 系统信息: ${Green}${opsy:-未知}${Font} | 虚拟化: ${Green}${virtual:-未知}${Font}"
    echo -e " 系统架构: ${Green}${arch:-未知}${Font} | 内核版本: ${Green}${kern:-未知}${Font}"

    if [[ "${kernel_status}" == "noinstall" ]]; then
        echo -e " 当前状态: ${Red}未安装${Font} 加速内核 请先安装内核"
    else
        echo -e " 当前状态: ${Green}已安装${Font} ${Red}${kernel_status}${Font} 加速内核 , ${Green}${run_status}${Font}"
    fi

    echo -e " 默认拥塞控制算法: ${Green}${net_congestion_control}${Font} | 默认队列算法: ${Green}${net_qdisc}${Font}"
    echo -e " 网卡实际队列算法: ${Green}${interface_qdiscs}${Font}"
    echo -e " IPv4 默认出口: ${Green}${ipv4_egress}${Font} | IPv6 默认出口: ${Green}${ipv6_egress}${Font}"
    echo -e " 活跃 TCP 算法: ${Green}${active_tcp_congestion}${Font}"

    while true; do
        read -e -rp " 请输入数字：" menu_num < /dev/tty || {
            echo_error "无法读取终端输入"
            exit 1
        }
        menu_num=$(printf '%s' "$menu_num" | tr -d '[:space:]')

        local valid_menu_item=false
        local menu_id
        for menu_id in "${MENU_IDS[@]}"; do
            if [[ "$menu_id" == "$menu_num" ]]; then
                valid_menu_item=true
                break
            fi
        done

        if [[ "$valid_menu_item" == true ]]; then
            # 失败信息已由 action_logic 输出，返回菜单继续
            action_logic "$menu_num" || true
            break
        fi

        echo_error "无效选项 [$menu_num]，请输入菜单中的数字"
    done
}

# 脚本执行入口判断
if [ -n "${1:-}" ]; then
    # 如果命令行有参数，直接执行逻辑
    # 使用 "$@" 确保所有参数（如 3 a b c）都被完整传递
    action_logic "$@"
else
    # 交互模式使用循环，直到用户选择 0 (退出)
    while true; do
        menu
        # 如果 action_logic 内部 exit 0 了就会退出，
        # 如果没有 exit，则在 menu 执行完后回到这里继续下一次循环
        # 增加一个简单的暂停，方便用户看清上一个命令的结果
        echo -e "\n${Info} 按任意键回到菜单..."
        read -r -n 1 < /dev/tty || true
    done
fi
