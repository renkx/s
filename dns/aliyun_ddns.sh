#!/bin/bash
# 用法: bash aliyun_ddns.sh AccessKeyId AccessKeySecret 一级域名 主机记录 [TTL] [IPv4]
# 环境变量模式:
# ALIYUN_DDNS_ACCESS_KEY_ID、ALIYUN_DDNS_ACCESS_KEY_SECRET、
# ALIYUN_DDNS_DOMAIN、ALIYUN_DDNS_RR；可选 ALIYUN_DDNS_TTL、ALIYUN_DDNS_IPV4、
# ALIYUN_DDNS_INTERVAL、ALIYUN_DDNS_NOTIFY_COMMAND。
# 设置 ALIYUN_DDNS_ENV 后会读取独立环境文件，并支持 Supervisor 远程直跑。

PATH="/bin:/sbin:/usr/bin:/usr/sbin:/usr/local/bin:/usr/local/sbin:$HOME/bin"
export PATH
export LC_ALL=C
set -o pipefail

# --- 环境文件与基础配置 ---
ALIYUN_DDNS_ENV="${ALIYUN_DDNS_ENV:-}"
if [ -n "$ALIYUN_DDNS_ENV" ]; then
    if [ ! -r "$ALIYUN_DDNS_ENV" ]; then
        echo "错误: 找不到可读环境文件 $ALIYUN_DDNS_ENV" >&2
        exit 1
    fi
    set -a
    # shellcheck disable=SC1090
    . "$ALIYUN_DDNS_ENV"
    set +a
fi

var_aliyun_ddns_api_host="https://alidns.aliyuncs.com"
var_access_key_id="${ALIYUN_DDNS_ACCESS_KEY_ID:-${1:-}}"
var_access_key_secret="${ALIYUN_DDNS_ACCESS_KEY_SECRET:-${2:-}}"
var_first_level_domain="${ALIYUN_DDNS_DOMAIN:-${3:-}}"
var_second_level_domain="${ALIYUN_DDNS_RR:-${4:-}}"
var_domain_ttl="${ALIYUN_DDNS_TTL:-${5:-600}}"
manual_ip="${ALIYUN_DDNS_IPV4:-${6:-}}"
check_interval="${ALIYUN_DDNS_INTERVAL:-}"
notify_command="${ALIYUN_DDNS_NOTIFY_COMMAND:-}"
var_domain_record_type="A"
var_domain_line="default"

if [ -z "${ALIYUN_DDNS_ACCESS_KEY_ID:-}" ]; then
    if [ "$#" -lt 4 ] || [ "$#" -gt 6 ]; then
        echo "用法: bash $0 AccessKeyId AccessKeySecret 一级域名 主机记录 [TTL] [IPv4]" >&2
        exit 1
    fi
elif [ -z "$var_first_level_domain" ] || [ -z "$var_second_level_domain" ]; then
    echo "错误: 环境变量模式需要 ALIYUN_DDNS_DOMAIN 和 ALIYUN_DDNS_RR。" >&2
    exit 1
fi

# --- 参数校验 ---
if [ -z "$var_access_key_id" ] || [ -z "$var_access_key_secret" ] ||
   [ -z "$var_first_level_domain" ] || [ -z "$var_second_level_domain" ]; then
    echo "错误: AccessKey、一级域名和主机记录不能为空。" >&2
    exit 1
fi
if [[ ! "$var_first_level_domain" =~ ^[a-zA-Z0-9*-]+(\.[a-zA-Z0-9*-]+)+$ ]] ||
   { [ "$var_second_level_domain" != "@" ] &&
     [[ ! "$var_second_level_domain" =~ ^(\*|[a-zA-Z0-9_-]+)(\.[a-zA-Z0-9_-]+)*$ ]]; }; then
    echo "错误: 一级域名或主机记录格式不正确。" >&2
    exit 1
