#!/bin/bash
PATH=/bin:/sbin:/usr/bin:/usr/sbin:/usr/local/bin:/usr/local/sbin:~/bin
export PATH
set -Eeuo pipefail

# 将 CONF_FILE 转为绝对路径
CONF_FILE="${1:-}"
if [ -n "$CONF_FILE" ]; then
  CONF_FILE=$(realpath "$CONF_FILE" 2>/dev/null || printf '%s' "$CONF_FILE")
fi
# 判断是否是手动强制执行 (crontab 任务不会带这个参数)
FORCE_RENEW=0
[[ "${2:-}" == "--force" ]] && FORCE_RENEW=1
# 证书剩余有效天数小于或等于 25 天时更新
RENEW_BEFORE_DAYS=25

# root 权限校验（写 /etc/logrotate.d、/var/log 与操作 root crontab 均需 root）
if [ "$(id -u)" -ne 0 ]; then
    echo "❌ 请使用 root 权限运行本脚本"
    exit 1
fi
# 固定使用 root 的家目录（与 cron 执行 root 任务时的 HOME 一致）：
# 脚本写的是 root crontab，若沿用调用者环境变量 HOME（如 sudo -E 保留普通用户 HOME），
# 首次安装会把 runner 写到用户家目录，而 cron 以 root 身份再跑时会生成 /root/acme.sh 的
# 第二条定时任务，导致同一配置永久重复。取 passwd 中 uid=0 的家目录，失败时回退 /root
HOME_DIR="$(getent passwd 0 2>/dev/null | cut -d: -f6)" || HOME_DIR=""
HOME_DIR="${HOME_DIR:-/root}"

# 依赖预检：flock 缺失时下面加锁会直接 command not found 崩溃（util-linux）
for dep in curl openssl flock; do
    if ! command -v "$dep" >/dev/null 2>&1; then
        echo "❌ 缺少依赖命令: $dep，请先安装（apt-get install -y curl openssl util-linux）"
        exit 1
    fi
done

# 加锁，保证唯一执行（/run/lock 在精简系统上可能不存在/只读挂载，或锁路径被目录占用，降级到 /tmp）
LOCK_DIR="/run/lock"
# 仅 mkdir -p 成功不足以证明可写：/run 只读挂载时 mkdir -p 对已存在目录仍返回 0，
# 后续 exec 200> 会在 set -e 下直接崩溃。用子 shell 试写 fd 200 确认锁文件确实可打开
if ! { mkdir -p "$LOCK_DIR" 2>/dev/null && (exec 200>"$LOCK_DIR/acme_install_cert.lock") 2>/dev/null; }; then
  LOCK_DIR="/tmp"
fi
LOCK_FILE="$LOCK_DIR/acme_install_cert.lock"
# 重定向失败在非交互 bash 中会直接退出（if 也拦不住），先在子 shell 探测再正式打开
if ! (exec 200>"$LOCK_FILE") 2>/dev/null; then
  echo "❌ 无法创建锁文件: $LOCK_FILE"
  exit 1
fi
exec 200>"$LOCK_FILE"
if ! flock -n 200; then
    echo "❌ 脚本已经在运行中，退出"
    exit 1
fi
# fd 200 没有 CLOEXEC，会被所有子进程继承；若钩子/acme.sh 派生常驻后台进程，
# 锁会被该子进程一直持有，导致后续 cron 全部报"脚本已经在运行中"。
# 因此下方执行外部命令（尤其是用户钩子）时统一加 200>&- 关闭 fd 200。
# 退出时关闭 fd 200 释放锁。不删除锁文件：删除后其他进程可能在新 inode 上同时拿到锁
INSTALL_TMP=""
GIT_TMP=""
LR_TMP=""
RUNNER_TMP=""
cleanup() {
  exec 200>&-
  if [ -n "$INSTALL_TMP" ]; then rm -f "$INSTALL_TMP"; fi
  if [ -n "$GIT_TMP" ]; then rm -rf -- "$GIT_TMP"; fi
  if [ -n "$LR_TMP" ] && [ -f "$LR_TMP" ]; then rm -f -- "$LR_TMP"; fi
  if [ -n "$RUNNER_TMP" ] && [ -f "$RUNNER_TMP" ]; then rm -f -- "$RUNNER_TMP"; fi
  return 0
}
trap cleanup EXIT

