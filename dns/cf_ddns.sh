#!/bin/bash
# 用法: bash cf_ddns.sh API令牌 一级域名 完整记录名 [TTL] [IPv4] [IPv6]
# 环境变量模式: 设置 CF_DDNS_TOKEN、CF_DDNS_ZONE 和 CF_DDNS_RECORD 后可直接执行 bash cf_ddns.sh
# 示例: bash cf_ddns.sh cf-api-token example.com www.example.com 120 203.0.113.8 2001:db8::8
# 依赖 curl；推荐安装 jq 或 Python 3；并发锁可使用 flock 或 shlock。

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
manual_ip6="${CF_DDNS_IPV6:-${6:-}}"     # 可选手动 IPv6：优先读取环境变量，其次读取第 6 位参数。
notify_command="${CF_DDNS_NOTIFY_COMMAND:-}" # 可选通知程序；收到“标题”和“内容”两个参数。
check_interval="${CF_DDNS_INTERVAL:-}"   # 持续模式下每轮检查间隔；未设置时执行一次后退出。

LOG="/var/log/cf_ddns_${record_name}.log" # 运行日志路径。
LOGROTATE_CONF="/etc/logrotate.d/cf_ddns_${record_name}" # 日志轮转配置路径。
id_file="/tmp/cf_ddns_cloudflare_${record_name}.ids" # 可手动查看的 Zone ID 缓存。
lock_file="/tmp/cf_ddns_${record_name}.lock" # 并发锁文件。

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

for dependency in curl; do
    if ! command -v "$dependency" >/dev/null 2>&1; then
        echo "错误: 缺少依赖 ${dependency}，请先安装。" >&2
        exit 1
    fi
done

if command -v jq >/dev/null 2>&1; then
    json_parser=jq # json_parser：优先使用 jq 解析 JSON。
elif command -v python3 >/dev/null 2>&1; then
    json_parser=python3 # json_parser：jq 不可用时使用 Python 3。
else
    echo "错误: 解析 API 响应需要 jq 或 Python 3，请先安装。" >&2
    exit 1
fi

# --- 日志与动态 Logrotate 配置 ---
ensure_logrotate_config() {
    if [ -d "/etc/logrotate.d" ] && [ ! -e "$LOGROTATE_CONF" ]; then
        if [ -w "/etc/logrotate.d" ] || [ "$(id -u)" = "0" ]; then
            if ! cat > "$LOGROTATE_CONF" <<EOF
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
                echo "警告: 无法创建 Logrotate 配置 ${LOGROTATE_CONF}。" >&2
            fi
        fi
    fi
}
ensure_logrotate_config

# --- 日志函数 ---
log() {
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] - $1" # msg：带时间戳的日志内容。
    echo "$msg"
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
            "$notify_command" "$1" "$2" >/dev/null 2>&1 || true
        else
            echo "警告: 通知程序不可执行或不存在: $notify_command" >&2
        fi
    fi
}

# --- 并发锁 ---
# 优先使用 flock；flock 不可用时回退到 shlock，并清理正常退出时的锁文件。
if command -v flock >/dev/null 2>&1; then
    if ! (umask 077; : >> "$lock_file") || ! exec 9>>"$lock_file"; then
        echo "错误: 无法打开锁文件 ${lock_file}。" >&2
        exit 1
    fi
    if ! flock -n 9; then
        echo "错误: 同一记录的 Cloudflare DDNS 任务正在运行。" >&2
        exit 1
    fi
elif command -v shlock >/dev/null 2>&1; then
    if ! shlock -p "$$" -f "$lock_file"; then
        echo "错误: 同一记录的 Cloudflare DDNS 任务正在运行。" >&2
        exit 1
    fi
    trap 'rm -f "$lock_file"' EXIT
