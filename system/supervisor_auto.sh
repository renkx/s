#!/bin/bash
set -Eeuo pipefail

# ========================================================
# 功能:
#   1. deploy 模式: 检测网络，生成指向 GitHub/Gitee 的引导脚本
#   2. run 模式: 自动安装、监控配置变化、资源自动启停
# ========================================================

# [配置区] 定义两个源地址
GITHUB_URL="https://raw.githubusercontent.com/renkx/s/main/system/supervisor_auto.sh"
GITEE_URL="https://gitee.com/renkx/ss/raw/main/system/supervisor_auto.sh"

# 服务以 root 运行，配置路径固定，不依赖 $HOME
SOURCE_CONF="/root/ag/conf/default/supervisor.conf"
TARGET_LINK="/etc/supervisor/conf.d/supervisor.conf"
SERVICE_NAME="supervisor-auto"
MONITOR_INTERVAL="${MONITOR_INTERVAL:-10}"
TEMP_FILES=()

cleanup() {
  for temp in "${TEMP_FILES[@]:-}"; do
    rm -f -- "$temp"
  done
}
trap cleanup EXIT

require_root() {
  if [[ $EUID -ne 0 ]]; then
    echo "错误：部署和运行模式需要 root 权限，请使用 sudo 执行。" >&2
    exit 1
  fi
}

write_with_diff() {
  local target=$1
  local mode=$2
  local changed_var=$3
  local temp
  temp=$(mktemp)
  TEMP_FILES+=("$temp")
  cat > "$temp"

  if [ -f "$target" ] && cmp -s "$target" "$temp"; then
      echo "$target 内容未变化"
  else
      if [ -f "$target" ]; then
          echo "$target 将发生变化:"
          diff -u "$target" "$temp" || true
      else
          echo "新建配置文件: $target"
      fi
      install -m "$mode" "$temp" "$target"
      printf -v "$changed_var" 1
  fi
  rm -f -- "$temp"
}

# --- 核心函数：网络环境判断 (决定后续下载源) ---
check_network_env() {
  [ -n "${IsGlobal:-}" ] && return

  echo "🔍 正在分析网络路由以选择最佳下载源..."

  # 1. 核心判断：使用 Google 204 服务进行内容校验
  # -L: 跟踪重定向 (防止某些机房劫持到自己的登录页)
  # -w %{http_code}: 只输出 HTTP 状态码
  # --connect-timeout 2: 尝试建立连接的最长等待时间
  # -m 4: 整个请求（包括下载数据）的总限时
  local check_code
  check_code=$(curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 2 -m 4 -w "%{http_code}" "https://www.google.com/generate_204" -o /dev/null 2>/dev/null) || check_code=""

  if [ "$check_code" = "204" ]; then
    ENV_TIP="🌍 海外 (Global)"
    IsGlobal=1
  else
    # 2. 如果 Google 不通，尝试国内高可靠地址确认是否断网
    # 阿里或百度的 HTTPS 服务在国内是绝对稳定的
    local cn_code
    cn_code=$(curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 2 -m 3 -w "%{http_code}" "https://www.baidu.com" -o /dev/null 2>/dev/null) || cn_code=""

    if [ "$cn_code" = "200" ]; then
      ENV_TIP="🇨🇳 国内 (Mainland China)"
      IsGlobal=0
    else
      ENV_TIP="🚫 网络连接异常"
      IsGlobal=0
    fi
  fi

  export IsGlobal
  echo "📍 网络定位: $ENV_TIP"
}

LAST_HASH=""
LAST_REMOTE_CHECK=0
REMOTE_CHECK_INTERVAL="${REMOTE_CHECK_INTERVAL:-3600}"
APT_BACKOFF=""

# 返回 0: 无更新；返回 2: 远程脚本已变化；其他: 检查失败，忽略
check_remote_update() {
  local url tmp cur_sha new_sha
  url="${REMOTE_URL:-$GITHUB_URL}"
  tmp=$(mktemp)
  if ! curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 10 -m 60 "$url" -o "$tmp" 2>/dev/null; then
    echo "⚠️ 远程脚本检查失败，稍后重试" >&2
    rm -f -- "$tmp"
    return 1
  fi
  if ! bash -n "$tmp" 2>/dev/null; then
    echo "⚠️ 远程脚本语法检查失败，忽略本次更新" >&2
    rm -f -- "$tmp"
    return 1
  fi
  cur_sha=$(sha256sum "$0" | awk '{print $1}')
  new_sha=$(sha256sum "$tmp" | awk '{print $1}')
  rm -f -- "$tmp"
  [ "$cur_sha" = "$new_sha" ] && return 0
  return 2
}