# 参数校验
if [ -z "$CONF_FILE" ] || [ ! -f "$CONF_FILE" ]; then
    echo "❌ 配置文件不存在: $CONF_FILE"
    exit 1
fi

# 读取配置文件 (告诉 ShellCheck 忽略外部源缺失警告)
# shellcheck source=/dev/null
source "$CONF_FILE"

# 最终生成的本地脚本文件
RUNNER="$HOME_DIR/acme.sh"

# 变量存在性校验（${ARR[@]+x} 守卫：未定义与空数组在 bash 中不可区分，统一提示；
# 直接 ${#ARR[@]} 在 set -u 下遇到未定义会崩，必须用守卫形式）
# shellcheck disable=SC2198  # +x 守卫形式合法，展开为标量"x"或空串，非数组操作数误用
if [ -z "${CERT_ITEMS[@]+x}" ]; then
    echo "❌ CERT_ITEMS 未定义或为空，请在配置文件中声明域名列表"
    exit 1
fi
# POST_HOOK_COMMANDS 为可选数组：本轮有证书更新成功时，在全部域名处理完后统一执行。
# 配置未定义时归一化为空数组，否则 set -u 下 ${#ARR[@]} 会直接报 unbound 崩溃
# （证书已签发成功之后炸掉整个脚本）
# shellcheck disable=SC2198  # +x 守卫形式合法（同 CERT_ITEMS 处说明）
# 注意必须用 [@]+x 而非 +x：后者只查 0 号元素，误声明为关联数组时会漏进未定义分支被静默清空
if [ -z "${POST_HOOK_COMMANDS[@]+x}" ]; then
  unset POST_HOOK_COMMANDS
  POST_HOOK_COMMANDS=()
elif [[ "$(declare -p POST_HOOK_COMMANDS 2>/dev/null)" == "declare -A"* ]]; then
  echo "❌ POST_HOOK_COMMANDS 必须为普通数组: POST_HOOK_COMMANDS=(\"命令1\" \"命令2\")"
  exit 1
fi
# POST_HOOK_EXCLUDE_DOMAINS 为可选数组：排除名单内的域名即使证书更新成功，
# 也不触发全局 POST_HOOK_COMMANDS（用于某些域名不需要服务重载的场景）。
# 只要本轮有任一"非排除"域名更新成功，全局钩子照常执行。配置示例：
#   POST_HOOK_EXCLUDE_DOMAINS=("ahk.20300808.xyz")
# 支持精确域名；条目含 * 时按通配匹配（如 "*.example.com"）。
# 注意：不影响 DOMAIN_HOOKS 单域名专属命令，两者独立
# shellcheck disable=SC2198  # +x 守卫形式合法（同 CERT_ITEMS 处说明）
if [ -z "${POST_HOOK_EXCLUDE_DOMAINS[@]+x}" ]; then
  # 先 unset：配置里若误声明为关联数组，直接赋值索引数组会报 cannot convert
  unset POST_HOOK_EXCLUDE_DOMAINS
  POST_HOOK_EXCLUDE_DOMAINS=()
elif [[ "$(declare -p POST_HOOK_EXCLUDE_DOMAINS 2>/dev/null)" == "declare -A"* ]]; then
  echo "❌ POST_HOOK_EXCLUDE_DOMAINS 必须为普通数组: POST_HOOK_EXCLUDE_DOMAINS=(\"域名1\" \"*.example.com\")"
  exit 1
fi

# 判断域名是否在 POST_HOOK 排除名单中（0=在名单内）
is_post_hook_excluded() {
  local d="$1" pat
  for pat in ${POST_HOOK_EXCLUDE_DOMAINS[@]+"${POST_HOOK_EXCLUDE_DOMAINS[@]}"}; do
    # shellcheck disable=SC2254  # 有意让 $pat 作为通配模式参与匹配
    case "$d" in
      $pat) return 0 ;;
    esac
  done
  return 1
}
# DOMAIN_HOOKS 为可选关联数组：某个域名证书更新成功后立即单独执行该域名的命令，
# 与 POST_HOOK_COMMANDS 相互独立，两者都可省略。配置示例：
#   declare -A DOMAIN_HOOKS=(
#     ["api.example.com"]="systemctl reload nginx"
#     ["blog.example.com"]="bash /opt/hooks/blog.sh"
#   )
# 注意：key 必须与 CERT_ITEMS 中的域名完全一致（关联数组按键精确匹配，不支持通配符）
# 未定义时归一化为空关联数组；若误用普通索引数组，按键取值会进入算术上下文导致
# 语义错乱，显式拒绝并给出正确写法
# shellcheck disable=SC2198  # +x 守卫形式合法（同 CERT_ITEMS 处说明）
if [ -z "${DOMAIN_HOOKS[@]+x}" ]; then
  # 先 unset：配置里若定义过空的普通索引数组，直接 declare -A 会报 cannot convert
  unset DOMAIN_HOOKS
  declare -gA DOMAIN_HOOKS=()