else
    echo "错误: 并发锁需要 flock 或 shlock，请先安装。" >&2
    exit 1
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
    local address=$1
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$address" <<'PY'
import ipaddress, sys
try:
    address = ipaddress.ip_address(sys.argv[1])
    raise SystemExit(0 if address.version == 6 else 1)
except ValueError:
    raise SystemExit(1)
PY
        return
    fi
    [[ "$address" =~ ^([0-9A-Fa-f]{0,4}:){2,7}[0-9A-Fa-f]{0,4}$ ]]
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
        if candidate=$(curl -fsS4 -m 5 --connect-timeout 2 --retry 2 --retry-delay 1 --retry-all-errors "$url" 2>/dev/null) &&
           valid_ipv4 "$candidate"; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

get_ipv6() {
    local url candidate
    for url in https://ipv6.icanhazip.com https://ip.sb https://ident.me; do
        if candidate=$(curl -fsS6 -m 5 --connect-timeout 2 --retry 2 --retry-delay 1 --retry-all-errors "$url" 2>/dev/null) &&
           valid_ipv6 "$candidate"; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

# --- 单轮 DDNS 检查 ---
# 持续模式会周期性调用此函数；每轮都重新获取公网 IP 并判断是否需要更新。
run_once() {
# 优先使用手动指定地址；未指定时获取并校验公网地址。
if [ -n "$manual_ip4" ]; then
    ip4=$manual_ip4
    if ! valid_ipv4 "$ip4"; then
        log "警告: 手动指定的 IPv4 [$ip4] 无效，将跳过 IPv4 更新。"
        ip4=""
    fi
else
    ip4=$(get_ipv4) || ip4=""
    [ -n "$ip4" ] || log "警告: 未能获取到有效的公网 IPv4，将跳过 IPv4 更新。"
fi

if [ -n "$manual_ip6" ]; then
    ip6=$manual_ip6
    if ! valid_ipv6 "$ip6"; then
        log "警告: 手动指定的 IPv6 [$ip6] 无效，将跳过 IPv6 更新。"
        ip6=""
    fi
else
    ip6=$(get_ipv6) || ip6=""
    [ -n "$ip6" ] || log "警告: 未能获取到有效的公网 IPv6，将跳过 IPv6 更新。"
fi

if [ -z "$ip4" ] && [ -z "$ip6" ]; then
    log "错误: 未能获取到任何有效的 IPv4 或 IPv6 地址，退出执行。"
    notify "Cloudflare DDNS 获取 IP 失败" "域名: ${record_name}；未能获取有效的 IPv4 或 IPv6 地址"
    return 1
fi

# --- Cloudflare API 请求 ---
api_get() {
    local url=$1 output status # url：请求地址；output/status：响应正文和 HTTP 状态码。
    if ! output=$(curl -sS --retry 2 --retry-delay 1 --retry-all-errors -m 15 \
        --connect-timeout 5 -w '\n%{http_code}' \
        -H "Authorization: Bearer $auth_key" \
        -H "Content-Type: application/json" \
        "$url"); then
        response=""
        http_status="000"
        return 1
    fi
    http_status=${output##*$'\n'}
    response=${output%$'\n'*}
    [[ "$http_status" =~ ^2[0-9][0-9]$ ]]
}

api_put() {
    local url=$1 data=$2 output status
    if ! output=$(curl -sS --retry 2 --retry-delay 1 --retry-all-errors -m 25 \
        --connect-timeout 5 -X PUT -w '\n%{http_code}' \
        -H "Authorization: Bearer $auth_key" \
        -H "Content-Type: application/json" \
        --data "$data" "$url"); then
        response=""
        http_status="000"
        return 1
    fi
    http_status=${output##*$'\n'}
    response=${output%$'\n'*}
    [[ "$http_status" =~ ^2[0-9][0-9]$ ]]
}

# --- 获取并校验 Zone ID ---
zone_identifier=""
if [ -f "$id_file" ]; then
    zone_identifier=$(head -n 1 "$id_file")
fi

zone_url="https://api.cloudflare.com/client/v4/zones"
if ! api_get "$zone_url?name=$(url_encode "$zone_name")"; then
    log "错误: Cloudflare Zone 查询失败，HTTP ${http_status}，响应: $response"
    zone_identifier=""
else
    if [ "$json_parser" = jq ]; then
        cached_zone_valid=$(printf '%s' "$response" | jq -e \
            --arg id "$zone_identifier" --arg name "$zone_name" \
            '.success == true and ((.result[]? | select(.id == $id and (.name | ascii_downcase) == ($name | ascii_downcase))) != null)' \
            >/dev/null 2>&1 && echo yes || echo no)
    else
        cached_zone_valid=$(printf '%s' "$response" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    zone_id, name = sys.argv[1:]
    valid = data.get("success") is True and any(
        z.get("id") == zone_id and z.get("name", "").lower() == name.lower()
        for z in data.get("result", [])
    )
    raise SystemExit(0 if valid else 1)
' "$zone_identifier" "$zone_name" >/dev/null 2>&1 && echo yes || echo no)
    fi

    if [ "$cached_zone_valid" != yes ]; then
        if [ "$json_parser" = jq ]; then
            zone_identifier=$(printf '%s' "$response" | jq -r \
                --arg name "$zone_name" \
                'select(.success == true) | [.result[]? | select((.name | ascii_downcase) == ($name | ascii_downcase))] | select(length == 1) | .[0].id // empty')
        else
            zone_identifier=$(printf '%s' "$response" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    name = sys.argv[1]
    zones = [z for z in data.get("result", []) if z.get("name", "").lower() == name.lower()]
    print(zones[0]["id"] if data.get("success") is True and len(zones) == 1 else "")
except Exception:
    print("")
' "$zone_name")
        fi
    fi
fi

if [ -z "$zone_identifier" ]; then
    rm -f "$id_file"
    log "错误: 无法取得唯一匹配的 Zone ID，请检查 API Token 和一级域名。"
    notify "Cloudflare DDNS 获取 Zone 失败" "域名: ${zone_name}；无法取得唯一匹配的 Zone ID"
    return 1
fi

if [ ! -f "$id_file" ] || [ "$(head -n 1 "$id_file" 2>/dev/null)" != "$zone_identifier" ]; then
    (umask 077; printf '%s\n' "$zone_identifier" > "$id_file") || log "警告: 无法写入 Zone ID 缓存 ${id_file}。"
fi
chmod 600 "$id_file" 2>/dev/null || log "警告: 无法将 Zone ID 缓存权限设为 600。"

# --- 更新单条 A 或 AAAA 记录 ---
update_record() {
    local record_type=$1 # record_type：A 或 AAAA。
    local current_ip=$2  # current_ip：本次准备写入的公网地址。
    local record_res record_identifier="" current_cloud_ip="" proxied_status="false"

    [ -n "$current_ip" ] || return 0

    record_url="https://api.cloudflare.com/client/v4/zones/$zone_identifier/dns_records"
    if ! api_get "${record_url}?name=$(url_encode "$record_name")&type=$(url_encode "$record_type")"; then
        log "[$record_type] 错误: 查询记录失败，HTTP ${http_status}，响应: $response"
        return 1
    fi

    if [ "$json_parser" = jq ]; then
        record_res=$(printf '%s' "$response" | jq -e \
            --arg name "$record_name" --arg type "$record_type" \
            'select(.success == true) | [.result[]? | select((.name | ascii_downcase) == ($name | ascii_downcase) and .type == $type)]')
        if [ "$?" -ne 0 ] || [ "$(printf '%s' "$record_res" | jq 'length')" -ne 1 ]; then
            log "[$record_type] 错误: 找不到唯一匹配的 $record_name 记录，响应: $response"
            return 1
        fi
        record_identifier=$(printf '%s' "$record_res" | jq -r '.[0].id // empty')
        current_cloud_ip=$(printf '%s' "$record_res" | jq -r '.[0].content // empty')
        proxied_status=$(printf '%s' "$record_res" | jq -r '.[0].proxied // false')
    else
        record_res=$(printf '%s' "$response" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    name, record_type = sys.argv[1:]
    records = [r for r in data.get("result", [])
               if r.get("name", "").lower() == name.lower() and r.get("type") == record_type]
    if data.get("success") is not True or len(records) != 1:
        raise SystemExit(1)
    record = records[0]
    print("\t".join([str(record.get("id", "")), str(record.get("content", "")),
                     "true" if record.get("proxied") is True else "false"]))
except Exception:
    raise SystemExit(1)
' "$record_name" "$record_type") || {
            log "[$record_type] 错误: 找不到唯一匹配的 $record_name 记录，响应: $response"
            return 1
        }
        IFS=$'\t' read -r record_identifier current_cloud_ip proxied_status <<< "$record_res"
    fi

    [ -n "$record_identifier" ] || {
        log "[$record_type] 错误: 匹配记录没有有效 ID。"
        return 1
    }

    if [ "$current_ip" = "$current_cloud_ip" ]; then
        log "[$record_type] IP 未改变 (Cloud: $current_cloud_ip)，跳过更新。"
        return 0
    fi

    update_data=$(jq -nc --arg type "$record_type" --arg name "$record_name" \
        --arg content "$current_ip" --argjson proxied "$proxied_status" \
        --argjson ttl "$ttl" \
        '{type:$type,name:$name,content:$content,ttl:$ttl,proxied:$proxied}' 2>/dev/null) ||
    update_data=$(python3 -c 'import json,sys; print(json.dumps({"type":sys.argv[1],"name":sys.argv[2],"content":sys.argv[3],"ttl":int(sys.argv[4]),"proxied":sys.argv[5]=="true"}))' \
        "$record_type" "$record_name" "$current_ip" "$ttl" "$proxied_status")

    if ! api_put "$record_url/$record_identifier" "$update_data"; then
        log "[$record_type] 错误: 更新失败，HTTP ${http_status}，响应: $response"
        return 1
    fi

    if [ "$json_parser" = jq ]; then
        printf '%s' "$response" | jq -e \
            --arg id "$record_identifier" \
            '.success == true and (.result.id == $id)' >/dev/null 2>&1 || {
            log "[$record_type] 错误: 更新响应无效，响应: $response"
            return 1
        }
    else
        printf '%s' "$response" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    raise SystemExit(0 if data.get("success") is True and data.get("result", {}).get("id") == sys.argv[1] else 1)
except Exception:
    raise SystemExit(1)
' "$record_identifier" || {
            log "[$record_type] 错误: 更新响应无效，响应: $response"
            return 1
        }
    fi

    log "[$record_type] 更新成功: $current_cloud_ip -> $current_ip (Proxied: $proxied_status)"
    return 0
}

# --- 依次更新 A 和 AAAA；任一失败都会保留非零退出码 ---
exit_status=0 # exit_status：最终退出状态；任意记录更新失败则置为 1。
update_record "A" "$ip4" || exit_status=1
update_record "AAAA" "$ip6" || exit_status=1
if [ "$exit_status" -ne 0 ]; then
    notify "Cloudflare DDNS 更新失败" "记录: ${record_name}；A 或 AAAA 更新存在失败，请查看日志"
fi
return "$exit_status"
}

# 未设置 CF_DDNS_INTERVAL 时保持原有的一次执行行为。
if [ -z "$check_interval" ]; then
    run_once
    exit $?
fi

# 设置 CF_DDNS_INTERVAL 后持续运行，单轮失败不会停止后续轮次。
log "Cloudflare DDNS 服务已启动，每 ${check_interval} 秒检查一次"
while true; do
    run_once || log "警告: 本轮 Cloudflare DDNS 更新失败，将在下一轮重试"
    sleep "$check_interval"
done