check_remote_update_due() {
  local now rc=0
  now=$(date +%s)
  [ $((now - LAST_REMOTE_CHECK)) -lt "$REMOTE_CHECK_INTERVAL" ] && return 0
  LAST_REMOTE_CHECK=$now
  check_remote_update || rc=$?
  if [ "$rc" -eq 2 ]; then
    echo "⬆️ 检测到远程脚本更新，退出后由 systemd 重新拉取运行"
    exit 0
  fi
}

ensure_supervisor_installed() {
  command -v supervisorctl >/dev/null 2>&1 && return 0
  echo "📦 正在安装 Supervisor..."
  apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq supervisor
}

ensure_link() {
  local target_resolved source_resolved
  target_resolved=$(readlink -f -- "$TARGET_LINK" 2>/dev/null || true)
  source_resolved=$(readlink -f -- "$SOURCE_CONF" 2>/dev/null || true)
  [ "$target_resolved" = "$source_resolved" ] && return 0

  echo "🔗 建立/修正软链接: $TARGET_LINK -> $SOURCE_CONF"
  if [ -e "$TARGET_LINK" ] && [ ! -L "$TARGET_LINK" ]; then
    echo "⚠️ $TARGET_LINK 原为普通文件，将被软链接替换" >&2
  fi
  mkdir -p "$(dirname "$TARGET_LINK")" || return 1
  ln -sfn -- "$SOURCE_CONF" "$TARGET_LINK" || return 1
  systemctl restart supervisor || echo "⚠️ 重启 supervisor 失败" >&2
}

ensure_service_running() {
  systemctl is-enabled --quiet supervisor || systemctl enable supervisor || echo "⚠️ 启用 supervisor 失败" >&2
  if ! systemctl is-active --quiet supervisor; then
    echo "▶️ 启动 Supervisor 服务..."
    systemctl start supervisor || echo "⚠️ 启动 supervisor 失败" >&2
  fi
}

sync_config() {
  local current_hash
  current_hash=$(sha256sum "$SOURCE_CONF" | awk '{print $1}') || return 1
  [ "$current_hash" = "$LAST_HASH" ] && return 0
  if [ -z "$LAST_HASH" ]; then
    LAST_HASH=$current_hash
    return 0
  fi
  echo "⚡ 检测到配置变更，执行 supervisorctl update..."
  if supervisorctl reread && supervisorctl update; then
    LAST_HASH=$current_hash
  else
    echo "⚠️ Supervisor 配置更新失败，将在下次轮询重试" >&2
  fi
}

stop_idle_supervisor() {
  if systemctl is-active --quiet supervisor; then
    echo "💤 未发现配置，停止 Supervisor..."
    systemctl stop supervisor || echo "⚠️ 停止 supervisor 失败" >&2
  fi
  # 关闭开机自启，避免开机后空跑；配置出现时由监控循环重新启用
  if systemctl is-enabled --quiet supervisor; then
    systemctl disable supervisor || echo "⚠️ 禁用 supervisor 开机自启失败" >&2
  fi
}

# --- 模式 1: 部署模式 (用户手动执行) ---
if [[ "${1:-}" == "deploy" ]]; then
    require_root
    echo "🚀 正在执行部署模式..."

    # 1. 运行网络检测并获取地址
    check_network_env

    if [[ "$IsGlobal" == "1" ]];then
      echo "🌍 检测到海外环境，使用 GitHub 源"
      SELECTED_URL=$GITHUB_URL
    else
      echo "🇨🇳 检测到国内环境，使用 Gitee 源"
      SELECTED_URL=$GITEE_URL
    fi

    BOOT_CHANGED=0
    SERVICE_CHANGED=0

    # 2. 生成引导脚本：根据检测到的网络环境写入固定的远程地址
    write_with_diff /usr/local/bin/supervisor-boot.sh 0755 BOOT_CHANGED << EOF
#!/bin/bash
set -Eeuo pipefail

# 引导脚本启动时重新检测网络，并保留部署时选择的地址作为备用
GITHUB_URL="$GITHUB_URL"
GITEE_URL="$GITEE_URL"
REMOTE_SHA256="\${SUPERVISOR_AUTO_SHA256:-}"
TEMP_SCRIPT=\$(mktemp)
trap 'rm -f -- "\$TEMP_SCRIPT"' EXIT

if curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 2 -m 4 "https://www.google.com/generate_204" -o /dev/null 2>/dev/null; then
  REMOTE_URL="\$GITHUB_URL"