fi
if [[ ! "$var_domain_ttl" =~ ^[0-9]+$ ]] ||
   (( 10#$var_domain_ttl < 1 || 10#$var_domain_ttl > 86400 )); then
    echo "错误: TTL 必须是 1 到 86400 之间的整数。" >&2
    exit 1
fi
var_domain_ttl=$((10#$var_domain_ttl))
if [ -n "$check_interval" ]; then
    if [[ ! "$check_interval" =~ ^[0-9]+$ ]] || (( 10#$check_interval < 1 )); then
        echo "错误: ALIYUN_DDNS_INTERVAL 必须是大于 0 的整数。" >&2
        exit 1
    fi
    check_interval=$((10#$check_interval))
fi

# --- 依赖检查与 JSON 解析器 ---
for dependency in curl openssl uuidgen base64; do
    if ! command -v "$dependency" >/dev/null 2>&1; then
        echo "错误: 缺少依赖 ${dependency}，请先安装。" >&2
        exit 1
    fi
done
if command -v jq >/dev/null 2>&1; then
    json_parser=jq
elif command -v python3 >/dev/null 2>&1; then
    json_parser=python3
else
    echo "错误: 解析 API 响应需要 jq 或 Python 3，请先安装。" >&2
    exit 1
fi

# --- 日志与并发锁 ---
log_file="$HOME/aliyun_ddns_ali_${var_second_level_domain}.${var_first_level_domain}.log"
lock_file="${TMPDIR:-/tmp}/ali_ddns_${UID}_${var_second_level_domain}.${var_first_level_domain}.lock"

log() {
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] - $1"
    echo "$msg"
    if [ -w "$(dirname "$log_file")" ] 2>/dev/null || [ "$(id -u)" = "0" ]; then
        echo "$msg" >> "$log_file" 2>/dev/null || echo "警告: 无法写入日志 ${log_file}。" >&2
    fi
}

notify() {
    if [ -n "$notify_command" ]; then
        if [ -x "$notify_command" ]; then
            "$notify_command" "$1" "$2" >/dev/null 2>&1 || true
        else
            echo "警告: 通知程序不可执行或不存在: $notify_command" >&2
        fi
    fi
}

if command -v flock >/dev/null 2>&1; then
    if ! (umask 077; : >> "$lock_file") || ! exec 9>>"$lock_file"; then
        echo "错误: 无法打开锁文件 ${lock_file}。" >&2
        exit 1
    fi
    if ! flock -n 9; then
        echo "错误: 同一域名的 DDNS 任务正在运行。" >&2
        exit 1
    fi
elif command -v shlock >/dev/null 2>&1; then
    if ! shlock -p "$$" -f "$lock_file"; then
        echo "错误: 同一域名的 DDNS 任务正在运行。" >&2
        exit 1
    fi
    trap 'rm -f "$lock_file"' EXIT
else
    echo "错误: 并发锁需要 flock 或 shlock，请先安装。" >&2
    exit 1
fi

# --- 日志轮转 ---
if [ -f "$log_file" ]; then
    log_size=$(wc -c < "$log_file" 2>/dev/null) || log_size=0
    if [ "$log_size" -gt 5242880 ]; then
        if mv "$log_file" "${log_file}.old"; then
            log "日志文件超过 5 MiB，已轮转。" || true
        else
            log "警告: 无法轮转日志文件 ${log_file}。" || true
        fi
    fi
fi

# --- IPv4 校验与获取 ---
valid_ipv4() {
    local address=$1 part
    local -a parts
    [[ "$address" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    IFS=. read -r -a parts <<< "$address"
    for part in "${parts[@]}"; do
        [[ ${#part} -eq 1 || ${part:0:1} != 0 ]] || return 1
        (( 10#$part <= 255 )) || return 1
    done
}

get_ipv4() {
    local url candidate
    for url in https://ipv4.icanhazip.com https://ip.sb https://ident.me; do
        if candidate=$(curl -fsS4 -m 5 --connect-timeout 2 --retry 2 --retry-delay 1 --retry-all-errors "$url" 2>/dev/null) &&
           valid_ipv4 "$candidate"; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

# --- URL 编码与 RPC 签名 ---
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

send_request() {
    local -a keys values
    local key value nonce timestamp args message signature output status

    nonce=$(uuidgen) || {
        log "错误: 无法生成请求随机数。"
        return 1
    }
    timestamp=$(date -u '+%Y-%m-%dT%H:%M:%SZ') || {
        log "错误: 无法生成请求时间戳。"
        return 1
    }

    while [ "$#" -gt 0 ]; do
        key=$1
        value=$2
        shift 2
        case "$key" in
            SignatureNonce) value=$nonce ;;
            Timestamp) value=$timestamp ;;
        esac
        keys+=("$key")
        values+=("$value")
    done

    local -a sorted_indexes=()
    local i j tmp
    for ((i=0; i<${#keys[@]}; i++)); do sorted_indexes+=("$i"); done
    for ((i=0; i<${#sorted_indexes[@]}; i++)); do
        for ((j=i+1; j<${#sorted_indexes[@]}; j++)); do
            if [[ "${keys[${sorted_indexes[j]}]}" < "${keys[${sorted_indexes[i]}]}" ]]; then
                tmp=${sorted_indexes[i]}
                sorted_indexes[i]=${sorted_indexes[j]}
                sorted_indexes[j]=$tmp
            fi
        done
    done

    args=""
    for i in "${sorted_indexes[@]}"; do
        [ -z "$args" ] || args+="&"
        args+="$(url_encode "${keys[i]}")=$(url_encode "${values[i]}")"
    done

    message="GET&%2F&$(url_encode "$args")"
    signature=$(printf '%s' "$message" |
        openssl dgst -sha1 -hmac "${var_access_key_secret}&" -binary |
        base64) || {
        log "错误: 无法生成 API 请求签名。"
        return 1
    }

    if ! output=$(curl -sS4 -m 15 --connect-timeout 5 --retry 2 --retry-delay 1 --retry-all-errors \
        -w '\n%{http_code}' \
        "${var_aliyun_ddns_api_host}/?${args}&Signature=$(url_encode "$signature")"); then
        log "错误: 阿里云 API 网络请求失败。"
        response=""
        http_status="000"
        return 1
    fi
    http_status=${output##*$'\n'}
    response=${output%$'\n'*}
    [[ "$http_status" =~ ^2[0-9][0-9]$ ]] || {
        log "错误: 阿里云 API 返回 HTTP ${http_status}，响应: $response"
        return 1
    }
}

# --- JSON 响应解析与校验 ---
parse_record() {
    if [ "$json_parser" = jq ]; then
        jq -ers --arg domain "$var_first_level_domain" \
            --arg rr "$var_second_level_domain" --arg type "$var_domain_record_type" \
            --arg line "$var_domain_line" '
            select(length == 1) | .[0] |
            select((has("Code") | not) and (.RequestId | type) == "string" and
                   (.RequestId | length) > 0 and (.TotalCount | type) == "number" and
                   (.DomainRecords.Record | type) == "array" and
                   .TotalCount == (.DomainRecords.Record | length)) |
            [.DomainRecords.Record[] |
             select((.DomainName | ascii_downcase) == ($domain | ascii_downcase) and
                    (.RR | ascii_downcase) == ($rr | ascii_downcase) and
                    .Type == $type and .Line == $line)] |
            select(length == 1) | .[0] |
            select((.RecordId | type) == "string" and (.RecordId | length) > 0 and
                   (.Value | type) == "string" and (.Value | length) > 0) |
            [.RecordId, .Value] | @tsv'
    else
        python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    if "Code" in data or not isinstance(data.get("RequestId"), str) or not data["RequestId"]:
        raise ValueError("missing request ID or API error")
    if not isinstance(data["TotalCount"], int) or data["TotalCount"] > 100:
        raise ValueError("invalid or paginated result")
    records = data["DomainRecords"]["Record"]
    if data["TotalCount"] != len(records):
        raise ValueError("invalid result count")
    domain, rr, record_type, line = sys.argv[1:]
    matches = [r for r in records
               if r.get("DomainName", "").lower() == domain.lower()
               and r.get("RR", "").lower() == rr.lower()
               and r.get("Type") == record_type and r.get("Line") == line]
    if len(matches) != 1:
        raise ValueError("expected exactly one matching record")
    record_id, value = matches[0]["RecordId"], matches[0]["Value"]
    if not all(isinstance(v, str) and v and not any(c in v for c in "\t\r\n") for v in (record_id, value)):
        raise ValueError("invalid record")
    print(record_id + "\t" + value)
except (ValueError, KeyError, TypeError, AttributeError) as exc:
    print("JSON 解析失败或记录不唯一: " + str(exc), file=sys.stderr)
    raise SystemExit(1)
' "$var_first_level_domain" "$var_second_level_domain" "$var_domain_record_type" "$var_domain_line"
    fi
}

update_succeeded() {
    if [ "$json_parser" = jq ]; then
        jq -es --arg id "$1" \
            'length == 1 and (.[0] | (.RecordId == $id) and
             ((.RequestId | type) == "string") and (.RequestId | length) > 0 and
             (has("Code") | not))' >/dev/null
    else
        python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    if data.get("RecordId") != sys.argv[1] or not isinstance(data.get("RequestId"), str) or not data["RequestId"] or "Code" in data:
        raise SystemExit(1)
except Exception:
    raise SystemExit(1)
' "$1"
    fi
}

# --- 单轮 DDNS 棧查 ---
run_once() {
    local ip subdomain record var_domain_record_id var_current_ali_ip response

    if [ -n "$manual_ip" ]; then
        ip=$manual_ip
        if ! valid_ipv4 "$ip"; then
            log "错误: 指定的 IPv4 地址无效。"
            notify "阿里云 DDNS 获取 IP 失败" "域名: $var_second_level_domain.${var_first_level_domain}；指定 IPv4 无效"
            return 1
        fi
    elif ! ip=$(get_ipv4); then
        log "错误: 所有 IP 来源均不可用或返回了无效 IPv4。"
        notify "阿里云 DDNS 获取 IP 失败" "域名: $var_second_level_domain.${var_first_level_domain}；无法获取有效 IPv4"
        return 1
    fi

    if [ "$var_second_level_domain" = "@" ]; then
        subdomain=$var_first_level_domain
    else
        subdomain="$var_second_level_domain.$var_first_level_domain"
    fi

    if ! send_request \
        AccessKeyId "$var_access_key_id" Action DescribeSubDomainRecords DomainName "$var_first_level_domain" \
        Format json Line "$var_domain_line" PageSize 100 SignatureMethod HMAC-SHA1 \
        SignatureNonce "" SignatureVersion 1.0 SubDomain "$subdomain" \
        Timestamp "" Type "$var_domain_record_type" Version 2015-01-09; then
        return 1
    fi
    if ! record=$(printf '%s' "$response" | parse_record); then
        log "错误: 无法取得唯一匹配的 A 记录，请检查记录和 API 响应: $response"
        return 1
    fi
    IFS=$'\t' read -r var_domain_record_id var_current_ali_ip <<< "$record"

    if [ "$ip" = "$var_current_ali_ip" ]; then
        log "IP 未改变 ($ip)，跳过更新。"
        return 0
    fi

    if ! send_request \
        AccessKeyId "$var_access_key_id" Action UpdateDomainRecord Format json Line "$var_domain_line" \
        RR "$var_second_level_domain" RecordId "$var_domain_record_id" SignatureMethod HMAC-SHA1 \
        SignatureNonce "" SignatureVersion 1.0 TTL "$var_domain_ttl" Timestamp "" \
        Type "$var_domain_record_type" Value "$ip" Version 2015-01-09; then
        notify "阿里云 DDNS 更新失败" "记录: ${subdomain}；更新 API 调用失败"
        return 1
    fi
    if printf '%s' "$response" | update_succeeded "$var_domain_record_id"; then
        log "IP 更新成功: $var_current_ali_ip -> $ip"
        return 0
    fi

    log "错误: 更新失败或响应无效: $response"
    notify "阿里云 DDNS 更新失败" "记录: ${subdomain}；云端响应校验失败"
    return 1
}

# 未设置 ALIYUN_DDNS_INTERVAL 时保持一次性执行行为。
if [ -z "$check_interval" ]; then
    run_once
    exit $?
fi

# 设置 ALIYUN_DDNS_INTERVAL 后持续运行；单轮失败不会停止后续轮次。
log "阿里云 DDNS 服务已启动，每 ${check_interval} 秒检查一次"
while true; do
    run_once || log "警告: 本轮阿里云 DDNS 更新失败，将在下一轮重试"
    sleep "$check_interval"
done
