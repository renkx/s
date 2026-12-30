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
    for lock in /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock; do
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
  wait_for_apt_lock || return 1
  export DEBIAN_FRONTEND=noninteractive
  "$@"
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
    sleep 1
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
  case "${ID:-}" in
    debian)
      DOCKER_DIST="debian"
      echo_ok "当前系统为 Debian ${VERSION_ID} (${VERSION_CODENAME})"
      ;;
    ubuntu)
      DOCKER_DIST="ubuntu"
      echo_ok "当前系统为 Ubuntu ${VERSION_ID} (${VERSION_CODENAME})"
      ;;
    *)
      echo_error "当前系统为 ${ID:-未知} ${VERSION_ID:-}，仅支持 Debian 和 Ubuntu，安装中断"
      exit 1
      ;;
  esac
  INS="apt"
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

download_docker_gpg_key() {
  local url=$1
  local destination=$2
  local attempt

  for attempt in 1 2 3; do
    if curl -fsSL --connect-timeout 10 --max-time 120 "$url" -o "$destination" 2>/dev/null &&
      [[ -s "$destination" ]]; then
      return 0
    fi
    rm -f "$destination"
    [[ "$attempt" -eq 3 ]] || sleep 2
  done

  return 1
}

# 根据实际 GPG key 下载结果选择软件源；DOCKER_REPO 可显式设为 auto、official 或 ustc
select_docker_repo() {
  # 仓库路径按发行版区分：Docker 官方与 USTC 镜像的 debian/ubuntu 是两套独立仓库，
  # 混用会导致 apt update 404
  local official_base="https://download.docker.com/linux/${DOCKER_DIST}"
  local ustc_base="https://mirrors.ustc.edu.cn/docker-ce/linux/${DOCKER_DIST}"
  local requested_repo="${DOCKER_REPO:-auto}"
  local key_tmp
  local status
  key_tmp=$(mktemp) || {
    echo_error "无法创建 Docker GPG key 临时文件"
    return 1
  }

  case "$requested_repo" in
    auto)
      echo_info "正在检查并下载 Docker 软件源 GPG key..."
      if download_docker_gpg_key "$official_base/gpg" "$key_tmp"; then
        DOCKER_REPO=official
        DOCKER_REPO_BASE=$official_base
      else
        echo_info "Docker 官方源下载失败，尝试 USTC 镜像..."
        if download_docker_gpg_key "$ustc_base/gpg" "$key_tmp"; then
          DOCKER_REPO=ustc
          DOCKER_REPO_BASE=$ustc_base
        else
          rm -f "$key_tmp"
          echo_error "Docker 官方源和 USTC 镜像均无法下载 GPG key"
          return 1
        fi
      fi
      ;;
    official|ustc)
      DOCKER_REPO=$requested_repo
      if [[ "$DOCKER_REPO" == "official" ]]; then
        DOCKER_REPO_BASE=$official_base
      else
        DOCKER_REPO_BASE=$ustc_base
      fi
      if ! download_docker_gpg_key "$DOCKER_REPO_BASE/gpg" "$key_tmp"; then
        rm -f "$key_tmp"
        echo_error "无法从指定的 Docker 软件源下载 GPG key: $DOCKER_REPO"
        return 1
      fi
      ;;
    *)
      rm -f "$key_tmp"
      echo_error "DOCKER_REPO 仅支持 auto、official 或 ustc"
      return 1
      ;;
  esac

  if install -m 0644 "$key_tmp" /etc/apt/keyrings/docker.asc; then
    rm -f "$key_tmp"
  else
    status=$?
    rm -f "$key_tmp"
    echo_error "安装 Docker GPG key 失败 (退出码: $status)"
    return "$status"
  fi

  if [[ "$DOCKER_REPO" == "official" ]]; then
    echo_info "使用 Docker 官方软件源"
  else
    echo_info "使用 USTC Docker 镜像"
  fi
}

write_docker_apt_source() {
  local architecture
  architecture=$(dpkg --print-architecture) || return $?
  # 官方最新文档已改用 deb822 格式的 docker.sources（apt >= 1.1 支持，Debian 13 为 3.0）。
  # 同时删除历史遗留的旧式 docker.list：两者并存会让 apt 报
  # "Target Packages ... is configured multiple times" 重复源警告
  rm -f /etc/apt/sources.list.d/docker.list
  tee /etc/apt/sources.list.d/docker.sources > /dev/null <<EOF
Types: deb
URIs: $DOCKER_REPO_BASE
Suites: $VERSION_CODENAME
Components: stable
Architectures: $architecture
Signed-By: /etc/apt/keyrings/docker.asc
EOF
}

