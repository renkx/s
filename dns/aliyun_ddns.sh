#!/bin/bash
# 用法: bash aliyun_ddns.sh AccessKeyId AccessKeySecret 域名 主机记录 [TTL] [IPv4]
# 依赖 curl、openssl、uuidgen，以及 jq 或 Python 3；并发锁需要 flock 或 shlock。
# TTL 默认 600 秒；各版本的最小 TTL 以阿里云限制为准。主域名的主机记录为 @。
# 云端必须已有且仅有一条匹配主机记录、A 类型和默认线路的解析记录。
PATH="/bin:/sbin:/usr/bin:/usr/sbin:/usr/local/bin:/usr/local/sbin:$HOME/bin" # 命令查找路径，确保 cron 环境也能找到依赖。
export PATH   # 导出查找路径，供 curl、openssl、jq 等子进程使用。
export LC_ALL=C # 固定 C 区域，避免正则、大小写和排序受本地语言影响。
set -o pipefail # 管道任一命令失败时整体失败，避免漏掉解析或 curl 错误。

# --- 阿里云 API 基础配置与位置参数 ---
# 保留原脚本的 1 至 6 位位置参数调用方式，便于现有 cron 和脚本继续使用。
var_aliyun_ddns_api_host="https://alidns.aliyuncs.com" # 阿里云 DNS API 地址，可按需要切换为其他兼容区域节点。
var_access_key_id=${1:-}       # 第 1 位参数：阿里云 AccessKey ID。
var_access_key_secret=${2:-}   # 第 2 位参数：阿里云 AccessKey Secret。
var_first_level_domain=${3:-}  # 第 3 位参数：一级域名，例如 example.com。
var_second_level_domain=${4:-} # 第 4 位参数：主机记录，例如 www；根域名使用 @。
var_domain_ttl=${5:-600}       # 第 5 位参数：DNS 记录缓存时间，单位秒；未传时默认 600。
var_domain_record_type="A"     # 解析记录类型，本脚本固定更新 IPv4 的 A 记录。
var_domain_line="default"      # DNS 解析线路，本脚本使用默认线路。

# --- 参数校验 ---
# 至少需要 AccessKey、Secret、一级域名和主机记录四个参数。
if [ "$#" -lt 4 ] || [ "$#" -gt 6 ] || [ -z "$var_access_key_id" ] || [ -z "$var_access_key_secret" ]; then
    echo "用法: bash $0 AccessKeyId AccessKeySecret 域名 主机记录 [TTL] [IPv4]" >&2
    exit 1
fi