elif [[ "$(declare -p DOMAIN_HOOKS 2>/dev/null)" != "declare -A"* ]]; then
  echo "❌ DOMAIN_HOOKS 必须声明为关联数组: declare -A DOMAIN_HOOKS=([\"域名\"]=\"命令\")"
  exit 1
fi
# 可选：申请证书所用邮箱，可在配置文件中覆盖
ACME_EMAIL="${ACME_EMAIL:-m@renkx.com}"

ACME_INS="$HOME_DIR/.acme.sh/acme.sh"
LOG="/var/log/acme_install_cert.log"
LOGROTATE_CONF="/etc/logrotate.d/acme_install_cert"
# 精简系统可能没有 /var/log；不预先创建会让首个 log() 的 tee 在 pipefail 下中断整个续期
mkdir -p "$(dirname "$LOG")" 2>/dev/null || true

# ===== 写入 logrotate 配置（每次运行覆盖，保证与脚本一致）=====
# 先写临时文件再原子替换，避免中断留下半截配置导致 logrotate 解析报错
if [ -d /etc/logrotate.d ]; then
  LR_TMP=$(mktemp /etc/logrotate.d/.acme_install_cert.XXXXXX)
  cat > "$LR_TMP" <<EOF
$LOG {
    # 超过 10MB 才轮转
    size 10M
    # 最多保留 3 个旧日志
    rotate 3
    # gzip 压缩
    compress
    # 本次轮转先不压缩，等下一次再压缩
    delaycompress
    # 文件不存在不报错
    missingok
    # 空文件不轮转
    notifempty
    # 不影响正在写日志的脚本
    copytruncate
}
EOF
  chmod 0644 "$LR_TMP"
  mv -f "$LR_TMP" "$LOGROTATE_CONF"
else
  echo "⚠️ /etc/logrotate.d 不存在，跳过 logrotate 配置写入"
fi

# 终端可见 + 写日志 + 重定向 stdout
log() {
  local msg
  msg="$(date '+%F %T') $1"
  # -a 追加，-i 忽略中断信号（防止 Ctrl+C 时 log 写入不完整）
  # 日志目录只读/不可写时降级为仅终端输出，不能让 pipefail + set -e 中断证书续期
  if ! echo "$msg" | tee -a -i "$LOG" 2>/dev/null; then
    printf '%s\n' "$msg"
    return 0
  fi
}

# 检测网络
check_network_env() {
  log "🔍 正在分析网络路由 ..."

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
    fi
  fi

  export IsGlobal
  log "📍 网络定位: $ENV_TIP"
}

# acme.sh 安装时可能自动创建内置 cron。
# 如果保留它，会绕过当前脚本的 25 天计时与后置 Hook。
disable_acme_builtin_cron() {
  log "正在禁用 acme.sh 内置 cron..."
  if "$ACME_INS" --uninstall-cronjob 200>&-; then
      log "✅ acme.sh 内置 cron 已禁用，当前脚本为唯一续期入口"
      return 0
  fi
  # 命令失败可能只是老版本不支持 --uninstall-cronjob，不代表内置 cron 仍在。
  # 仅当确实残留 acme 内置续期条目时才判定为风险，避免误伤整个续期链路。
  # pipefail 下 grep -q 走管道有 SIGPIPE 竞态，先全量捕获再匹配
  local existing_cron
  existing_cron="$(crontab -l 2>/dev/null || true)"
  if [ -n "$existing_cron" ] && grep -qF -- "--cron --home" <<< "$existing_cron"; then
      log "❌ 禁用 acme.sh 内置 cron 失败且检测到残留条目，停止执行以避免重复续期"
      exit 1
  fi
  log "⚠️ acme.sh 未提供 --uninstall-cronjob（可能为老版本），未检测到内置 cron 残留，继续执行"
}