else
  REMOTE_URL="\$GITEE_URL"
fi
# 运行模式需要知道当前源，用于定期检查远程脚本更新
export REMOTE_URL

download_script() {
  local url=\$1
  echo "🔄 [\$(date)] 正在同步远程逻辑: \$url"
  curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 10 --retry 3 --retry-delay 2 --max-time 120 "\$url" -o "\$TEMP_SCRIPT"
  bash -n "\$TEMP_SCRIPT"
  if [ -n "\$REMOTE_SHA256" ]; then
    printf '%s  %s\n' "\$REMOTE_SHA256" "\$TEMP_SCRIPT" | sha256sum -c -
  fi
}

if ! download_script "\$REMOTE_URL"; then
  echo "⚠️ 首选脚本下载失败，尝试备用源..." >&2
  if [ "\$REMOTE_URL" = "\$GITHUB_URL" ]; then
    FALLBACK_URL="\$GITEE_URL"
  else
    FALLBACK_URL="\$GITHUB_URL"
  fi
  download_script "\$FALLBACK_URL"
fi

bash "\$TEMP_SCRIPT" run
EOF

    # 3. 写入 Systemd 服务配置
    write_with_diff "/etc/systemd/system/${SERVICE_NAME}.service" 0644 SERVICE_CHANGED << EOF
[Unit]
Description=Supervisor Remote Auto-Monitor
Wants=network-online.target
After=network-online.target
StartLimitIntervalSec=300
StartLimitBurst=10

[Service]
Type=simple
ExecStart=/usr/local/bin/supervisor-boot.sh
User=root
Restart=always
RestartSec=15
TimeoutStopSec=10
# 确保无人值守安装
Environment=DEBIAN_FRONTEND=noninteractive

[Install]
WantedBy=multi-user.target
EOF

    if [ "$SERVICE_CHANGED" -eq 1 ]; then
        systemctl daemon-reload
    fi
    systemctl enable "${SERVICE_NAME}.service"
    if systemctl is-active --quiet "${SERVICE_NAME}.service"; then
        if [ "$BOOT_CHANGED" -eq 1 ] || [ "$SERVICE_CHANGED" -eq 1 ]; then
            systemctl restart "${SERVICE_NAME}.service"
        fi
    else
        systemctl start "${SERVICE_NAME}.service"
    fi
    echo "✅ 部署完成！当前节点已绑定源: $SELECTED_URL"
    exit 0
fi

# --- 模式 2: 运行模式 (由引导脚本调用) ---
if [[ "${1:-}" == "run" ]]; then
    require_root

    if command -v flock >/dev/null 2>&1; then
        mkdir -p /run/lock
        exec 9>/run/lock/supervisor-auto.lock
        if ! flock -n 9; then
            echo "⚠️ supervisor-auto 已有一个运行实例，本进程退出"
            exit 0
        fi
    else
        echo "⚠️ 未找到 flock，无法加锁；请手动确保只运行一个实例" >&2
    fi

    trap 'echo "🛑 收到停止信号，退出监控"; exit 0' TERM INT

    # sleep 放到后台并用 wait 等待，才能让 TERM/INT 立即生效，而不是等本轮 sleep 结束
    echo "👀 远程监控逻辑已激活 (PID: $$)..."
    APT_BACKOFF=$MONITOR_INTERVAL

    while true; do
        check_remote_update_due

        sleep_for=$MONITOR_INTERVAL
        if [ -f "$SOURCE_CONF" ]; then
            if ensure_supervisor_installed; then
                APT_BACKOFF=$MONITOR_INTERVAL
                ensure_link || echo "⚠️ 无法修正 Supervisor 配置软链接，将在下次轮询重试" >&2
                ensure_service_running
                sync_config || echo "⚠️ 无法读取配置文件哈希，将在下次轮询重试" >&2
            else
                # apt 失败时按指数退避重试，上限 300 秒，避免频繁占用 apt 锁
                echo "⚠️ Supervisor 安装失败，${APT_BACKOFF} 秒后重试..." >&2
                sleep_for=$APT_BACKOFF
                if [ $((APT_BACKOFF * 2)) -gt 300 ]; then
                    APT_BACKOFF=300
                else
                    APT_BACKOFF=$((APT_BACKOFF * 2))
                fi
            fi
        else
            # 源文件不存在时停止并关闭自启，节省资源
            stop_idle_supervisor
            LAST_HASH=""
        fi

        sleep "$sleep_for" &
        wait $! || true
    done
fi

echo "用法: curl ... | bash -s -- deploy"
exit 1