# 检查一级域名和主机记录格式；根域名使用 @，通配符记录允许 *.前缀。
if [[ ! "$var_first_level_domain" =~ ^[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+$ ]] ||
   { [[ "$var_second_level_domain" != "@" ]] && [[ ! "$var_second_level_domain" =~ ^(\*|[a-zA-Z0-9_-]+)(\.[a-zA-Z0-9_-]+)*$ ]]; }; then
    echo "错误: 域名或主机记录格式不正确。" >&2
    exit 1
fi
if [[ ! "$var_domain_ttl" =~ ^[0-9]{1,5}$ ]] || (( 10#$var_domain_ttl < 1 || 10#$var_domain_ttl > 86400 )); then
    echo "错误: TTL 必须是 1 到 86400 之间的整数，具体最小值取决于阿里云版本。" >&2
    exit 1
fi
var_domain_ttl=$((10#$var_domain_ttl)) # 将 TTL 转为不受前导零影响的十进制整数。

# --- 运行依赖检查 ---
# 必须依赖命令行工具完成网络请求、签名和随机请求号生成。
for dependency in curl openssl uuidgen base64; do # dependency：本轮待检查的外部依赖名称。
    if ! command -v "$dependency" >/dev/null 2>&1; then
        echo "错误: 缺少依赖 $dependency，请先安装。" >&2
        exit 1
    fi
done
# 优先使用 jq，无法使用 jq 时回退到 Python 3 标准库解析 JSON。
if command -v jq >/dev/null 2>&1; then
    json_parser=jq # json_parser：优先使用 jq 解析阿里云 JSON 响应。
elif command -v python3 >/dev/null 2>&1; then
    json_parser=python3 # json_parser：jq 不可用时回退到 Python 3。
else
    echo "错误: 解析 API 响应需要 jq 或 Python 3，请先安装。" >&2
    exit 1
fi

# --- 日志与并发锁文件路径 ---
# 日志写入当前用户主目录，并按域名区分不同 DDNS 任务。
log_file="$HOME/aliyun_ddns_ali_${var_second_level_domain}.${var_first_level_domain}.log" # 当前域名任务的日志文件路径。
lock_file="${TMPDIR:-/tmp}/ali_ddns_${UID}_${var_second_level_domain}.${var_first_level_domain}.lock" # 当前用户、域名和主机记录的并发锁文件路径。

# 输出到终端并追加写入日志，方便手动执行和 cron 排查。
log() {
    printf '[%s] - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" | tee -a "$log_file"
}

# --- 并发锁：防止定时任务重叠执行 ---
# flock 的锁随文件描述符释放；shlock 在不支持 flock 的系统上原子创建并清理陈旧锁。
if command -v flock >/dev/null 2>&1; then
    if ! (umask 077; : >> "$lock_file") || ! exec 9>>"$lock_file"; then
        echo "错误: 无法打开锁文件 $lock_file。" >&2
        exit 1
    fi
    if ! flock -n 9; then
        echo "错误: 同一域名的 DDNS 任务正在运行或无法获取锁。" >&2
        exit 1
    fi
elif command -v shlock >/dev/null 2>&1; then
    if ! shlock -p "$$" -f "$lock_file"; then
        echo "错误: 同一域名的 DDNS 任务正在运行或无法获取锁。" >&2
        exit 1
    fi
    trap 'rm -f "$lock_file"' EXIT
else
    echo "错误: 并发锁需要 flock 或 shlock，请先安装。" >&2
    exit 1
fi

# --- 日志轮转 ---
# 日志达到或超过 5 MiB 时，将原文件重命名为 .old 后重新记录。
if [ -f "$log_file" ]; then
    if ! log_size=$(wc -c < "$log_file"); then # log_size：日志文件的字节数。
        echo "错误: 无法读取日志文件大小。" >&2
        exit 1
    fi
    if [ "$log_size" -gt 5242880 ]; then
        if ! mv "$log_file" "${log_file}.old"; then
            echo "错误: 无法轮转日志文件。" >&2
            exit 1
        fi
        log "日志文件超过 5 MiB，已轮转。" || exit 1
    fi
fi

# --- IPv4 校验 ---
# 只接受四段十进制 IPv4，不接受前导零，并限制每段值不超过 255。
valid_ipv4() {
    local address=$1 part # address：待校验的 IPv4 字符串；part：每个待校验的八位组。
    local -a parts # parts：使用点号切分后的四段 IPv4 数组。
    [[ "$address" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    IFS=. read -r -a parts <<< "$address"
    # parts：以点号分隔后的 IPv4 字段数组；part：数组中的单个数字字段。
    for part in "${parts[@]}"; do
        # 拒绝含前导零的八位组，避免不同解析器对其解释不一致。
        [[ ${#part} -eq 1 || ${part:0:1} != 0 ]] || return 1
        (( 10#$part <= 255 )) || return 1
    done
}

# --- 公网 IPv4 获取 ---
# 同时尝试多个公开来源，任意一个成功且格式合法就停止。
get_ip() {
    local url candidate # url：公网 IP 查询地址；candidate：本次请求取得的候选地址。
    for url in https://ipv4.icanhazip.com https://ip.sb https://ident.me; do
        if candidate=$(curl -fsS4 -m 5 --connect-timeout 2 "$url") && valid_ipv4 "$candidate"; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

# 第六位参数存在时优先使用手动指定的 IP，否则从外部服务依次获取。
if [ -n "${6:-}" ]; then
    ip=$6 # ip：第 6 位参数手动指定的公网 IPv4。
    if ! valid_ipv4 "$ip"; then
        log "错误: 指定的 IPv4 地址无效。" >&2
        exit 1
    fi
else
    if ! ip=$(get_ip); then
        log "错误: 所有 IP 来源均不可用或返回了无效 IPv4。" >&2
        exit 1
    fi
fi
# ip：最终用于判断和更新的 IPv4 地址；来源为第 6 位参数或 get_ip() 的候选公网地址。

# --- 阿里云 RPC 参数编码 ---
# 对参数名和参数值分别进行 RFC 3986 风格的百分号编码。
url_encode() {
    local input=$1 out="" c i # input：待编码内容；out：编码结果；c：当前字符；i：字符下标。
    for ((i=0; i<${#input}; i++)); do
        c=${input:i:1}
        case "$c" in
            [a-zA-Z0-9.~_-]) out+="$c" ;;
            *) printf -v c '%%%02X' "'$c"; out+="$c" ;;
        esac
    done
    printf '%s' "$out"
}

# 接收已经按参数名排序的键值对，逐项编码后再构建签名字符串。
send_request() {
    local args="" key value nonce timestamp message signature output status
    # args：规范化查询串；key/value：每组 API 参数。
    # nonce：请求随机号；timestamp：UTC 请求时间戳。
    # message：待签名字符串；signature：HMAC-SHA1 签名；output/status：HTTP 响应和状态码。
    # SignatureNonce 要唯一且不可预测，避免请求重放。
    if ! nonce=$(uuidgen) || [ -z "$nonce" ]; then
        log "错误: 无法生成请求随机数。" >&2
        return 1
    fi
    # Timestamp 使用 UTC ISO 8601 格式，阿里云通常要求与服务器时间误差较小。
    if ! timestamp=$(date -u '+%Y-%m-%dT%H:%M:%SZ') || [ -z "$timestamp" ]; then
        log "错误: 无法生成请求时间戳。" >&2
        return 1
    fi
    while [ "$#" -gt 0 ]; do
        key=$1   # key：阿里云 API 参数名。
        value=$2 # value：阿里云 API 参数值。
        shift 2
        case "$key" in
            # 为随机数和时间戳使用本次请求生成的新值，保证每次调用一致。
            SignatureNonce) value=$nonce ;;
            Timestamp) value=$timestamp ;;
        esac
        [ -z "$args" ] || args+="&"
        args+="$(url_encode "$key")=$(url_encode "$value")"
    done
    # 阿里云旧版 RPC 签名使用 HMAC-SHA1，待签名串包含方法、资源和规范化查询串。
    message="GET&%2F&$(url_encode "$args")" # message：阿里云旧版 RPC 规范待签名数据。
    if ! signature=$(printf '%s' "$message" | openssl dgst -sha1 -hmac "${var_access_key_secret}&" -binary | base64); then
        log "错误: 无法生成 API 请求签名。" >&2
        return 1
    fi
    # 同时限制连接时间和总请求时间，并将 HTTP 状态码附加到响应末尾。
    if ! output=$(curl -sS4 -m 15 --connect-timeout 5 -w '\n%{http_code}' \
        "${var_aliyun_ddns_api_host}/?${args}&Signature=$(url_encode "$signature")"); then
        log "错误: 阿里云 API 请求失败。" >&2
        return 1
    fi
    status=${output##*$'\n'} # status：curl 附加的 HTTP 状态码。
    response=${output%$'\n'*} # response：剥离状态码后的 JSON 响应正文。
    # 只接受 2xx 响应；非 2xx 不继续解析或更新 DNS。
    if [[ ! "$status" =~ ^2[0-9][0-9]$ ]]; then
        log "错误: 阿里云 API 返回 HTTP $status，响应: $response" >&2
        return 1
    fi
}

# --- 查询记录响应解析 ---
# 同时支持 jq 和 Python 3，并要求结果中只存在一条完全匹配的解析记录。
parse_record() {
    if [ "$json_parser" = jq ]; then
        jq -ers --arg domain "$var_first_level_domain" --arg rr "$var_second_level_domain" \
            --arg type "$var_domain_record_type" --arg line "$var_domain_line" '
            select(length == 1) | .[0] |
            select((has("Code") | not) and (.RequestId | type) == "string" and
                   (.RequestId | length) > 0 and (.TotalCount | type) == "number" and .TotalCount <= 100 and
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
        # jq 不可用时使用 Python 3 校验响应结构并返回 RecordId 和 Value。
        python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    if "Code" in data or not isinstance(data.get("RequestId"), str) or not data["RequestId"]:
        raise ValueError("missing request ID or API error")
    if not isinstance(data["TotalCount"], int) or data["TotalCount"] > 100 or data["TotalCount"] != len(data["DomainRecords"]["Record"]):
        raise ValueError("invalid or paginated result")
    domain, rr, record_type, line = sys.argv[1:]
    records = [r for r in data["DomainRecords"]["Record"]
               if r["DomainName"].lower() == domain.lower() and r["RR"].lower() == rr.lower()
               and r["Type"] == record_type and r["Line"] == line]
    if len(records) != 1:
        raise ValueError("expected exactly one matching record")
    record_id, value = records[0]["RecordId"], records[0]["Value"]
    if not all(isinstance(v, str) and v and not any(c in v for c in "\t\r\n") for v in (record_id, value)):
        raise ValueError("invalid record")
    print(record_id + "\t" + value)
except (ValueError, KeyError, TypeError, AttributeError) as exc:
    print("JSON 解析失败或记录不唯一: " + str(exc), file=sys.stderr)
    sys.exit(1)
' "$var_first_level_domain" "$var_second_level_domain" "$var_domain_record_type" "$var_domain_line"
    fi
}

# --- 更新记录响应校验 ---
# 更新成功响应必须包含匹配的 RecordId 和非空 RequestId，且不能包含阿里云错误 Code。
update_succeeded() {
    # $1：期望返回的 var_domain_record_id；用于确认更新响应对应的是目标解析记录。
    if [ "$json_parser" = jq ]; then
        jq -es --arg id "$1" 'length == 1 and (.[0] | (.RecordId == $id) and ((.RequestId | type) == "string") and
            ((.RequestId | length) > 0) and (has("Code") | not))' >/dev/null
    else
        python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    if data.get("RecordId") != sys.argv[1] or not isinstance(data.get("RequestId"), str) or not data["RequestId"] or "Code" in data:
        raise ValueError("missing success fields")
except (ValueError, TypeError, AttributeError) as exc:
    print("更新响应无效: " + str(exc), file=sys.stderr)
    sys.exit(1)
' "$1"
    fi
}

# --- 构造阿里云子域名参数 ---
# 根域名使用一级域名本身，非根域名拼接为 主机记录.一级域名。
if [ "$var_second_level_domain" = "@" ]; then
    subdomain=$var_first_level_domain # subdomain：根域名对应的完整查询域名。
else
    subdomain="$var_second_level_domain.$var_first_level_domain" # subdomain：主机记录加一级域名后的完整域名。
fi

# --- 查询云端解析记录 ---
# 查询指定域名、线路和 A 记录，后续只使用唯一匹配的记录进行更新。
send_request \
    AccessKeyId "$var_access_key_id" Action DescribeSubDomainRecords DomainName "$var_first_level_domain" \
    Format json Line "$var_domain_line" PageSize 100 SignatureMethod HMAC-SHA1 \
    SignatureNonce "" SignatureVersion 1.0 SubDomain "$subdomain" \
    Timestamp "" Type "$var_domain_record_type" Version 2015-01-09 || exit 1
if ! record=$(printf '%s' "$response" | parse_record); then
    log "错误: 无法取得唯一匹配的 A 记录，请检查记录和 API 响应: $response" >&2
    exit 1
fi
IFS=$'\t' read -r var_domain_record_id var_current_ali_ip <<< "$record"
# var_domain_record_id：云端记录编号；var_current_ali_ip：云端当前的 A 记录值；record：解析函数返回的制表符分隔结果。

# --- 检查 IP 是否变化 ---
# 云端值与本地值相同时跳过更新，减少阿里云 API 调用。
if [ "$ip" = "$var_current_ali_ip" ]; then
    log "IP 未改变 ($ip)，跳过更新。" || exit 1
    exit 0
fi

# --- 更新解析记录 ---
# 仅在 IP 不一致时调用 UpdateDomainRecord，并要求返回成功响应。
send_request \
    AccessKeyId "$var_access_key_id" Action UpdateDomainRecord Format json Line "$var_domain_line" \
    RR "$var_second_level_domain" RecordId "$var_domain_record_id" SignatureMethod HMAC-SHA1 \
    SignatureNonce "" SignatureVersion 1.0 TTL "$var_domain_ttl" Timestamp "" \
    Type "$var_domain_record_type" Value "$ip" Version 2015-01-09 || exit 1
if printf '%s' "$response" | update_succeeded "$var_domain_record_id"; then
    log "IP 更新成功: $var_current_ali_ip -> $ip" || exit 1
else
    log "错误: 更新失败或响应无效: $response" >&2
    exit 1
fi