# 检测证书过期时间
check_cert_expiry() {
  local cert_path="$1"
  # 剩余有效天数小于等于该阈值时返回 0（需要更新）
  local renew_limit="${2:-25}"

  # 1. 检查文件是否存在
  if [ ! -f "$cert_path" ]; then
    return 0 # 不存在则需要申请
  fi

  # 2. 一次 openssl 调用同时获取生效与到期日期（-noout -dates 输出 notBefore / notAfter）
  # openssl 对损坏/非证书文件会返回非 0 并向 stderr 打印错误；这里显式吞掉错误码与
  # stderr，交由下方空值判断走"重新申请"分支，避免 set -e 直接崩溃
  local cert_dates raw_start_date="" raw_end_date=""
  # 用单个 awk 把两行解析成 "notBefore值<TAB>notAfter值"，任一日期缺失则不输出
  cert_dates=$(
    openssl x509 -in "$cert_path" -noout -dates 2>/dev/null |
      awk -F= '
        /^notBefore=/ { start = $2 }
        /^notAfter=/  { end = $2 }
        END { if (start != "" && end != "") printf "%s\t%s\n", start, end }
      '
  ) || cert_dates=""
  if [ -n "$cert_dates" ]; then
    IFS=$'\t' read -r raw_start_date raw_end_date <<< "$cert_dates" || true
  fi

  # 3. 转换为 Unix 时间戳 (处理生效日期)
  # 注意：GNU date 对空串会返回"今天 0 点"的有效时间戳而非报错，故必须先判空
  # OpenSSL 始终输出英文月份缩写（如 Jan），但 GNU date -d 会按 LC_TIME 解析月份名；
  # 在 zh_CN.UTF-8 等中文 locale 下 "Jan  2 ..." 解析失败，会把有效证书误判为损坏并每次
  # cron 都强制续期（触发 CA 限流）。必须固定 LC_ALL=C 解析，TZ=UTC 保证按 GMT 计算时间戳
  local start_timestamp="" expire_timestamp=""
  if [ -n "$raw_start_date" ]; then
    start_timestamp=$(LC_ALL=C TZ=UTC date -d "$raw_start_date" +%s 2>/dev/null) || start_timestamp=""
  fi

  # 4. 转换为 Unix 时间戳 (处理到期日期)
  if [ -n "$raw_end_date" ]; then
    expire_timestamp=$(LC_ALL=C TZ=UTC date -d "$raw_end_date" +%s 2>/dev/null) || expire_timestamp=""
  fi

  # 5. 如果任意一个解析失败（含证书损坏、openssl/date 无法解析），安全起见返回 0 (申请新证书)
  if [ -z "$start_timestamp" ] || [ -z "$expire_timestamp" ]; then
    log "⚠️ 无法解析证书日期格式（文件可能损坏），将重新申请"
    return 0
  fi

  # 6. 获取当前时间戳，计算“已过去的天数”和“剩余天数”
  local now_timestamp
  now_timestamp=$(date +%s)
  local passed_days=$(( (now_timestamp - start_timestamp) / 86400 ))
  local remaining_days=$(( (expire_timestamp - now_timestamp) / 86400 ))

  # 7. 判断逻辑：剩余有效天数小于等于阈值时更新
  if [ "$remaining_days" -le "$renew_limit" ]; then
    log "📅 证书剩余 $remaining_days 天，准备更新 (阈值: 剩余 $renew_limit 天)"
    return 0 # 需要更新
  else
    log "✅ 证书已使用 $passed_days 天 (剩余 $remaining_days 天)，跳过更新 (阈值: 剩余 $renew_limit 天)"
    return 1 # 跳过
  fi
}

