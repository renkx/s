#!/bin/bash
# 用法: bash cf_ddns.sh API令牌 一级域名 完整记录名 [TTL] [IPv4] [IPv6]
# 环境变量模式: 设置 CF_DDNS_TOKEN、CF_DDNS_ZONE 和 CF_DDNS_RECORD 后可直接执行 bash cf_ddns.sh
# 示例: bash cf_ddns.sh cf-api-token example.com www.example.com 120 203.0.113.8 2001:db8::8
# 可选 CF_DDNS_PROXY: HTTP 代理地址（如 http://127.0.0.1:10801）。国内服务器直连
#   api.cloudflare.com 可能不通，设置后先短超时直连探测、失败自动改走代理请求 Cloudflare API。
#   获取公网 IP 的探测服务刻意不走代理（否则取到的是代理出口 IP，会写错 DNS 记录）。
#   代理也不可达时本轮正常报错，由调用方重试。
#
# 只读查询（CF_DDNS_ACTION，默认 update）：Cloudflare 的查询逻辑只在本脚本实现一份，
#   调用方不必各自再写 curl + Zone ID 换取 + 代理降级。
#   update  获取公网 IP 并按需更新 A/AAAA（历史行为，需 curl、jq、flock）。
#   query   只读，输出记录当前值：CF_DDNS_QUERY status=ok type=A content=1.2.3.4 proxied=false ttl=120 id=xxx
#           可用 CF_DDNS_QUERY_TYPE 指定 A 或 AAAA（默认 A）。
#   zone    只读，输出 Zone ID：CF_DDNS_ZONE_ID status=ok id=xxx
#   只读动作不获取公网 IP、不加写锁、不写运行日志也不创建 logrotate 配置，
#   因此与正在进行的更新互不阻塞，也不会因高频查询攒出无限增长的日志。
#   注意：旧版本脚本不认识 CF_DDNS_ACTION，设置后会被忽略并照常执行 update（会改解析）。
#   调用方必须校验输出里出现的是 CF_DDNS_QUERY / CF_DDNS_ZONE_ID 结果行，
#   看到 CF_DDNS_RESULT 就说明拿到的是不支持只读查询的旧脚本，应直接按失败处理。
# 依赖 curl、jq 和 flock（只读动作 query/zone 只需 curl、jq）。
#
# 行为说明：
#   - proxied（橙色云）记录强制 TTL=1：Cloudflare API 约束，proxied=true 时 TTL 非 1 会被
#     400（错误码 1025）拒绝；CF_DDNS_TTL 只对非 proxied 记录生效。
#   - IPv6 与 IPv4 同样要求公网地址：::、::1、fe80::/10、fc00::/7、ff00::/8 一律拒绝。
#   - 比对范围是 content + TTL：IP 相同但 TTL 与配置不一致时也会更新（proxied 记录按
#     强制后的 TTL=1 比对，不会造成每轮重复更新）。
#   - 记录名/域名进入日志与状态文件名时会净化（* 等字符替换为 _），避免通配符记录
#     把 logrotate 配置首行变成 glob、连带接管其它记录的日志。

PATH="/bin:/sbin:/usr/bin:/usr/sbin:/usr/local/bin:/usr/local/sbin:$HOME/bin"
export PATH
export LC_ALL=C
set -o pipefail

# --- 环境配置文件加载 ---
# Supervisor 可以直接远程执行脚本，并通过 CF_DDNS_ENV 指向每台服务器的独立配置。
CF_DDNS_ENV="${CF_DDNS_ENV:-}"
if [ -n "$CF_DDNS_ENV" ]; then
    if [ ! -r "$CF_DDNS_ENV" ]; then
        echo "错误: 找不到可读配置文件 $CF_DDNS_ENV" >&2
        exit 1
    fi
    set -a
    # shellcheck disable=SC1090
    . "$CF_DDNS_ENV"
    set +a
fi

