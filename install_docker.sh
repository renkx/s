#!/bin/bash
set -Eeuo pipefail

PATH=/bin:/sbin:/usr/bin:/usr/sbin:/usr/local/bin:/usr/local/sbin:~/bin
export PATH

cd "$(
    cd "$(dirname "$0")" || exit
    pwd
)" || exit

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
  echo -e "${Info} ${GreenBG} $* ${Font}"
}

echo_ok() {
  echo -e "${OK} ${GreenBG} $* ${Font}"
}

echo_error() {
  echo -e "${Error} ${RedBG} $* ${Font}" >&2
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
source '/etc/os-release'

check_system() {
  if [[ "${ID}" == "debian" ]]; then
    echo_ok "当前系统为 Debian ${VERSION_ID} (${VERSION_CODENAME})"
    INS="apt"
    run_and_judge "更新 apt 缓存" apt_run "$INS" update
  else
    echo_error "当前系统为 ${ID} ${VERSION_ID} 不在支持的系统列表内，安装中断"
    exit 1
  fi
}

is_root() {
  if [ 0 == $UID ]; then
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
  local official_base="https://download.docker.com/linux/debian"
  local ustc_base="https://mirrors.ustc.edu.cn/docker-ce/linux/debian"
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
  printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] %s %s stable\n' \
    "$architecture" "$DOCKER_REPO_BASE" "$VERSION_CODENAME" |
    tee /etc/apt/sources.list.d/docker.list > /dev/null
}

apply_docker_daemon_config() {
  local desired_config=$1
  local target="/etc/docker/daemon.json"
  local merged_config
  merged_config=$(mktemp)

  mkdir -p /etc/docker
  if [ -f "$target" ]; then
      if ! jq -e . "$target" >/dev/null 2>&1; then
          echo_error "$target 不是有效 JSON，保留现有配置"
          rm -f "$merged_config"
          return 1
      fi
      jq -s '.[0] * .[1]' "$target" "$desired_config" > "$merged_config"
  else
      cp "$desired_config" "$merged_config"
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
  systemctl is-active --quiet docker && docker info >/dev/null 2>&1
}

install_docker() {
  # 参考：https://docs.docker.com/engine/install/debian/#install-using-the-repository
  run_and_judge "安装 Docker 依赖" apt_run "$INS" install -y ca-certificates curl jq
  run_and_judge "创建 apt keyring 目录" install -m 0755 -d /etc/apt/keyrings

  run_and_judge "选择 Docker 软件源" select_docker_repo

  run_and_judge "设置 Docker 软件源" write_docker_apt_source
  run_and_judge "更新 apt 缓存" apt_run "$INS" update
  run_and_judge "安装 docker" apt_run "$INS" install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

  local desired_config
  desired_config=$(mktemp)
  if [[ "$DOCKER_REPO" == "ustc" ]]; then
    cat > "$desired_config" << EOF
{
  "registry-mirrors": [
    "https://m9wl9ue4.mirror.aliyuncs.com",
    "https://docker.xuanyuan.me",
    "https://docker.m.daocloud.io"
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
}

is_root
check_system
install_docker