# 生成并安装证书
gen_install_cert() {
  local any_success=0
  local any_excluded_success=0
  local any_failure=0
  # 从配置文件读取 RENEW_BEFORE_DAYS，若无则默认为 25
  local renew_limit="${RENEW_BEFORE_DAYS:-25}"

  # 快照配置里的全局 DNS 凭据（可能未定义，用 :- 兜底防 set -u）。
  # 每轮循环用局部 dns_env 组装本域名凭据，绝不 export，避免跨域名串号。
  local G_CF_Token="${CF_Token:-}" G_CF_Account_ID="${CF_Account_ID:-}" G_CF_Zone_ID="${CF_Zone_ID:-}"
  local G_Ali_Key="${Ali_Key:-}" G_Ali_Secret="${Ali_Secret:-}"
  local dns_env=()
  local domain_hook=""

  for item in "${CERT_ITEMS[@]}"; do
    IFS='|' read -r domain provider key_file fullchain_file VALUE1 VALUE2 VALUE3 <<< "$item"

    if [ -z "$domain" ] || [ -z "$provider" ] || [ -z "$key_file" ] || [ -z "$fullchain_file" ]; then
      log "❌ CERT_ITEMS 格式错误（需要 域名|provider|key文件|fullchain文件）: $item"
      any_failure=1
      continue
    fi

    log "👉 处理域名: $domain (dns=$provider)"

    local need_issue=0
    local dns_type=""

    # 如果不是强制模式，且证书还在有效期内，则跳过
    if [ "$FORCE_RENEW" -eq 1 ]; then
        log "🚀 [手动模式] 强制申请开启"
        need_issue=1
    else
        # 自动模式/常规运行：检查有效期
        if check_cert_expiry "$fullchain_file" "$renew_limit"; then
            need_issue=1
        fi
    fi

    # 只有当需要更新时，才走申请和安装逻辑
    if [ "$need_issue" -eq 1 ]; then
        # --- 自动创建证书存放目录 ---
        # 使用 dirname 获取文件所在的父目录
        local key_dir
        local cert_dir
        key_dir=$(dirname "$key_file")
        cert_dir=$(dirname "$fullchain_file")

        if [ ! -d "$key_dir" ]; then
            log "📁 创建 Key 存放目录: $key_dir"
            mkdir -p "$key_dir"
        fi

        if [ ! -d "$cert_dir" ]; then
            log "📁 创建证书存放目录: $cert_dir"
            mkdir -p "$cert_dir"
        fi

        # 每个域名独立解析凭据：不使用 export，避免上一域名的凭据泄漏给下一域名
        # （串号会让 VALUE 为空的域名静默复用前一个域名的 token，签错账号）
        dns_env=()
        case "$provider" in
          cf)
            # ${VAR:-} 兜底：配置未定义全局 CF_* 时不触发 set -u 崩溃，交由"参数不完整"跳过
            local TOKEN="${VALUE1:-$G_CF_Token}"
            local ACCOUNT_ID="${VALUE2:-$G_CF_Account_ID}"
            local ZONE_ID="${VALUE3:-$G_CF_Zone_ID}"

            if [ -z "$TOKEN" ] || [ -z "$ACCOUNT_ID" ] || [ -z "$ZONE_ID" ]; then
              log "⚠️ 跳过 ${domain}：CF 参数不完整"
              any_failure=1
              continue
            fi
            dns_env=(CF_Token="$TOKEN" CF_Account_ID="$ACCOUNT_ID" CF_Zone_ID="$ZONE_ID")
            dns_type="dns_cf"
            ;;
          ali)
            local KEY="${VALUE1:-$G_Ali_Key}"
            local SECRET="${VALUE2:-$G_Ali_Secret}"

            if [ -z "$KEY" ] || [ -z "$SECRET" ]; then
              log "⚠️ 跳过 ${domain}：Aliyun 参数不完整"
              any_failure=1
              continue
            fi
            dns_env=(Ali_Key="$KEY" Ali_Secret="$SECRET")
            dns_type="dns_ali"
            ;;
          *)
            log "❌ 未知 DNS provider: $provider"
            any_failure=1
            continue
            ;;
        esac

        # 申请并安装（凭据仅通过 env 注入本次调用，不污染后续域名）
        if env ${dns_env[@]+"${dns_env[@]}"} "$ACME_INS" --issue --dns "$dns_type" --keylength ec-256 --force -d "$domain" 200>&-; then
            log "✅ 证书申请成功: $domain"
            if "$ACME_INS" --install-cert --ecc -d "$domain" --key-file "$key_file" --fullchain-file "$fullchain_file" 200>&-; then
                log "✅ 证书安装成功: $domain"
                # 私钥仅 root 可读
                chmod 600 "$key_file" || log "⚠️ 无法设置私钥权限: $key_file"
                # 排除名单内的域名成功只记入 any_excluded_success，
                # 不会单独触发全局 POST_HOOK_COMMANDS
                if is_post_hook_excluded "$domain"; then
                    log "🚫 [$domain] 在 POST_HOOK 排除名单中，其成功不触发全局后置命令"
                    any_excluded_success=1
                else
                    any_success=1  # 只有这里真正成功了，才会把状态置为 1
                fi
                # 该域名专属钩子：证书更新成功后立即执行（未配置则跳过）
                # ${ARR[key]:-} 形式在 set -u 下对缺失键安全
                domain_hook="${DOMAIN_HOOKS[$domain]:-}"
                if [ -n "$domain_hook" ]; then
                    log "👉 执行 [$domain] 专属命令"
                    if ! bash -c "$domain_hook" 200>&-; then
                        log "⚠️ [$domain] 专属命令执行失败: $domain_hook"
                    fi
                fi
            else
                log "❌ 证书安装失败: $domain"
                any_failure=1
            fi
        else
            log "❌ 申请证书失败: $domain"
            any_failure=1
        fi
    fi
  done

  # 只要本轮有"非排除"证书安装成功就执行后置命令，否则已续期的证书不会被服务加载
  # ${arr[@]+"${arr[@]}"} 写法兼容 bash<4.4 空数组 + set -u
  if [ "$any_success" -eq 1 ] && [ "${#POST_HOOK_COMMANDS[@]}" -gt 0 ]; then
    log "👉 执行证书后置命令"
    for cmd in ${POST_HOOK_COMMANDS[@]+"${POST_HOOK_COMMANDS[@]}"}; do
      log "➡️ $cmd"
      if ! bash -c "$cmd" 200>&-; then
        log "⚠️ 后置命令执行失败: $cmd"
      fi
    done
  elif [ "$any_success" -eq 0 ] && [ "$any_excluded_success" -eq 1 ] && [ "${#POST_HOOK_COMMANDS[@]}" -gt 0 ]; then
    log "ℹ️ 本轮仅排除名单内域名更新成功，跳过全局后置命令"
  fi
  if [ "$any_failure" -eq 1 ]; then
    log "⚠️ 本轮有证书更新失败（已成功的证书仍会执行后置命令）"
  fi
}