# --- 基础配置与位置参数 ---
auth_key="${CF_DDNS_TOKEN:-${1:-}}"       # API Token：优先读取 CF_DDNS_TOKEN 环境变量，其次读取第 1 位参数。
zone_name="${CF_DDNS_ZONE:-${2:-}}"      # Zone 名称：优先读取环境变量，其次读取第 2 位参数。
record_name="${CF_DDNS_RECORD:-${3:-}}"  # 完整记录名：优先读取环境变量，其次读取第 3 位参数。
ttl="${CF_DDNS_TTL:-${4:-120}}"          # TTL：优先读取环境变量，其次读取第 4 位参数。
manual_ip4="${CF_DDNS_IPV4:-${5:-}}"     # 可选手动 IPv4：优先读取环境变量，其次读取第 5 位参数。
manual_ip6="${CF_DDNS_IPV6:-${6:-}}"     # 可选手动 IPv6：优先读取环境变量，其次读取第 6 位参数；设为 none 时跳过 AAAA。
notify_command="${CF_DDNS_NOTIFY_COMMAND:-}" # 可选通知程序；收到“标题”和“内容”两个参数。
check_interval="${CF_DDNS_INTERVAL:-}"   # 持续模式下每轮检查间隔；未设置时执行一次后退出。
cf_proxy="${CF_DDNS_PROXY:-}"            # 可选 HTTP 代理；直连 api.cloudflare.com 失败时改走该代理。
cf_via_proxy=""                          # 每轮探测结果缓存：0=直连可达，1=需走代理，空=未探测。

# --- 动作分发 ---
# Cloudflare 的查询逻辑只在本脚本实现一份：调用方（DNS 主控、其它运维脚本、人工排障）
# 用 action=query / action=zone 取现成结果，不必各自再写一遍 curl + Zone ID 换取 + 代理降级。
#   update（默认）：获取公网 IP 并按需更新 A / AAAA 记录，行为与历史版本完全一致。
#   query ：只读，输出记录当前值（CF_DDNS_QUERY 结果行），不取公网 IP、不加写锁。
#   zone  ：只读，输出 Zone ID（CF_DDNS_ZONE_ID 结果行）。注意仍与其它动作一样要通过
#           顶层参数校验，即 CF_DDNS_TOKEN、CF_DDNS_ZONE、CF_DDNS_RECORD 都得给
#           （记录名只用于日志与状态文件名，zone 查询本身不使用它）。
action="${CF_DDNS_ACTION:-update}"
read_only=0
case "$action" in
    update) ;;
    query|zone) read_only=1 ;;
    *)
        printf '错误: CF_DDNS_ACTION 只能是 update、query 或 zone，当前为 %s。\n' "$action" >&2
        exit 1
        ;;
esac

LOG="/var/log/cf_ddns_$(printf '%s' "$record_name" | tr -c 'a-zA-Z0-9._-' '_').log" # 运行日志路径（记录名净化，防 * 变成 logrotate glob）。
LOGROTATE_CONF="/etc/logrotate.d/cf_ddns_$(printf '%s' "$record_name" | tr -c 'a-zA-Z0-9._-' '_')" # 日志轮转配置路径（同样净化）。
state_dir="${TMPDIR:-/tmp}" # 状态文件目录；文件名包含 UID，避免多用户共享 /tmp 时冲突。
state_dir=${state_dir%/}
state_key="cf_ddns_$(id -u)_${zone_name}_${record_name}"
id_file="${state_dir}/${state_key}.ids" # 可手动查看的 Zone ID 缓存。
lock_file="${state_dir}/${state_key}.lock" # 并发锁文件。

if [ -z "${CF_DDNS_TOKEN:-}" ]; then
    if [ "$#" -lt 3 ] || [ "$#" -gt 6 ]; then
        printf '用法: bash %s API令牌 一级域名 完整记录名 [TTL] [IPv4] [IPv6]\n' "$0" >&2
        exit 1
    fi
else
    if [ -z "$zone_name" ] || [ -z "$record_name" ]; then
        printf '环境变量模式需要 CF_DDNS_ZONE 和 CF_DDNS_RECORD。\n' >&2
        exit 1
    fi
fi

# --- 参数校验 ---
if [ -z "$auth_key" ] || [ -z "$zone_name" ] || [ -z "$record_name" ]; then
    echo "错误: API Token、一级域名和完整记录名不能为空。" >&2
    exit 1
fi
if [[ ! "$zone_name" =~ ^[a-zA-Z0-9*-]+(\.[a-zA-Z0-9*-]+)+$ ]] ||
   [[ ! "$record_name" =~ ^[a-zA-Z0-9*-]+(\.[a-zA-Z0-9*-]+)+$ ]]; then
    echo "错误: 域名格式不正确。" >&2
    exit 1
