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

SOURCE_CONF="$HOME/ag/conf/default/supervisor.conf"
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

[Service]
Type=simple
ExecStart=/usr/local/bin/supervisor-boot.sh
User=root
Restart=always
RestartSec=15
TimeoutStopSec=10
StartLimitIntervalSec=300
StartLimitBurst=10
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

    LAST_HASH=""
    echo "👀 远程监控逻辑已激活 (PID: $$)..."

    while true; do
        # 1. 检查源文件是否存在
        if [ -f "$SOURCE_CONF" ]; then

            # A. 确保安装 Supervisor
            if ! command -v supervisorctl &> /dev/null; then
                echo "📦 正在安装 Supervisor..."
                if ! apt-get update -qq || ! DEBIAN_FRONTEND=noninteractive apt-get install -y -qq supervisor; then
                    echo "⚠️ Supervisor 安装失败，稍后重试..."
                    sleep "$MONITOR_INTERVAL"
                    continue
                fi
            fi

            # B. 检查并修正软链接
            TARGET_RESOLVED=$(readlink -f -- "$TARGET_LINK" 2>/dev/null || true)
            SOURCE_RESOLVED=$(readlink -f -- "$SOURCE_CONF" 2>/dev/null || true)
            if [ "$TARGET_RESOLVED" != "$SOURCE_RESOLVED" ]; then
                echo "🔗 建立/修正软链接: $TARGET_LINK -> $SOURCE_CONF"
                mkdir -p "$(dirname "$TARGET_LINK")"
                if ln -sfn -- "$SOURCE_CONF" "$TARGET_LINK"; then
                    systemctl restart supervisor
                else
                    echo "⚠️ 无法修正 Supervisor 配置软链接"
                    sleep "$MONITOR_INTERVAL"
                    continue
                fi
            fi

            # C. 确保服务在线
            if ! systemctl is-active --quiet supervisor; then
                echo "▶️ 启动 Supervisor 服务..."
                systemctl start supervisor
            fi

            # D. 配置变动检测 (SHA-256 校验)
            CURRENT_HASH=$(sha256sum "$SOURCE_CONF" | awk '{print $1}')
            if [ "$CURRENT_HASH" != "$LAST_HASH" ]; then
                if [ -n "$LAST_HASH" ]; then
                    echo "⚡ 检测到配置变更，执行 supervisorctl update..."
                    if supervisorctl reread && supervisorctl update; then
                        LAST_HASH="$CURRENT_HASH"
                    else
                        echo "⚠️ Supervisor 配置更新失败，将在下次轮询重试"
                    fi
                else
                    LAST_HASH="$CURRENT_HASH"
                fi
            fi

        else
            # 2. 如果源文件不存在，停止进程节省资源
            if systemctl is-active --quiet supervisor; then
                echo "💤 未发现配置，停止 Supervisor..."
                systemctl stop supervisor
            fi
            LAST_HASH=""
        fi

        sleep "$MONITOR_INTERVAL"
    done
fi

echo "用法: curl ... | bash -s -- deploy"
exit 1