# 设置 crontab 任务
set_cronjob() {
  # 无 crontab 命令（未装 cron）时只告警跳过，不能让 set -e 连带中断后续证书续期
  if ! command -v crontab >/dev/null 2>&1; then
    log "⚠️ crontab 命令不存在（可能未安装 cron），跳过定时任务设置；证书续期仍可手动执行"
    return 0
  fi
  [ -f "$RUNNER" ] || {
    log "❌ runner 不存在，跳过 cron 设置"
    return 0
  }

  # 结合主机名和路径生成固定随机时间 (0-59 min, 0-5 hour)
  # 这样：不同机器会错开，同机器不同配置也会错开
  local seed
  seed=$(echo "$(hostname)$CONF_FILE" | cksum | cut -d' ' -f1)
  local rand_min=$(( seed % 60 ))
  # 限制在凌晨 0-5 点之间随机；用右移取不同数位，避免与 rand_min 相关（60 是 6 的倍数）
  local rand_hour=$(( (seed >> 8) % 6 ))

  local cmd_part="bash \"$RUNNER\" \"$CONF_FILE\""
  local legacy_cmd_part="bash $RUNNER $CONF_FILE"
  local cron_time="$rand_min $rand_hour * * *"
  local full_entry="$cron_time $cmd_part > /dev/null 2>&1"

  # 获取当前 crontab，确保换行符正确
  local current_cron
  current_cron="$(crontab -l 2>/dev/null || true)"

  local new_cron
  local found=0

  if grep -qF -e "$cmd_part" -e "$legacy_cmd_part" <<< "$current_cron"; then
    found=1
  fi

  # shellcheck disable=SC2016  # awk 程序体里的 $0 等由 awk 自身解析，勿让 shell 展开
  new_cron=$(
    # 通过 env 为 awk 注入变量（值经 awk ENVIRON 读取，避免 -v 的反斜杠转义问题），
    # 不在子 shell 中 export，防止污染外层同名变量
    printf '%s\n' "$current_cron" |
      env NEW_ENTRY="$full_entry" RUNNER="$RUNNER" CONF_FILE="$CONF_FILE" \
        awk '
        {
          line=$0
          # 行尾补一个空格，让无引号旧格式必须整体匹配（防止 /path/conf.sh 误匹配 /path/conf.shx）
          is_ours=(index(line, "bash \"" ENVIRON["RUNNER"] "\" \"" ENVIRON["CONF_FILE"] "\"") > 0 ||
                   index(line " ", "bash " ENVIRON["RUNNER"] " " ENVIRON["CONF_FILE"] " ") > 0)
          if (is_ours) {
            if (!found) {
              print ENVIRON["NEW_ENTRY"]
              found=1
            }
            next
          }
          print line
        }
        END {
          if (!found) print ENVIRON["NEW_ENTRY"]
        }
      '
  )

  if [ "$new_cron" = "$current_cron" ]; then
    log "✅ 任务 [$CONF_FILE] 已存在，crontab 无需修改"
    return 0
  fi

  if [ "$found" -eq 1 ]; then
    log "🔄 任务 [$CONF_FILE] 已清理重复项并保留唯一一条"
  else
    log "✅ 任务 [$CONF_FILE] 已新增至末尾"
  fi

  # 5. 回写并过滤空行（grep 无匹配行时返回 1，不能让 pipefail 连带崩溃）
  local filtered
  filtered=$(printf '%s\n' "$new_cron" | grep -v '^$' || true)
  if [ -z "$filtered" ]; then
    log "⚠️ 过滤后 crontab 内容为空，跳过回写"
    return 0
  fi
  if ! printf '%s\n' "$filtered" | crontab -; then
    log "❌ 回写 crontab 失败"
    return 0
  fi
}