fi
if [[ ! "$ttl" =~ ^[0-9]+$ ]] || (( 10#$ttl < 1 || 10#$ttl > 86400 )); then
    echo "错误: TTL 必须是 1 到 86400 之间的整数。" >&2
    exit 1
fi
ttl=$((10#$ttl))

if [ -n "$check_interval" ]; then
    if [[ ! "$check_interval" =~ ^[0-9]+$ ]] || (( 10#$check_interval < 1)); then
        echo "错误: CF_DDNS_INTERVAL 必须是大于 0 的整数。" >&2
        exit 1
    fi
    check_interval=$((10#$check_interval))
fi

# 只读查询用不到 flock（它只服务于写路径的互斥）：某些精简环境只有 curl+jq，
# 若仍强制要求 flock，这套查询接口就白白用不了。
required_deps=(curl jq)
[ "$read_only" -eq 0 ] && required_deps+=(flock)
for dependency in "${required_deps[@]}"; do
    if ! command -v "$dependency" >/dev/null 2>&1; then
        echo "错误: 缺少依赖 ${dependency}，请先安装。" >&2
        exit 1
    fi
done

# --- 日志与动态 Logrotate 配置 ---
ensure_logrotate_config() {
    if [ -d "/etc/logrotate.d" ] && [ ! -e "$LOGROTATE_CONF" ]; then
        if [ -w "/etc/logrotate.d" ] || [ "$(id -u)" = "0" ]; then
            # 先写临时文件再 mv 原子替换，避免中断留下半截配置导致 logrotate 解析报错
            local lr_tmp
            lr_tmp=$(mktemp "/etc/logrotate.d/.cf_ddns.XXXXXX") || {
                echo "警告: 无法创建 Logrotate 临时配置。" >&2
                return 0
            }
            if cat > "$lr_tmp" <<EOF
$LOG {
    size 10M
    rotate 3
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
}
EOF
            then
                chmod 0644 "$lr_tmp"
                mv -f "$lr_tmp" "$LOGROTATE_CONF" || echo "警告: 无法安装 Logrotate 配置 ${LOGROTATE_CONF}。" >&2
            else
                echo "警告: 无法创建 Logrotate 配置 ${LOGROTATE_CONF}。" >&2
                rm -f "$lr_tmp"
            fi
        fi
    fi
}
# 只读动作不写日志文件，也就不需要创建 logrotate 配置，避免查询顺带改 /etc。
if [ "$read_only" -eq 0 ]; then
    ensure_logrotate_config
fi

# --- 日志函数 ---
log() {
    local ts msg
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    msg="[$ts] - $1" # msg：带时间戳的日志内容。
    echo "$msg"
    # 只读查询不落运行日志：主控每轮判定都会查询，若照常写文件却不建 logrotate
    # 配置（见上文只读分支），该日志会无限增长直到占满磁盘。查询结果本身走
    # stdout 的 CF_DDNS_* 结果行，无需日志文件留痕。
    if [ "$read_only" -eq 1 ]; then
        return 0
    fi
    if [ -w "$(dirname "$LOG")" ] 2>/dev/null || [ "$(id -u)" = "0" ]; then
        echo "$msg" >> "$LOG" 2>/dev/null || echo "警告: 无法写入日志 ${LOG}。" >&2
    else
        echo "警告: 无法写入日志 ${LOG}，当前仅输出到终端。" >&2
    fi
}

# 通过环境变量配置通知程序，例如 CF_DDNS_NOTIFY_COMMAND=/usr/local/bin/ddns-notify。
# 通知失败不改变 DDNS 的最终更新状态。
notify() {
    if [ -n "$notify_command" ]; then
        if [ -x "$notify_command" ]; then
            "$notify_command" "$1" "$2" 9>&- >/dev/null 2>&1 || true
        else
            echo "警告: 通知程序不可执行或不存在: $notify_command" >&2
        fi
    fi
}

# 同一类故障只通知一次；全部恢复正常后发送一次恢复通知。
active_failures="" # active_failures：当前已通知过的故障类型，空格分隔。
report_failure() {
    local key=$1 title=$2 body=$3
    if [[ " $active_failures " != *" $key "* ]]; then
        active_failures="$active_failures $key"
        notify "$title" "$body"
    fi
}

report_success() {
    if [ -n "$active_failures" ]; then
        active_failures=""
        notify "Cloudflare DDNS 已恢复" "域名: ${record_name}；DDNS 更新已恢复正常"
    fi
}

# 记录“IP 未改变”的日志，避免每轮重复输出；IP 变化或更新后会清除该记录。
declare -A unchanged_logged=()
declare -A record_outcome=() # 每条记录的结果：updated、unchanged、failed 或 skipped。
record_changed=0             # 本轮是否实际修改过任一记录。

# 输出一行机器可读的结果供远程调用方解析，并以同样的退出码返回。
# 退出码：0 成功（已更新或已是目标 IP）；1 配置错误；2 手动 IP 无效；3 无法获取 IP；
# 4 Zone 查询失败；5 记录更新失败；6 同一记录的任务正在运行。
emit_result() {
    local code=$1 status
    if [ "$code" -ne 0 ]; then
        status=failed
    elif [ "$record_changed" -eq 1 ]; then
        status=updated
    else
        status=unchanged
    fi
    printf 'CF_DDNS_RESULT status=%s code=%s A=%s AAAA=%s\n' \
        "$status" "$code" "${record_outcome[A]:-skipped}" "${record_outcome[AAAA]:-skipped}"
    return "$code"
}

# --- 并发锁 ---
# 使用 flock 防止同一记录并发运行；锁文件不能是符号链接。
# 只读动作（query/zone）不修改任何记录，不参与互斥：主控每轮判定承接实例都要查询，
# 若与更新流程抢同一把锁，切换进行中就会拿到 exit 6、这一轮判定直接失败。
if [ "$read_only" -eq 0 ]; then
    if [ -L "$lock_file" ]; then
        echo "错误: 锁文件 ${lock_file} 是符号链接，已拒绝使用。" >&2
        exit 1
    fi
    if ! (umask 077; : >> "$lock_file") || ! exec 9>>"$lock_file"; then
        echo "错误: 无法打开锁文件 ${lock_file}。" >&2
        exit 1
    fi
    if ! flock -n 9; then
        echo "错误: 同一记录的 Cloudflare DDNS 任务正在运行。" >&2
        emit_result 6
        exit 6
    fi
fi

# --- IP 校验 ---
valid_ipv4() {
    local address=$1 part # address：待校验地址；part：单个 IPv4 字段。
    local -a parts
    [[ "$address" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    IFS=. read -r -a parts <<< "$address"
    for part in "${parts[@]}"; do
        [[ ${#part} -eq 1 || ${part:0:1} != 0 ]] || return 1
        (( 10#$part <= 255 )) || return 1
    done
}

valid_ipv6() {
    local address=$1 head tail part
    local -a groups=() head_groups=() tail_groups=()
    [[ "$address" =~ ^[0-9A-Fa-f:]+$ ]] || return 1
    [[ "$address" != *:::* ]] || return 1
    [[ ! "$address" =~ ^:[^:] ]] || return 1
    [[ ! "$address" =~ [^:]:$ ]] || return 1
    if [[ "$address" == *::* ]]; then
        head=${address%%::*}
        tail=${address#*::}
        [[ "$tail" != *::* ]] || return 1
        [ -n "$head" ] && IFS=: read -r -a head_groups <<< "$head"
        [ -n "$tail" ] && IFS=: read -r -a tail_groups <<< "$tail"
        (( ${#head_groups[@]} + ${#tail_groups[@]} <= 7 )) || return 1
        groups=("${head_groups[@]}" "${tail_groups[@]}")
    else
        IFS=: read -r -a groups <<< "$address"
        (( ${#groups[@]} == 8 )) || return 1
    fi
    for part in "${groups[@]}"; do
        [[ "$part" =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
    done
}

# 公网 IPv4 校验：拒绝私网、回环、链路本地、CGNAT、组播和保留地址。
is_public_ipv4() {
    local a b c d
    valid_ipv4 "$1" || return 1
    IFS=. read -r a b c d <<< "$1"
    (( a == 0 || a == 10 || a == 127 || a >= 224 )) && return 1
    (( a == 169 && b == 254 )) && return 1
    (( a == 172 && b >= 16 && b <= 31 )) && return 1
    (( a == 192 && b == 168 )) && return 1
    (( a == 100 && b >= 64 && b <= 127 )) && return 1
    return 0
}

# 公网 IPv6 校验：拒绝未指定(::)、回环(::1)、链路本地(fe80::/10)、唯一本地(fc00::/7)、
# 组播(ff00::/8)、过渡保留(::/96 兼容地址)等非公网地址，与 is_public_ipv4 语义对齐。
# 仅接受完整 8 组写法或含 :: 压缩的写法；先归一化再判断前缀。
is_public_ipv6() {
    local address=$1 head tail
    local -a head_groups=() tail_groups=() groups=()
    valid_ipv6 "$address" || return 1
    # 归一化为 8 组小写四位十六进制
    if [[ "$address" == *::* ]]; then
        head=${address%%::*}
        tail=${address#*::}
        [ -n "$head" ] && IFS=: read -r -a head_groups <<< "$head"
        [ -n "$tail" ] && IFS=: read -r -a tail_groups <<< "$tail"
        groups=("${head_groups[@]+"${head_groups[@]}"}")
        while (( ${#groups[@]} + ${#tail_groups[@]} < 8 )); do groups+=(0); done
        groups+=("${tail_groups[@]+"${tail_groups[@]}"}")
    else
        IFS=: read -r -a groups <<< "$address"
    fi
    (( ${#groups[@]} == 8 )) || return 1
    local -a g8=()
    local part
    for part in "${groups[@]}"; do
        # printf 不认 16# 前缀，必须先用算术展开转成十进制再格式化
        printf -v part '%04x' "$((16#${part}))"
        g8+=("$part")
    done
    # :: / ::x.x.x.x 等 ::/96 前缀（含 :: 与 ::ffff: 兼容地址）
    [[ "${g8[0]}${g8[1]}${g8[2]}${g8[3]}${g8[4]}" == "00000000000000000000" ]] && return 1
    # 回环 ::1
    [[ "${g8[0]}" == 0000 && "${g8[7]}" == 0001 && "${g8[1]}${g8[2]}${g8[3]}${g8[4]}${g8[5]}${g8[6]}" == "000000000000000000000000" ]] && return 1
    # 链路本地 fe80::/10
    (( (16#${g8[0]} & 0xffc0) == 0xfe80 )) && return 1
    # 唯一本地 fc00::/7
    (( (16#${g8[0]} & 0xfe00) == 0xfc00 )) && return 1
    # 组播 ff00::/8（ff02::1 等也要拒绝，按高 8 位判断）
    (( (16#${g8[0]} & 0xff00) == 0xff00 )) && return 1
    # 未指定/环回之外的全零与文档前缀无需处理；剩余视为可路由公网
    return 0
}

# --- URL 参数编码 ---
# 对查询参数中的域名进行百分号编码，避免参数字符影响请求。
url_encode() {
    local input=$1 out="" c i
    for ((i=0; i<${#input}; i++)); do
        c=${input:i:1}
        case "$c" in
            [a-zA-Z0-9.~_-]) out+="$c" ;;
            *) printf -v c '%%%02X' "'$c"; out+="$c" ;;
        esac
    done
    printf '%s' "$out"
}

# --- 公网地址获取 ---
get_ipv4() {
    local url candidate # url：IPv4 源地址；candidate：候选公网 IP。
    for url in https://ipv4.icanhazip.com https://ip.sb https://ident.me; do
        if candidate=$(curl -fsS4 -m 5 --connect-timeout 2 --retry 2 --retry-delay 1 "$url" 2>/dev/null) &&
           is_public_ipv4 "$candidate"; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

get_ipv6() {
    local url candidate
    for url in https://ipv6.icanhazip.com https://ip.sb https://ident.me; do
        if candidate=$(curl -fsS6 -m 5 --connect-timeout 2 --retry 2 --retry-delay 1 "$url" 2>/dev/null) &&
           is_public_ipv6 "$candidate"; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

# --- Cloudflare API 请求 ---
# 用法: cf_request 方法 URL [JSON数据] 响应正文变量名 HTTP状态码变量名。
# 通过 printf -v 写回调用方变量，不依赖全局 response/http_status。

# 每轮首次调用时探测直连是否可达（短超时，避免整体耗时翻倍）：
# 直连失败且配置了 CF_DDNS_PROXY 时，本轮后续请求全部改走代理；结果缓存在 cf_via_proxy。
# 探测的是 TCP+TLS 建连（任意 HTTP 响应都算可达），不发送凭据。
cf_detect_route() {
    [ -n "$cf_via_proxy" ] && return 0
    if [ -z "$cf_proxy" ]; then
        cf_via_proxy=0
        return 0
    fi
    if curl -s -o /dev/null -m 4 --connect-timeout 2 https://api.cloudflare.com/client/v4 2>/dev/null; then
        cf_via_proxy=0
    else
        cf_via_proxy=1
        log "提示: 直连 api.cloudflare.com 失败，本轮 Cloudflare 请求改走代理 ${cf_proxy}。"
    fi
}

cf_request() {
    local method=$1 url=$2 data=$3 body_var=$4 status_var=$5
    local output code
    local -a curl_args=(-sS -m 20 --connect-timeout 5 --retry 2 --retry-delay 1 -w '\n%{http_code}' -X "$method" -H "Authorization: Bearer ${auth_key}" -H "Content-Type: application/json")
    [ -n "$data" ] && curl_args+=(--data "$data")
    cf_detect_route
    (( cf_via_proxy )) && curl_args+=(-x "$cf_proxy")
    if ! output=$(curl "${curl_args[@]}" "$url"); then
        printf -v "$body_var" '%s' ""
        printf -v "$status_var" '%s' "000"
        return 1
    fi
    code=${output##*$'\n'}
    printf -v "$body_var" '%s' "${output%$'\n'*}"
    printf -v "$status_var" '%s' "$code"
    [[ "$code" =~ ^2[0-9][0-9]$ ]]
}

# --- 获取 Zone ID ---
# 优先复用缓存中的 Zone ID，缓存缺失或格式不对时才查询 Cloudflare。
# 网络失败不会删除缓存；记录查询返回 4xx 时由 update_record 删除缓存。
resolve_zone_id() {
    local body zone_code
    zone_identifier=""
    if [ -f "$id_file" ] && [ ! -L "$id_file" ]; then
        zone_identifier=$(head -n 1 "$id_file" 2>/dev/null)
    fi
    if [[ "$zone_identifier" =~ ^[0-9a-fA-F]{32}$ ]]; then
        return 0
    fi
    zone_identifier=""

    if ! cf_request GET "https://api.cloudflare.com/client/v4/zones?name=$(url_encode "$zone_name")" "" body zone_code; then
        log "错误: Cloudflare Zone 查询失败，HTTP ${zone_code}，响应: $body"
        return 1
    fi
    zone_identifier=$(printf '%s' "$body" | jq -r --arg name "$zone_name" '
        select(.success == true) | [.result[]? | select((.name | ascii_downcase) == ($name | ascii_downcase))]
        | select(length == 1) | .[0].id // empty') || zone_identifier=""
    if [ -z "$zone_identifier" ]; then
        log "错误: 无法取得唯一匹配的 Zone ID，请检查 API Token 和一级域名。"
        return 1
    fi

    if [ -L "$id_file" ]; then
        log "警告: Zone ID 缓存 ${id_file} 是符号链接，已跳过写入。"
    elif ! (umask 077; printf '%s\n' "$zone_identifier" > "$id_file"); then
        log "警告: 无法写入 Zone ID 缓存 ${id_file}。"
    fi
    return 0
}

# --- 只读查询（供 DNS 主控及其它脚本复用）---
# 输出一行 key=value 形式的机器可读结果，字段值均为 IP / 十六进制 ID / 布尔，不含空格，
# 因此无需引号；调用方按行首前缀取值即可，不必解析其余输出。
# 注意：这里只保证不修改 Cloudflare 记录；resolve_zone_id 命中不到缓存时仍会写本地
# id_file（Zone ID 缓存），这是既有行为，与 update 路径共用。

# 查询某条记录的当前值：CF_DDNS_QUERY status=ok type=A content=1.2.3.4 proxied=false id=xxx
# 退出码：0 命中；4 Zone 查询失败；5 记录查询失败或记录不存在。
query_record() {
    local record_type=${1:-A}
    local record_url record_body record_code record_line record_identifier content proxied

    if ! resolve_zone_id; then
        printf 'CF_DDNS_QUERY status=failed reason=zone\n'
        return 4
    fi
    record_url="https://api.cloudflare.com/client/v4/zones/${zone_identifier}/dns_records"
    if ! cf_request GET "${record_url}?name=$(url_encode "$record_name")&type=$(url_encode "$record_type")" "" record_body record_code; then
        log "[query] 错误: 查询记录失败，HTTP ${record_code}，响应: $record_body"
        # 与 update_record 一致：仅 403/404 说明 Zone ID 或 Token 权限失效才删缓存。
        # 429 是限流、400 是请求问题，删缓存后重查 Zone 只会多打一次 API 加剧限流。
        case "$record_code" in
            403|404) rm -f "$id_file" ;;
        esac
        printf 'CF_DDNS_QUERY status=failed reason=http code=%s\n' "$record_code"
        return 5
    fi
    record_line=$(printf '%s' "$record_body" | jq -r \
        --arg name "$record_name" --arg type "$record_type" '
        select(.success == true) | [.result[]? | select((.name | ascii_downcase) == ($name | ascii_downcase) and .type == $type)]
        | select(length == 1) | .[0] | [.id, .content, ((.proxied // false) | tostring), ((.ttl // "") | tostring)] | @tsv') || record_line=""
    if [ -z "$record_line" ]; then
        log "[query] 找不到唯一匹配的 ${record_type} 记录: ${record_name}"
        printf 'CF_DDNS_QUERY status=failed reason=no_record\n'
        return 5
    fi
    IFS=$'\t' read -r record_identifier content proxied record_ttl <<< "$record_line"
    printf 'CF_DDNS_QUERY status=ok type=%s content=%s proxied=%s ttl=%s id=%s\n' \
        "$record_type" "${content:-}" "${proxied:-false}" "${record_ttl:-}" "${record_identifier:-}"
    return 0
}

# 只换取 Zone ID：CF_DDNS_ZONE_ID status=ok id=xxx
query_zone_id() {
    if resolve_zone_id; then
        printf 'CF_DDNS_ZONE_ID status=ok id=%s\n' "$zone_identifier"
        return 0
    fi
    printf 'CF_DDNS_ZONE_ID status=failed\n'
    return 4
}

# --- 更新单条 A 或 AAAA 记录 ---
update_record() {
    local record_type=$1 # record_type：A 或 AAAA。
    local current_ip=$2  # current_ip：本次准备写入的公网地址。
    local record_url record_body record_code record_line record_identifier current_cloud_ip proxied_status current_cloud_ttl
    local update_data update_body update_code

    [ -n "$current_ip" ] || return 0

    record_url="https://api.cloudflare.com/client/v4/zones/${zone_identifier}/dns_records"
    if ! cf_request GET "${record_url}?name=$(url_encode "$record_name")&type=$(url_encode "$record_type")" "" record_body record_code; then
        log "[$record_type] 错误: 查询记录失败，HTTP ${record_code}，响应: $record_body"
        # 仅 403/404 才说明缓存的 Zone ID 或 Token 权限有问题需要删缓存重查；
        # 429(限流)/400(请求问题) 删缓存无意义，重查 Zone 反而多打 API 加剧限流。
        case "$record_code" in
            403|404) rm -f "$id_file" ;;
        esac
        return 1
    fi

    record_line=$(printf '%s' "$record_body" | jq -r \
        --arg name "$record_name" --arg type "$record_type" '
        select(.success == true) | [.result[]? | select((.name | ascii_downcase) == ($name | ascii_downcase) and .type == $type)]
        | select(length == 1) | .[0] | [.id, .content, ((.proxied // false) | tostring), ((.ttl // "") | tostring)] | @tsv') || record_line=""
    if [ -z "$record_line" ]; then
        log "[$record_type] 错误: 找不到唯一匹配的 ${record_name} 记录，响应: $record_body"
        return 1
    fi
    IFS=$'\t' read -r record_identifier current_cloud_ip proxied_status current_cloud_ttl <<< "$record_line"
    if [ -z "$record_identifier" ]; then
        log "[$record_type] 错误: 匹配记录没有有效 ID。"
        return 1
    fi

    # Cloudflare 硬约束: proxied=true 的记录 TTL 必须为 1，否则 PUT 返回 400(错误码 1025)。
    # 因此橙色云记录强制 TTL=1，配置的 ttl 只对灰云记录生效。
    local effective_ttl=$ttl
    if [ "$proxied_status" = "true" ]; then
        effective_ttl=1
    fi

    # 比对 content + TTL：任一不同就更新，让 CF_DDNS_TTL 的变更能落到线上；
    # proxied 记录按强制后的 1 比对，不会因此每轮重复更新
    if [ "$current_ip" = "$current_cloud_ip" ] && [ "$effective_ttl" = "${current_cloud_ttl:-}" ]; then
        if [ "${unchanged_logged[$record_type]:-}" != "$current_ip" ]; then
            log "[$record_type] IP 未改变 (Cloud: $current_cloud_ip, TTL: $current_cloud_ttl)，跳过更新。"
            unchanged_logged[$record_type]=$current_ip
        fi
        record_outcome[$record_type]=unchanged
        return 0
    fi

    update_data=$(jq -nc --arg type "$record_type" --arg name "$record_name" \
        --arg content "$current_ip" --argjson proxied "$proxied_status" --argjson ttl "$effective_ttl" \
        '{type: $type, name: $name, content: $content, ttl: $ttl, proxied: $proxied}') || {
        log "[$record_type] 错误: 无法生成更新请求。"
        return 1
    }

    if ! cf_request PUT "$record_url/$record_identifier" "$update_data" update_body update_code; then
        log "[$record_type] 错误: 更新失败，HTTP ${update_code}，响应: $update_body"
        return 1
    fi
    if ! printf '%s' "$update_body" | jq -e --arg id "$record_identifier" \
        '.success == true and (.result.id == $id)' >/dev/null 2>&1; then
        log "[$record_type] 错误: 更新响应无效，响应: $update_body"
        return 1
    fi

    unset "unchanged_logged[$record_type]"
    record_outcome[$record_type]=updated
    record_changed=1
    log "[$record_type] 更新成功: $current_cloud_ip -> $current_ip (Proxied: $proxied_status, TTL: ${current_cloud_ttl:-?} -> $effective_ttl)"
    return 0
}

# --- 单轮 DDNS 检查 ---
# 持续模式会周期性调用此函数；每轮都重新获取公网 IP 并判断是否需要更新。
run_once() {
    local ip4="" ip6="" input_error=0 exit_status=0
    record_outcome=()
    record_changed=0
    cf_via_proxy=""  # 每轮重新探测直连可达性，网络恢复后自动回到直连

    # 优先使用手动指定地址；手动地址无效时直接报错，不能静默当作成功。
    if [ -n "$manual_ip4" ]; then
        ip4=$manual_ip4
        if ! is_public_ipv4 "$ip4"; then
            log "错误: 手动指定的 IPv4 [$ip4] 无效或不是公网地址。"
            input_error=1
            ip4=""
        fi
    else
        ip4=$(get_ipv4) || ip4=""
        [ -n "$ip4" ] || log "警告: 未能获取到有效的公网 IPv4，将跳过 IPv4 更新。"
    fi

    if [ -n "$manual_ip6" ]; then
        ip6=$manual_ip6
        if [ "$ip6" = "none" ]; then
            ip6=""
        elif ! is_public_ipv6 "$ip6"; then
            log "错误: 手动指定的 IPv6 [$ip6] 无效或不是公网地址（拒绝 ::/::1/fe80::/fc00::/ff00:: 等）。"
            input_error=1
            ip6=""
        fi
    else
        ip6=$(get_ipv6) || ip6=""
        [ -n "$ip6" ] || log "警告: 未能获取到有效的公网 IPv6，将跳过 IPv6 更新。"
    fi

    if [ "$input_error" -eq 1 ]; then
        report_failure "input" "Cloudflare DDNS 手动 IP 无效" "记录: ${record_name}；手动指定的 IP 无效或不是公网地址"
        emit_result 2
        return 2
    fi

    if [ -z "$ip4" ] && [ -z "$ip6" ]; then
        log "错误: 未能获取到任何有效的 IPv4 或 IPv6 地址，退出执行。"
        report_failure "ip" "Cloudflare DDNS 获取 IP 失败" "域名: ${record_name}；未能获取有效的 IPv4 或 IPv6 地址"
        emit_result 3
        return 3
    fi

    if ! resolve_zone_id; then
        report_failure "zone" "Cloudflare DDNS 获取 Zone 失败" "域名: ${zone_name}；无法取得唯一匹配的 Zone ID"
        emit_result 4
        return 4
    fi

    # --- 依次更新 A 和 AAAA；任一失败都会保留非零退出码 ---
    update_record "A" "$ip4" || exit_status=1
    update_record "AAAA" "$ip6" || exit_status=1
    if [ "$exit_status" -ne 0 ]; then
        report_failure "update" "Cloudflare DDNS 更新失败" "记录: ${record_name}；A 或 AAAA 更新存在失败，请查看日志"
        emit_result 5
        return 5
    fi
    report_success
    emit_result 0
    return 0
}

# --- 只读动作在此分派，不进入更新流程（不取公网 IP、不加写锁）---
if [ "$read_only" -eq 1 ]; then
    case "$action" in
        zone) query_zone_id ;;
        query) query_record "${CF_DDNS_QUERY_TYPE:-A}" ;;
    esac
    exit $?
fi

# 未设置 CF_DDNS_INTERVAL 时保持原有的一次执行行为。
if [ -z "$check_interval" ]; then
    run_once
    exit $?
fi

# 设置 CF_DDNS_INTERVAL 后持续运行，单轮失败不会停止后续轮次。
log "Cloudflare DDNS 服务已启动，每 ${check_interval} 秒检查一次"
while true; do
    run_once || log "警告: 本轮 Cloudflare DDNS 更新失败，将在下一轮重试"
    # 9>&-: sleep 子进程不继承锁 fd，否则脚本被 kill 后残留的 sleep 会继续持锁，
    # 导致 supervisor 快速重启时撞上"任务正在运行"退出码 6
    sleep "$check_interval" 9>&-
done