apply_docker_daemon_config() {
  local desired_config=$1
  local target="/etc/docker/daemon.json"
  local merged_config
  merged_config=$(mktemp)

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
      if ! jq -e . "$target" >/dev/null 2>&1; then
          echo_error "$target 不是有效 JSON，保留现有配置"
          rm -f "$merged_config"
          return 1
      fi
      jq -s "$jq_merge" "$target" "$desired_config" > "$merged_config"
  else
      cp "$desired_config" "$merged_config"
  fi

  # 非 systemd 环境（容器/CI）只写入配置文件，跳过服务启停；重启进入 systemd 后自动生效
  if ! systemd_running; then
      if cmp -s "$target" "$merged_config" 2>/dev/null; then
          echo_info "Docker daemon.json 内容未变化（非 systemd 环境，跳过服务操作）"
      else
          echo_info "非 systemd 运行环境，仅写入 daemon.json，重启后生效"
          run_and_judge "写入 Docker daemon.json" install -m 0644 "$merged_config" "$target"
      fi
      rm -f "$merged_config"
      return 0
  fi

  if cmp -s "$target" "$merged_config"; then
      if systemctl is-active --quiet docker; then
          echo_info "Docker daemon.json 内容未变化，Docker 已运行"
      else
          run_and_judge "启动 Docker" systemctl enable --now docker
      fi
  else
      if [ -f "$target" ]; then
          echo_info "Docker daemon.json 将发生变化:"
          diff -u "$target" "$merged_config" || true
      else
          echo_info "新建 Docker daemon.json"
      fi
      run_and_judge "写入 Docker daemon.json" install -m 0644 "$merged_config" "$target"
      if systemctl is-active --quiet docker; then
          run_and_judge "重启 Docker" systemctl restart docker
      else
          run_and_judge "启动 Docker" systemctl enable --now docker
      fi
  fi

  rm -f "$merged_config"
}

verify_docker() {
  # 非 systemd 环境无法启动守护进程，这里只确认安装产物就绪，避免误报失败
  if ! systemd_running; then
      command -v docker >/dev/null 2>&1 && [ -f /etc/docker/daemon.json ]
      return $?
  fi
  systemctl is-active --quiet docker && docker info >/dev/null 2>&1
}

# 卸载 Docker 官方文档明确列出的冲突包。Debian 用户常已用 apt 装过 docker.io，
# 它与 containerd.io 文件冲突，不先移除会让安装直接失败：
# "E: Unable to correct problems, you have held broken packages."
# 仅卸载实际安装的包，避免 apt 因未知包名报错。
remove_conflicting_packages() {
  local conflicts=(docker.io docker-compose docker-doc docker-buildx podman-docker containerd runc)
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
  echo_warn "  详见: https://docs.docker.com/engine/network/packet-filtering-firewalls/#docker-and-ufw"
}

install_docker() {
  # 参考：https://docs.docker.com/engine/install/debian/#install-using-the-repository
  run_and_judge "安装 Docker 依赖" apt_run "$INS" install -y ca-certificates curl jq
  run_and_judge "创建 apt keyring 目录" install -m 0755 -d /etc/apt/keyrings

  run_and_judge "选择 Docker 软件源" select_docker_repo

  run_and_judge "设置 Docker 软件源" write_docker_apt_source
  # 必须在安装 docker-ce 之前：官方文档要求先移除 docker.io/containerd/runc 等冲突包，
  # 否则 containerd.io 与发行版 containerd 文件冲突，安装会报 held broken packages
  run_and_judge "清理冲突组件" remove_conflicting_packages
  run_and_judge "更新 apt 缓存" apt_run "$INS" update
  run_and_judge "安装 docker" apt_run "$INS" install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

  local desired_config
  desired_config=$(mktemp)
  if [[ "$DOCKER_REPO" == "ustc" ]]; then
    cat > "$desired_config" << EOF
{
  "registry-mirrors": [
    "https://docker.m.daocloud.io",
    "https://docker.xuanyuan.me",
    "https://docker.1ms.run"
  ],
  "live-restore": true,
  "userland-proxy": false,
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  }
}
EOF
  else
    cat > "$desired_config" << EOF
{
  "live-restore": true,
  "userland-proxy": false,
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  }
}
EOF
  fi

  apply_docker_daemon_config "$desired_config"
  rm -f "$desired_config"
  run_and_judge "验证 Docker 运行状态" verify_docker
  # Docker 发布端口会绕过 UFW，安装完成后必须提示，否则用户以为防火墙仍然生效
  warn_docker_ufw_bypass
}

is_root
check_system
install_docker