# 生成本地可执行脚本
generate_acme() {
  # 用全局变量登记临时文件，保证 generate_acme 中途失败时 cleanup() 也能回收
  RUNNER_TMP=$(mktemp)

  # 网络探测函数直接复用主脚本中的 check_network_env，保证两处逻辑一致
  {
    cat <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail

# 加上这行，确保 cron 自动执行时能认得 curl 等命令
PATH=/bin:/sbin:/usr/bin:/usr/sbin:/usr/local/bin:/usr/local/sbin:~/bin
export PATH

# 接收配置文件路径参数
CONF_FILE="${1:-}"
if [ -z "$CONF_FILE" ] || [ ! -f "$CONF_FILE" ]; then
    echo "❌ 配置文件不存在: $CONF_FILE"
    exit 1
fi

# 读取可选的 UPDATE_SHA256（远程脚本校验值）
# shellcheck source=/dev/null
source "$CONF_FILE"

log() {
  echo "$1"
}

EOF
    declare -f check_network_env
    cat <<'EOF'

check_network_env

# 统一 Curl 下载参数
# --connect-timeout 6: 连接超时
# --max-time 30: 增加到 30 秒，确保脚本下载完整
CURL_OPTS=(
  --silent
  --show-error
  --location
  --fail
  --connect-timeout 6
  --max-time 30
  --retry 2
  --retry-delay 1
)

GITHUB_URL="https://raw.githubusercontent.com/renkx/s/main/acme/acme.sh"
GITEE_URL="https://gitee.com/renkx/ss/raw/main/acme/acme.sh"
DOWNLOAD_TMP=$(mktemp)
trap 'rm -f "$DOWNLOAD_TMP"' EXIT

if [[ "$IsGlobal" == "1" ]]; then
  echo "🌍 检测到海外环境，优先使用 GitHub 源：$GITHUB_URL"
  # 尝试读取 GitHub，如果失败则自动切换到 Gitee
  if curl "${CURL_OPTS[@]}" "$GITHUB_URL" > "$DOWNLOAD_TMP"; then
    echo "🚀 GitHub 源下载成功"
  else
    echo "⚠️ GitHub 连接超时或失败"
    echo "🔄 正在尝试切换到 Gitee 备用源：$GITEE_URL"
    if ! curl "${CURL_OPTS[@]}" "$GITEE_URL" > "$DOWNLOAD_TMP"; then
      echo "❌ 所有更新源均不可用，执行失败"
      exit 1
    fi
  fi
else
  echo "🇨🇳 检测到国内环境，使用 Gitee 源：$GITEE_URL"
  if ! curl "${CURL_OPTS[@]}" "$GITEE_URL" > "$DOWNLOAD_TMP"; then
    echo "❌ Gitee 源下载失败"
    exit 1
  fi
fi

# 校验下载内容：非空且首行是 bash 脚本，防止空文件或错误页面被执行
DOWNLOAD_FIRST_LINE=$(head -n 1 "$DOWNLOAD_TMP")
case "$DOWNLOAD_FIRST_LINE" in
  '#!'*bash*) ;;
  *)
    echo "❌ 下载内容不是有效的 bash 脚本，已中止"
    exit 1
    ;;
