#!/bin/bash
set -Eeuo pipefail

PATH=/bin:/sbin:/usr/bin:/usr/sbin:/usr/local/bin:/usr/local/sbin:~/bin
export PATH

# 脚本不依赖自身所在目录查找任何文件，无需先 cd 到脚本目录（curl | bash 场景下 $0 也不可靠）。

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
  echo -e "${Info} ${GreenBG} $* ${Font}"
}

echo_ok() {
  echo -e "${OK} ${GreenBG} $* ${Font}"
}

echo_error() {
  echo -e "${Error} ${RedBG} $* ${Font}" >&2
}

echo_warn() {
  echo -e "${Warn} ${Yellow} $* ${Font}" >&2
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

# 首次覆盖已有配置时保存一份原始副本，便于回滚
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

# 将 source 文件内容写入目标同目录临时文件，再 chmod + mv 原子替换
atomic_install_file() {
  local source=$1 target=$2 mode=$3 target_dir temp
  target_dir=$(dirname "$target")
  if ! mkdir -p "$target_dir"; then
      echo_error "创建目录失败: $target_dir"
      return 1
  fi
  temp=$(mktemp "$target_dir/.renkx-write.XXXXXX") || {
      echo_error "无法创建临时文件: $target_dir"
      return 1
  }
  TEMP_FILES+=("$temp")
  if ! cat -- "$source" > "$temp"; then
      rm -f -- "$temp"
      echo_error "写入临时文件失败: $target"
      return 1
  fi
  if ! chmod "$mode" "$temp"; then
      rm -f -- "$temp"
      echo_error "设置临时文件权限失败: $target"
      return 1
  fi
  if ! mv -f -- "$temp" "$target"; then
      rm -f -- "$temp"
      echo_error "原子替换失败: $target"
      return 1
  fi
  return 0
}

on_error() {
  echo_error "执行失败 (退出码: $1, 行: $2): $3"
  echo_error "Docker 安装失败，统一退出码: 1"
  exit 1
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

wait_for_apt_lock() {
  local timeout="${APT_LOCK_WAIT_TIMEOUT:-600}"
  if ! command -v fuser >/dev/null 2>&1; then
    echo_info "安装 psmisc（提供 fuser，用于检测 APT 锁）"
    if ! (apt-get -o "DPkg::Lock::Timeout=$timeout" update >/dev/null &&
      DEBIAN_FRONTEND=noninteractive apt-get -o "DPkg::Lock::Timeout=$timeout" install -y psmisc >/dev/null); then
      echo_error "安装 psmisc 失败"
      return 1
    fi
  fi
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

apt_run() {
  local apt_bin=$1
  shift
  wait_for_apt_lock || return 1
  export DEBIAN_FRONTEND=noninteractive
  "$apt_bin" -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"
}

# systemd 是否作为 PID 1 运行。容器/CI 等非 systemd 环境下配置文件仍会写入并在
# 重启后生效，但跳过 systemctl 运行时命令，避免 set -e 让脚本中途失败退出。
systemd_running() {
  [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1
}

# 执行命令并显式处理其退出状态，避免 set -e 跳过错误提示
run_and_judge() {
  local description=$1
  shift

  if "$@"; then
    echo_ok "$description 完成"
  else
    local status=$?
    echo_error "$description 失败 (退出码: $status)"
    return "$status"
  fi

  return 0
}

#获取系统相关参数
# source 只有在bash下才可用
# shellcheck disable=SC1091  # /etc/os-release 是系统文件，静态分析无法跟踪其内容
source '/etc/os-release'

# install_tool.sh 的发行版判定同时放行 debian 和 ubuntu，这里必须对齐，否则 Ubuntu
# 机器会在上游通过检查后于此中断。Docker 官方对两者提供各自独立的 apt 仓库，
# 仓库路径与 GPG key 路径都不同，用 DOCKER_DIST 区分，不能把 Ubuntu 的 codename
# （如 noble）拼进 debian 仓库路径，否则会 404。
check_system() {
  if [ -z "${VERSION_CODENAME:-}" ]; then
    echo_error "无法从 /etc/os-release 确认系统 codename (VERSION_CODENAME)，安装中断"
    exit 1
  fi
  case "${ID:-}" in
    debian)
      DOCKER_DIST="debian"
      echo_ok "当前系统为 Debian ${VERSION_ID:-} (${VERSION_CODENAME})"
      ;;
    ubuntu)
      DOCKER_DIST="ubuntu"
      echo_ok "当前系统为 Ubuntu ${VERSION_ID:-} (${VERSION_CODENAME})"
      ;;
    *)
      echo_error "当前系统为 ${ID:-未知} ${VERSION_ID:-}，仅支持 Debian 和 Ubuntu，安装中断"
      exit 1
      ;;
  esac
  INS="apt-get"
  run_and_judge "更新 apt 缓存" apt_run "$INS" update
}

is_root() {
  # 用 id -u 而非 $UID 变量：$UID 是 bash 内置只读变量，脚本被 sh 或受限环境调用时可能为空
  if [ "$(id -u)" -eq 0 ]; then
    echo_ok "当前用户是root用户，进入安装流程"
  else
    echo_error "当前用户不是root用户，请切换到root用户后重新执行脚本"
    exit 1
  fi
}

validate_docker_gpg_key() {
  local file=$1
  [ -s "$file" ] &&
    grep -q -- '-----BEGIN PGP PUBLIC KEY BLOCK-----' "$file" 2>/dev/null &&
    grep -q -- '-----END PGP PUBLIC KEY BLOCK-----' "$file" 2>/dev/null
}

download_docker_gpg_key() {
  local url=$1
  local destination=$2
  local attempt

  for attempt in 1 2 3; do
    if curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 10 --max-time 120 \
      "$url" -o "$destination" 2>/dev/null &&
      validate_docker_gpg_key "$destination"; then
      return 0
    fi
    rm -f "$destination"
    [[ "$attempt" -eq 3 ]] || sleep 2
  done

  return 1
}

# 写入 Docker deb822 软件源；先写目标同目录临时文件再原子替换，成功后再删除旧式 docker.list
write_docker_apt_source() {
  local base_url=$1
  local architecture target target_dir temp
  architecture=$(dpkg --print-architecture) || return $?
  target="/etc/apt/sources.list.d/docker.sources"
  target_dir=$(dirname "$target")
  if ! mkdir -p "$target_dir"; then
      echo_error "创建目录失败: $target_dir"
      return 1
  fi
  temp=$(mktemp "$target_dir/.docker.sources.XXXXXX") || {
      echo_error "无法创建 Docker 软件源临时文件"
      return 1
  }
  TEMP_FILES+=("$temp")
  if ! cat > "$temp" <<EOF
Types: deb
URIs: $base_url
Suites: $VERSION_CODENAME
Components: stable
Architectures: $architecture
Signed-By: /etc/apt/keyrings/docker.asc
EOF
  then
      rm -f -- "$temp"
      echo_error "写入 Docker 软件源临时文件失败"
      return 1
  fi

  if [ -f "$target" ] && cmp -s "$target" "$temp"; then
      echo_info "$target 内容未变化"
      rm -f -- "$temp"
  else
      if [ -f "$target" ]; then
          echo_info "$target 将发生变化:"
          diff -u "$target" "$temp" || true
      else
          echo_info "新建配置文件: $target"
      fi
      if ! chmod 0644 "$temp"; then
          rm -f -- "$temp"
          echo_error "设置 Docker 软件源临时文件权限失败"
          return 1
      fi
      if ! mv -f -- "$temp" "$target"; then
          rm -f -- "$temp"
          echo_error "原子替换 Docker 软件源失败"
          return 1
      fi
  fi

  # 新源成功写入后再删除历史遗留的旧式 docker.list：两者并存会让 apt 报重复源警告
  rm -f /etc/apt/sources.list.d/docker.list
  return 0
}

# 选择并验证 Docker 软件源：下载 GPG key、原子写入软件源并执行 apt update；
# DOCKER_REPO=auto 时官方源和 USTC 镜像都会尝试，包括 apt update 失败时的回退。
configure_docker_repo() {
  local official_base="https://download.docker.com/linux/${DOCKER_DIST}"
  local ustc_base="https://mirrors.ustc.edu.cn/docker-ce/linux/${DOCKER_DIST}"
  local requested_repo="${DOCKER_REPO:-auto}"
  local candidates=() repo base key_tmp
  local source_target="/etc/apt/sources.list.d/docker.sources"
  local prev_source="" had_original_source=0
  local idx=0 total

  case "$requested_repo" in
    auto)
      candidates=(official ustc)
      ;;
    official|ustc)
      candidates=("$requested_repo")
      ;;
    *)
      echo_error "DOCKER_REPO 仅支持 auto、official 或 ustc"
      return 1
      ;;
  esac
  total=${#candidates[@]}

  # 记录当前软件源原文件（用于全部候选源失败时回滚），首次覆盖前另存一份永久备份
  if [ -f "$source_target" ]; then
      backup_file_once "$source_target"
      prev_source=$(mktemp) || {
          echo_error "无法创建 Docker 软件源回滚副本"
          return 1
      }
      TEMP_FILES+=("$prev_source")
      if cp -p -- "$source_target" "$prev_source"; then
          had_original_source=1
      else
          rm -f -- "$prev_source"
          prev_source=""
      fi
  fi

  for repo in "${candidates[@]}"; do
    idx=$((idx + 1))
    if [ "$repo" = "official" ]; then
      base=$official_base
    else
      base=$ustc_base
    fi
    echo_info "尝试 Docker 软件源: ${repo} (${base})..."

    key_tmp=$(mktemp) || {
      echo_error "无法创建 Docker GPG key 临时文件"
      return 1
    }
    TEMP_FILES+=("$key_tmp")
    if ! download_docker_gpg_key "${base}/gpg" "$key_tmp"; then
      rm -f -- "$key_tmp"
      echo_warn "无法从 ${repo} 下载有效的 Docker GPG key"
      continue
    fi
    if ! atomic_install_file "$key_tmp" /etc/apt/keyrings/docker.asc 0644; then
      rm -f -- "$key_tmp"
      echo_error "安装 Docker GPG key 失败"
      return 1
    fi
    rm -f -- "$key_tmp"

    if ! write_docker_apt_source "$base"; then
      echo_error "写入 Docker 软件源失败: ${repo}"
      return 1
    fi
    if apt_run "$INS" update; then
      DOCKER_REPO="$repo"
      if [ "$repo" = "official" ]; then
        echo_info "使用 Docker 官方软件源"
      else
        echo_info "使用 USTC Docker 镜像"
      fi
      return 0
    fi
    echo_warn "软件源 ${repo} 更新 apt 缓存失败"
    if [ "$idx" -lt "$total" ]; then
      echo_info "尝试切换备用 Docker 软件源..."
    fi
  done

  # 所有候选源都失败时回滚软件源文件，避免残留不可用源导致后续 apt 操作全部失败
  if [ "$had_original_source" -eq 1 ] && [ -n "$prev_source" ]; then
      atomic_install_file "$prev_source" "$source_target" 0644 || true
  else
      rm -f -- "$source_target" || true
  fi
  echo_error "Docker 软件源配置失败，官方源与备用源均不可用或 apt update 均失败"
  return 1
}

