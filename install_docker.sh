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
  # shellcheck disable=SC2145
  echo -e "${Info} ${GreenBG} $@ ${Font}"
}

echo_ok() {
  # shellcheck disable=SC2145
  echo -e "${OK} ${GreenBG} $@ ${Font}"
}

echo_error() {
  # shellcheck disable=SC2145
  echo -e "${Error} ${RedBG} $@ ${Font}" >&2
}

wait_for_apt_lock() {
  command -v fuser >/dev/null 2>&1 || return 0
  local timeout="${APT_LOCK_WAIT_TIMEOUT:-300}"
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

# 依据上个命令是否成功，判断是否继续执行
judge() {
  if [[ 0 -eq $? ]]; then
    echo_ok "$1 完成"
    sleep 1
  else
    echo_error "$1 失败"
    exit 1
  fi
}

# 检测执行结果，并输出相应的提示信息
check_result() {
  if [[ 0 -eq $? ]]; then
    echo_ok "$1 [成功]"
  else
    echo_error "$1 [失败]"
  fi
}

#获取系统相关参数
# source 只有在bash下才可用
source '/etc/os-release'

#从VERSION中提取发行版系统的英文名称，为了在debian/ubuntu下添加相对应的Nginx apt源
VERSION=$(echo "${VERSION}" | awk -F "[()]" '{print $2}')

# 卸载软件
remove() {
  if [ $# -eq 0 ]; then
      echo_error "未提供软件包参数!"
      return 1
  fi

  for package in "$@"; do
      if command -v apt &>/dev/null; then
          apt_run apt purge -y "$package"
      elif command -v yum &>/dev/null; then
          yum remove -y "$package"
      elif command -v apk &>/dev/null; then
          apk del "$package"
      else
          echo_error "未知的包管理器!"
          return 1
      fi
  done

  return 0
}

check_system() {
  if [[ "${ID}" == "debian" && ${VERSION_ID} -ge 8 ]]; then
    echo_ok "当前系统为 Debian ${VERSION_ID} ${VERSION}"
    INS="apt"
    apt_run "$INS" update
  else
    echo_error "当前系统为 ${ID} ${VERSION_ID} ${VERSION} 不在支持的系统列表内，安装中断"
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
  check_code=$(curl -sL -k --connect-timeout 2 -m 4 -w "%{http_code}" "https://www.google.com/generate_204" -o /dev/null 2>/dev/null) || check_code=""

  if [ "$check_code" = "204" ]; then
    ENV_TIP="🌍 海外 (Global)"
    IsGlobal=1
  else
    # 2. 如果 Google 不通，尝试国内高可靠地址确认是否断网
    # 阿里或百度的 HTTPS 服务在国内是绝对稳定的
    local cn_code
    cn_code=$(curl -sL -k --connect-timeout 2 -m 3 -w "%{http_code}" "https://www.baidu.com" -o /dev/null 2>/dev/null) || cn_code=""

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
          systemctl enable --now docker
          judge "启动 Docker"
      fi
  else
      if [ -f "$target" ]; then
          echo_info "Docker daemon.json 将发生变化:"
          diff -u "$target" "$merged_config" || true
      else
          echo_info "新建 Docker daemon.json"
      fi
      install -m 0644 "$merged_config" "$target"
      systemctl daemon-reload
      if systemctl is-active --quiet docker; then
          systemctl restart docker
      else
          systemctl enable --now docker
      fi
      judge "应用 Docker daemon.json"
  fi

  rm -f "$merged_config"
}

install_docker() {
  # 检测网络
  check_network_env

  if [[ "${ID}" == "debian" ]]; then
      # 参考：https://docs.docker.com/engine/install/debian/#install-using-the-repository
    apt_run "$INS" update
    apt_run "$INS" install -y ca-certificates curl jq
    install -m 0755 -d /etc/apt/keyrings
    judge "安装 docker 依赖"

    # 检测是国外
    if [[ "$IsGlobal" == "1" ]];then

      echo_ok "能访问国外，使用官方docker源"

      # 添加官方GPG key
      curl -fsSL --retry 3 --connect-timeout 10 --max-time 120 https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
      chmod a+r /etc/apt/keyrings/docker.asc
      judge "添加官方GPG key"

      # 设置源
      echo \
        "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian \
        $(. /etc/os-release && echo "$VERSION_CODENAME") stable" | \
        tee /etc/apt/sources.list.d/docker.list > /dev/null
      judge "设置 docker 源"
      apt_run "$INS" update
      judge "更新 apt 缓存"
      apt_run "$INS" install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
      judge "安装 docker"

      local desired_config
      desired_config=$(mktemp)
      cat > "$desired_config" << EOF
{
  "userland-proxy": false,
  "exec-opts": ["native.cgroupdriver=systemd"],
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  }
}
EOF
      apply_docker_daemon_config "$desired_config"
      rm -f "$desired_config"

    else

      echo_ok "不能访问国外，使用阿里的docker源"
      # 安装GPG证书
      curl -fsSL --retry 3 --connect-timeout 10 --max-time 120 https://mirrors.ustc.edu.cn/docker-ce/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
      chmod a+r /etc/apt/keyrings/docker.asc
      judge "添加GPG key"

      # 设置源
      echo \
        "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://mirrors.ustc.edu.cn/docker-ce/linux/debian \
        $(. /etc/os-release && echo "$VERSION_CODENAME") stable" | \
        tee /etc/apt/sources.list.d/docker.list > /dev/null
      judge "设置 docker 源"
      apt_run "$INS" update
      judge "更新 apt 缓存"
      apt_run "$INS" install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
      judge "安装 docker"

      local desired_config
      desired_config=$(mktemp)
      cat > "$desired_config" << EOF
{
  "registry-mirrors": [
    "https://m9wl9ue4.mirror.aliyuncs.com",
    "https://docker.xuanyuan.me",
    "https://docker.m.daocloud.io"
  ],
  "userland-proxy": false,
  "exec-opts": ["native.cgroupdriver=systemd"],
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  }
}
EOF
      apply_docker_daemon_config "$desired_config"
      rm -f "$desired_config"
    fi

    else
      echo_error "当前系统为 ${ID} ${VERSION_ID} 不在支持的系统列表内，安装中断"
      exit 1
    fi
}

is_root
check_system
install_docker