esac

# 配置了 UPDATE_SHA256 时校验远程脚本哈希
if [ -n "${UPDATE_SHA256:-}" ]; then
  DOWNLOAD_SHA256=$(sha256sum "$DOWNLOAD_TMP" | cut -d' ' -f1)
  if [ "$DOWNLOAD_SHA256" != "$UPDATE_SHA256" ]; then
    echo "❌ 远程脚本 SHA256 校验失败（期望 ${UPDATE_SHA256}，实际 ${DOWNLOAD_SHA256}），已中止"
    exit 1
  fi
fi

# 直接执行下载好的临时脚本
if ! bash "$DOWNLOAD_TMP" "$@" 200>&-; then
  echo "❌ 更新脚本执行失败"
  exit 1
fi

EOF
  } > "$RUNNER_TMP"

  install -m 0755 "$RUNNER_TMP" "$RUNNER" 200>&-
  rm -f "$RUNNER_TMP"
  RUNNER_TMP=""

  log "✅ 已生成 cron 脚本: $RUNNER"
}

if [ ! -f "$ACME_INS" ]; then
  log "🚀 开始安装 acme.sh ..."

  check_network_env

  CURL_INSTALL_OPTS=(--fail --silent --show-error --location --connect-timeout 6 --max-time 30 --retry 2)
  INSTALL_TMP=$(mktemp)
  GIT_TMP=$(mktemp -d)

  install_ok=0

  if [[ "$IsGlobal" == "1" ]]; then
      log "✅ 尝试从 GitHub 下载官方安装脚本..."
      if curl "${CURL_INSTALL_OPTS[@]}" "https://raw.githubusercontent.com/acmesh-official/acme.sh/master/acme.sh" > "$INSTALL_TMP"; then
          if sh "$INSTALL_TMP" --install-online -m "$ACME_EMAIL"; then
              install_ok=1
          fi
      fi
  fi

  if [ "$install_ok" -eq 0 ] && command -v git >/dev/null 2>&1; then
      log "⚠️ 尝试官方推荐国内 Git 方案..."
      if git clone --depth 1 https://gitee.com/neilpang/acme.sh.git "$GIT_TMP/acme.sh"; then
          if (cd "$GIT_TMP/acme.sh" && ./acme.sh --install -m "$ACME_EMAIL"); then
              install_ok=1
          fi
      fi
  fi

  if [ "$install_ok" -eq 0 ]; then
      log "⚠️ 尝试 Gitee Curl 落地文件方案..."
      if curl "${CURL_INSTALL_OPTS[@]}" "https://gitee.com/neilpang/acme.sh/raw/master/acme.sh" > "$INSTALL_TMP"; then
          if sh "$INSTALL_TMP" --install-online -m "$ACME_EMAIL"; then
              install_ok=1
          fi
      fi
  fi

  # 最终校验（默认 CA 在下方统一设置）
  if [ -f "$ACME_INS" ]; then
      log "✅ acme.sh 安装成功"
  else
      log "❌ acme.sh 安装失败，请检查网络环境"
      exit 1
  fi
fi

# 使用letsencrypt为默认服务 zerossl的网络有时候不通
# ${ACME_INS} --register-account -m m@renkx.com --server zerossl && ${ACME_INS} --set-default-ca --server zerossl
if ! "$ACME_INS" --set-default-ca --server letsencrypt 200>&-; then
  log "⚠️ 设置默认 CA 为 letsencrypt 失败，继续使用当前配置"
fi
disable_acme_builtin_cron

generate_acme
set_cronjob
gen_install_cert