apply_docker_daemon_config() {
  local desired_config=$1
  local target="/etc/docker/daemon.json"
  local merged_config prev_config="" had_prev=0
  local action_desc
  local -a service_cmd
  merged_config=$(mktemp) || {
      echo_error "无法创建 Docker daemon.json 临时文件"
      return 1
  }
  TEMP_FILES+=("$merged_config")

  # registry-mirrors 是数组，jq 的 * 运算符会整体替换而不是合并，直接 .[0] * .[1]
  # 会静默丢弃用户已配置的私有镜像加速地址。这里对数组单独取并集（保留原有顺序、
  # 去重），其余键仍按 "期望值覆盖现有值" 处理；双方都没有 mirrors 时不凭空插入空数组。
  # jq 程序体本就不该被 shell 展开，单引号是有意为之
  # shellcheck disable=SC2016
  local jq_merge='
    .[0] as $cur | .[1] as $new
    | ($cur * $new) as $merged
    | (($cur["registry-mirrors"] // []) + ($new["registry-mirrors"] // [])) as $all
    | (reduce $all[] as $x ([]; if (. | index($x)) then . else . + [$x] end)) as $uniq
    | if ($uniq | length) > 0 then ($merged + {"registry-mirrors": $uniq})
      else ($merged | del(.["registry-mirrors"])) end
  '

  mkdir -p /etc/docker
  if [ -f "$target" ]; then
      if ! jq -e 'type == "object" and (.["registry-mirrors"] == null or (.["registry-mirrors"] | type == "array"))' "$target" >/dev/null 2>&1; then
          echo_error "$target 不是有效 JSON 对象，或其 registry-mirrors 不是数组，保留现有配置"
          rm -f -- "$merged_config"
          return 1
      fi
      if ! jq -s "$jq_merge" "$target" "$desired_config" > "$merged_config"; then
          echo_error "合并 Docker daemon.json 失败，保留现有配置"
          rm -f -- "$merged_config"
          return 1
      fi
  else
      cp -- "$desired_config" "$merged_config" || {
          echo_error "准备 Docker daemon.json 失败"
          rm -f -- "$merged_config"
          return 1
      }
  fi

  # 非 systemd 环境（容器/CI）只写入配置文件，跳过服务启停；重启进入 systemd 后自动生效
  if ! systemd_running; then
      if cmp -s "$target" "$merged_config" 2>/dev/null; then
          echo_info "Docker daemon.json 内容未变化（非 systemd 环境，跳过服务操作）"
      else
          echo_info "非 systemd 运行环境，仅写入 daemon.json，重启后生效"
          if [ -f "$target" ]; then
              backup_file_once "$target"
          fi
          if ! run_and_judge "写入 Docker daemon.json" atomic_install_file "$merged_config" "$target" 0644; then
              rm -f -- "$merged_config"
              return 1
          fi
      fi
      rm -f -- "$merged_config"
      return 0
  fi

  if cmp -s "$target" "$merged_config"; then
      if systemctl is-active --quiet docker; then
          echo_info "Docker daemon.json 内容未变化，Docker 已运行"
      else
          run_and_judge "启动 Docker" systemctl enable --now docker
      fi
      rm -f -- "$merged_config"
      return 0
  fi

  if [ -f "$target" ]; then
      echo_info "Docker daemon.json 将发生变化:"
      diff -u "$target" "$merged_config" || true
      backup_file_once "$target"
      prev_config=$(mktemp) || {
          echo_error "无法创建 Docker daemon.json 回滚副本"
          rm -f -- "$merged_config"
          return 1
      }
      TEMP_FILES+=("$prev_config")
      if cp -p -- "$target" "$prev_config"; then
          had_prev=1
      else
          rm -f -- "$prev_config"
          prev_config=""
          echo_warn "无法保存 daemon.json 回滚副本，重启失败时不会自动恢复"
      fi
  else
      echo_info "新建 Docker daemon.json"
  fi
  if ! run_and_judge "写入 Docker daemon.json" atomic_install_file "$merged_config" "$target" 0644; then
      rm -f -- "$merged_config" "$prev_config"
      return 1
  fi

  if systemctl is-active --quiet docker; then
      action_desc="重启 Docker"
      service_cmd=(systemctl restart docker)
  else
      action_desc="启动 Docker"
      service_cmd=(systemctl enable --now docker)
  fi

  if ! run_and_judge "$action_desc" "${service_cmd[@]}"; then
      echo_warn "${action_desc} 失败，回滚 daemon.json 到修改前版本"
      if [ "$had_prev" -eq 1 ] && [ -n "$prev_config" ]; then
          if ! atomic_install_file "$prev_config" "$target" 0644; then
              echo_error "回滚 Docker daemon.json 失败，请手动修复: $target"
          fi
      else
          rm -f -- "$target" || true
      fi
      if systemctl is-active --quiet docker; then
          systemctl restart docker || echo_warn "回滚后重启 Docker 仍失败，请手动检查: journalctl -u docker"
      else
          systemctl start docker || echo_warn "回滚后启动 Docker 仍失败，请手动检查: journalctl -u docker"
      fi
      rm -f -- "$merged_config" "$prev_config"
      return 1
  fi

  rm -f -- "$merged_config" "$prev_config"
  return 0
}

verify_docker() {
  # 非 systemd 环境无法启动守护进程，这里只确认安装产物就绪，避免误报失败
  if ! systemd_running; then
      command -v docker >/dev/null 2>&1 && [ -f /etc/docker/daemon.json ]
      return $?
  fi
  # systemctl restart/enable 返回后 daemon 可能尚未就绪，轮询等待最多 30 秒
  local i
  for ((i = 1; i <= 30; i++)); do
      if systemctl is-active --quiet docker && docker info >/dev/null 2>&1; then
          return 0
      fi
      sleep 1
  done
  return 1
}

# 卸载 Docker 官方文档明确列出的冲突包。Debian 用户常已用 apt 装过 docker.io，
# 它与 containerd.io 文件冲突，不先移除会让安装直接失败：
# "E: Unable to correct problems, you have held broken packages."
# 仅卸载实际安装的包，避免 apt 因未知包名报错。
remove_conflicting_packages() {
  local conflicts=(docker.io docker-compose docker-compose-v2 docker-doc docker-buildx podman-docker containerd runc)
  local installed=() pkg status

  for pkg in "${conflicts[@]}"; do
    status=$(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null) || status=""
    case "$status" in
      "install ok installed"|"deinstall ok config-files") installed+=("$pkg") ;;
    esac
  done

  if [ "${#installed[@]}" -eq 0 ]; then
    echo_info "未检测到与 Docker 官方包冲突的组件"
    return 0
  fi

  echo_info "检测到冲突包: ${installed[*]}，按官方文档先行卸载..."
  # purge 而非 remove，一并清掉旧配置文件；镜像/容器/卷数据位于 /var/lib/docker，不受影响
  run_and_judge "卸载冲突包" apt_run "$INS" purge -y "${installed[@]}"
}

# 提示 Docker 与 UFW 的已知不兼容：Docker 在 nat 表插入 DNAT 规则，容器发布端口
# 的流量会在 INPUT 链之前被分流，从而完全绕过 UFW 规则。
# 参见 https://docs.docker.com/engine/network/packet-filtering-firewalls/#docker-and-ufw
warn_docker_ufw_bypass() {
  if ! command -v ufw >/dev/null 2>&1; then
    return 0
  fi
  # 不用 `| head -1`：pipefail 下 head 先退出会让上游 ufw 收到 SIGPIPE 返回 141，
  # 造成命令替换退出码不确定的竞态。直接取完整输出后匹配首行更稳妥。
  local ufw_state
  ufw_state=$(ufw status 2>/dev/null) || ufw_state=""
  case "$ufw_state" in
    "Status: active"*) ;;
    *) return 0 ;;
  esac

  echo_warn "检测到 UFW 已启用：Docker 发布容器端口时会绕过 UFW 规则（流量在 nat 表被提前分流）。"
  echo_warn "  需要限制容器端口时，请把规则加到 DOCKER-USER 链，例如："
  echo_warn "    iptables -I DOCKER-USER -p tcp --dport 8080 -j DROP"
  echo_warn "  注意：手工 iptables 规则重启后可能丢失，建议写入 /etc/ufw/after.rules 或用 systemd 服务持久化"
  echo_warn "  详见: https://docs.docker.com/engine/network/packet-filtering-firewalls/#docker-and-ufw"
}

install_docker() {
  # 参考：https://docs.docker.com/engine/install/debian/#install-using-the-repository
  run_and_judge "安装 Docker 依赖" apt_run "$INS" install -y ca-certificates curl jq
  run_and_judge "创建 apt keyring 目录" install -m 0755 -d /etc/apt/keyrings

  # 必须在安装 docker-ce 之前：官方文档要求先移除 docker.io/containerd/runc 等冲突包，
  # 否则 containerd.io 与发行版 containerd 文件冲突，安装会报 held broken packages
  run_and_judge "清理冲突组件" remove_conflicting_packages
  run_and_judge "配置 Docker 软件源并更新 apt 缓存" configure_docker_repo
  run_and_judge "安装 docker" apt_run "$INS" install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

  local desired_config include_live_restore=1 swarm_state=""
  local mirrors_json='[]'
  desired_config=$(mktemp) || {
      echo_error "无法创建 Docker daemon.json 临时文件"
      return 1
  }
  TEMP_FILES+=("$desired_config")

  # Swarm 模式不支持 live-restore；检测到 Swarm 状态时跳过该配置项
  if command -v docker >/dev/null 2>&1; then
      swarm_state=$(docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null || true)
  fi
  if [ -z "$swarm_state" ] && [ -d /var/lib/docker/swarm ]; then
      swarm_state="existing"
  fi
  case "$swarm_state" in
      active|pending|locked|error|existing)
          include_live_restore=0
          echo_warn "检测到 Docker Swarm 状态 (${swarm_state})，Swarm 不支持 live-restore，daemon.json 将不启用 live-restore"
          ;;
  esac

  if [[ "$DOCKER_REPO" == "ustc" ]]; then
      mirrors_json='["https://docker.m.daocloud.io","https://docker.xuanyuan.me","https://docker.1ms.run"]'
  fi
  if ! jq -n --arg live "$include_live_restore" --argjson mirrors "$mirrors_json" '
      { "userland-proxy": false, "log-driver": "json-file", "log-opts": { "max-size": "10m", "max-file": "3" } }
      + (if $live == "1" then {"live-restore": true} else {} end)
      + (if ($mirrors | length) > 0 then {"registry-mirrors": $mirrors} else {} end)
  ' > "$desired_config"; then
      echo_error "生成 Docker daemon.json 失败"
      rm -f -- "$desired_config"
      return 1
  fi

  if ! apply_docker_daemon_config "$desired_config"; then
      rm -f -- "$desired_config"
      return 1
  fi
  rm -f -- "$desired_config"
  run_and_judge "验证 Docker 运行状态" verify_docker
  # Docker 发布端口会绕过 UFW，安装完成后必须提示，否则用户以为防火墙仍然生效
  warn_docker_ufw_bypass
}

is_root
check_system
install_docker
