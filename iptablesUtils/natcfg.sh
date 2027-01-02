#!/bin/bash

red="\033[31m"
black="\033[0m"
base=/etc/dnat

[[ $EUID -eq 0 ]] || { echo "Error: 必须以 root 运行" >&2; exit 1; }
mkdir -p "$base" || exit 1

BACKUP_DIR="/var/backups/renkx"
backup_file_once() {
    local target=$1 backup
    [ -f "$target" ] || return 0
    backup="$BACKUP_DIR/${target#/}"
    [ -e "$backup" ] && return 0
    if mkdir -p "$(dirname "$backup")" && cp -a -- "$target" "$backup"; then
        echo "已备份原文件到: $backup"
    else
        echo "[WARN] 备份原文件失败: $target" >&2
    fi
    return 0
}

valid_ipv4() {
    local a b c d part
    [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    IFS=. read -r a b c d <<< "$1"
    for part in "$a" "$b" "$c" "$d"; do
        ((10#$part <= 255)) || return 1
    done
}

valid_ipv6() {
    local ip=$1 left right part count=0
    local -a groups=()
    [[ -n $ip && $ip =~ ^[0-9a-fA-F:]+$ && $ip == *:* ]] || return 1
    [[ $ip == "::" ]] && return 1
    if [[ $ip == *::* ]]; then
        [[ $ip == *:::* ]] && return 1
        left=${ip%%::*}
        right=${ip#*::}
        [[ $right == *::* ]] && return 1
        if [[ -n $left ]]; then
            [[ $left == :* || $left == *: ]] && return 1
            IFS=: read -ra groups <<< "$left"
            for part in "${groups[@]}"; do
                [[ $part =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
                count=$((count + 1))
            done
        fi
        if [[ -n $right ]]; then
            [[ $right == :* || $right == *: ]] && return 1
            IFS=: read -ra groups <<< "$right"
            for part in "${groups[@]}"; do
                [[ $part =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
                count=$((count + 1))
            done
        fi
        (( count <= 7 ))
        return
    fi
    [[ $ip == :* || $ip == *: ]] && return 1
    IFS=: read -ra groups <<< "$ip"
    for part in "${groups[@]}"; do
        [[ $part =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
        count=$((count + 1))
    done
    (( count == 8 ))
}

valid_port() {
    [[ $1 =~ ^[0-9]+$ ]] || return 1
    # 允许前导零（与 write_config 的 0*${port} 删除条件一致），先剥掉前导零再校验位数，
    # 避免超长数字串在算术展开时溢出
    local n=${1#"${1%%[!0]*}"}
    [[ -n $n && ${#n} -le 5 ]] && ((10#$n >= 1 && 10#$n <= 65535))
}

valid_host() {
    local host=$1
    if [[ $host == *:* ]]; then
        valid_ipv6 "$host"
    elif [[ $host =~ ^[0-9.]+$ ]]; then
        valid_ipv4 "$host"
    else
        [[ ${#host} -le 253 && $host =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?\.?$ && $host != *..* ]]
    fi
}

load_config_path() {
    local path=$base/conf path_file=$base/config-path
    if [[ -e $path_file || -L $path_file ]]; then
        path=$(cat -- "$path_file") || { echo "[ERROR] 无法读取配置文件路径: $path_file" >&2; return 1; }
        if [[ $path != /* || $path == *$'\n'* || $path == *$'\r'* ]]; then
            echo "[ERROR] 配置文件路径必须是单行绝对路径: $path_file" >&2
            return 1
        fi
    fi
    conf=$path
}

load_config_path || exit 1
if [[ ! -e $base/config-path && ! -L $base/config-path ]]; then
    touch "$conf" || exit 1
fi

# 读取 /etc/dnat/env 中 DNAT_IPV4 / DNAT_IPV6 的禁用开关。
# systemd 已通过 EnvironmentFile 注入；这里兜底手动执行脚本或管理脚本直接调用的场景。
family_override_disabled() {
    local var=$1 value line key found=0
    value=${!var:-}
    if [[ -z $value && -r $base/env ]]; then
        # 按 systemd EnvironmentFile 语义解析：忽略 #/; 注释、等号两侧空白、首尾空白和成对引号、
        # 同变量重复赋值取最后一次、单独写键名表示取消该变量。
        while IFS= read -r line || [[ -n $line ]]; do
            line=${line%$'\r'}
            line=${line#"${line%%[![:space:]]*}"}
            [[ -z $line || $line == \#* || $line == \;* ]] && continue
            if [[ $line =~ ^([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
                key=${BASH_REMATCH[1]}
                if [[ $key == "$var" ]]; then
                    value=${BASH_REMATCH[2]}
                    value=${value%"${value##*[![:space:]]}"}
                    if (( ${#value} >= 2 )) && [[ $value == \"*\" || $value == \'*\' ]]; then
                        value=${value:1:${#value}-2}
                    fi
                    found=1
                fi
            elif [[ $line == "$var" ]]; then
                value=; found=1
            fi
        done < "$base/env"
        (( found )) || value=
    fi
    # 与 systemd 布尔值语义一致（大小写不敏感）：0/false/no/off 均表示禁用
    value=${value,,}
    [[ $value == 0 || $value == false || $value == no || $value == off ]]
}

# 内核与本机地址是否具备该地址族的条件（不含用户态命令检查）。
# /etc/dnat/env 里可用 DNAT_IPV4=0 / DNAT_IPV6=0 手动关闭某一族（例如有 IPv6 地址但无 IPv6 出口）。
family_supported() {
    local family=$1 proc_file inet
    if [[ $family == 4 ]]; then
        family_override_disabled DNAT_IPV4 && return 1
        proc_file=/proc/sys/net/ipv4/ip_forward
        inet=inet
    else
        family_override_disabled DNAT_IPV6 && return 1
        proc_file=/proc/sys/net/ipv6/conf/all/forwarding
        inet=inet6
    fi
    [[ -w $proc_file ]] || return 1
    command -v ip >/dev/null 2>&1 || return 1
    # ip -o 输出形如 "2: eth0    inet 172.28.74.147/24 ... scope global eth0"，
    # 接口名在第 2 列，地址族标识不固定在某一列，因此按字段查找。
    ip -"$family" -o addr show scope global 2>/dev/null |
        awk -v inet="$inet" '{
            # tentative(DAD 未通过) / deprecated(已弃用) 地址不能作为 SNAT 源或转发出口
            if ($0 ~ / tentative/ || $0 ~ / deprecated/) next
            for (i = 1; i < NF; i++)
                if ($i == inet && $(i+1) ~ /^[0-9a-fA-F:.]+\//) { found = 1; exit }
        } END { exit !found }'
}

# 是否具备完整的该地址族同步条件（内核/地址 + 用户态命令）。
family_enabled() {
    local family=$1 cmd bin
    family_supported "$family" || return 1
    [[ $family == 4 ]] && cmd=iptables || cmd=ip6tables
    for bin in "$cmd" "${cmd}-save" "${cmd}-restore"; do
        command -v "$bin" >/dev/null 2>&1 || return 1
    done
}

install_missing_deps() {
    local packages=$1 command
    local -a pkg_list=()
    shift
    (($#)) || return 0
    read -ra pkg_list <<< "$packages"
    echo "缺少命令: $*，正在安装依赖..."
    command -v apt-get >/dev/null 2>&1 || { echo "请手动安装 $packages" >&2; return 1; }
    DEBIAN_FRONTEND=noninteractive apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkg_list[@]}" || return 1
    for command in "$@"; do
        command -v "$command" >/dev/null 2>&1 || { echo "仍缺少命令: $command" >&2; return 1; }
    done
}

init_dependency() {
    local missing=() command
    # ss 来自 iproute2，是端口/SSH 端口检查的基础；iptables-restore 等来自 iptables
    for command in dig ip ss ipset iptables iptables-save iptables-restore flock; do
        command -v "$command" >/dev/null 2>&1 || missing+=("$command")
    done
    install_missing_deps "dnsutils iproute2 ipset iptables util-linux" "${missing[@]}" || return 1
    # IPv6 工具仅在服务会实际启用 IPv6（内核支持 + 有全局 IPv6 地址 + 未禁用）时才要求，
    # 否则纯 IPv4 机器会因缺少 ip6tables 无法打开管理菜单。
    if family_supported 6; then
        missing=()
        for command in ip6tables ip6tables-save ip6tables-restore; do
            command -v "$command" >/dev/null 2>&1 || missing+=("$command")
        done
        install_missing_deps "iptables" "${missing[@]}" || return 1
    fi
}

setupService() {
    local service_tmp unit_tmp
    load_config_path || return 1
    if [[ ! -f $conf || ! -r $conf ]]; then
        echo "配置文件不存在或不可读取: $conf" >&2
        return 1
    fi
    service_tmp=$(mktemp /usr/local/bin/.dnat.sh.XXXXXX) || return 1
    cat > "$service_tmp" <<'HEADER' || { rm -f "$service_tmp"; return 1; }
#!/bin/bash

base=/etc/dnat
HEADER
    declare -f valid_ipv4 valid_ipv6 valid_port valid_host load_config_path family_override_disabled \
        family_supported family_enabled ssh_ports >> "$service_tmp" || { rm -f "$service_tmp"; return 1; }
    cat >> "$service_tmp" <<'SERVICE' || { rm -f "$service_tmp"; return 1; }
exec 9>"$base/service.lock" || exit 1
flock -n 9 || { echo "[ERROR] 另一个 dnat 服务正在运行" >&2; exit 1; }

log() { echo "[$(date '+%F %T')] $*" >&2; }

warn_log_interval="${DNAT_WARN_LOG_INTERVAL:-300}"
[[ $warn_log_interval =~ ^[1-9][0-9]{0,5}$ ]] || warn_log_interval=300
dns_concurrency="${DNAT_DNS_CONCURRENCY:-8}"
if [[ ! $dns_concurrency =~ ^[1-9][0-9]?$ ]] || (( dns_concurrency > 32 )); then
    dns_concurrency=8
fi
declare -A dns_warn_last=()
declare -A dig_mem_cache=()
declare -A dig_mem_rc=()
declare -A snat_cache=()
declare -A random_fully_support=()

log_throttled() {
    local key=$1
    local now=${SECONDS:-0}
    local last=${dns_warn_last[$key]:-}
    shift
    if [[ -z $last ]] || (( now - last >= warn_log_interval )); then
        dns_warn_last[$key]=$now
        log "$@"
    fi
}

listen_snapshot=""

# 从 ss 快照提取“对外监听的端口集合”（空格分隔、首尾也带空格），无法读取时返回 2。
# 回环监听（127.*、[::1]、::1）不会被 DNAT 截走，忽略。
listening_port_set() {
    local out=${listen_snapshot:-}
    if [[ -z $out ]]; then
        out=$(ss -lntu) || return 2
    fi
    [[ -n ${out//[[:space:]]/} ]] || return 2
    # 本地地址列的位置由 ss 表头里的 Local 列决定（不同 iproute2 版本是否输出 Netid 列不同），
    # 没有表头时才回退第 5 列。
    awk '
        col == 0 {
            for (i = 1; i <= NF; i++) if ($i == "Local") { col = i; break }
            if (col) next
        }
        {
            if (col) addr = $(col); else addr = $5
            idx = 0
            for (i = length(addr); i > 0; i--) {
                if (substr(addr, i, 1) == ":") { idx = i; break }
            }
            if (!idx) next
            port = substr(addr, idx + 1)
            if (port !~ /^[0-9]+$/) next
            host = substr(addr, 1, idx - 1)
            if (host ~ /^127\./ || host == "[::1]" || host == "::1") next
            printf "%d ", port + 0
        }
    ' <<< "$out"
}

# 输出通过校验的端口、目标和端口；格式错误时保留现有规则。
read_config() {
    local line lport target host rport seen=" " ssh_port_list listen_ports
    if [[ ! -f $conf || ! -r $conf ]]; then
        log "[ERROR] 配置文件不存在或不可读取: ${conf}；保留现有规则"
        return 1
    fi
    # 每轮只获取一次 SSH 端口和监听端口集合，逐条规则只做字符串比对（避免每条派生子进程）
    ssh_port_list=" $(ssh_ports | tr '\n' ' ') "
    if ! listen_snapshot=$(ss -lntu) || ! listen_ports=$(listening_port_set); then
        log "[ERROR] 无法读取本机端口占用情况；保留现有规则"
        return 1
    fi
    listen_ports=" $listen_ports"
    : > "$work/config"
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line//[[:space:]]/}
        [[ -z $line || $line =~ ^# ]] && continue
        if [[ $line != *'>'* ]]; then
            log "[ERROR] 配置格式错误: $line"
            return 1
        fi
        lport=${line%%>*}
        target=${line#*>}
        host=${target%:*}
        rport=${target##*:}
        if [[ $target != *:* ]] || ! valid_port "$lport" || ! valid_port "$rport"; then
            log "[ERROR] 配置端口或格式错误: $line"
            return 1
        fi
        lport=$((10#$lport))
        rport=$((10#$rport))
        if [[ $host == \[*\] ]]; then host=${host:1:${#host}-2}; fi
        if ! valid_host "$host" || [[ $seen == *" $lport "* ]]; then
            log "[ERROR] 目标无效或本地端口重复: $line"
            return 1
        fi
        if [[ $ssh_port_list == *" $lport "* ]]; then
            log_throttled "skip|$lport|ssh" "[WARN] 本地端口 ${lport} 是 SSH 端口，已跳过转发: ${line}"
            continue
        fi
        if [[ $listen_ports == *" $lport "* ]]; then
            log_throttled "skip|$lport|listen" "[WARN] 本地端口 ${lport} 正在对外监听，已跳过转发: ${line}"
            continue
        fi
        seen+="$lport "
        printf '%s %s %s\n' "$lport" "$host" "$rport" >> "$work/config"
    done < "$conf"
}

# 结果通过全局变量返回：0 有地址，1 无该地址族记录，2 暂时失败且无缓存。
resolve() {
    local host=$1 family=$2 port=$3 type output status addresses cached_host cached_ip
    local cache_key dig_rc prefetch_out prefetch_rc file_key
    result=
    if [[ $host == *:* ]]; then
        [[ $family == 6 ]] && result=$host
        [[ -n $result ]]
        return
    fi
    if valid_ipv4 "$host"; then
        [[ $family == 4 ]] && result=$host
        [[ -n $result ]]
        return
    fi
    type=A
    [[ $family == 6 ]] && type=AAAA
    cached_host='' cached_ip=''
    if [[ -r $base/$port.v$family ]]; then
        read -r cached_host cached_ip < "$base/$port.v$family"
        [[ $cached_host == "$host" ]] || cached_ip=
    fi
    # 缓存可能被旧版本或外部写坏，校验通过才允许回退，避免把非法地址带入规则
    if [[ -n $cached_ip ]]; then
        if [[ $family == 4 ]]; then
            valid_ipv4 "$cached_ip" || cached_ip=
        else
            valid_ipv6 "$cached_ip" || cached_ip=
        fi
    fi
    # 同一轮中相同 host+family 只查询一次 DNS；优先使用预取结果，未预取时现场查询
    cache_key="$host|$family"
    if (( ${#host} <= 200 )); then
        file_key=$host
    else
        file_key=$(printf '%s' "$host" | md5sum | awk '{print $1}')
    fi
    prefetch_out="$work/dig${family}_${file_key}.out"
    prefetch_rc="$work/dig${family}_${file_key}.rc"
    if [[ -n ${dig_mem_cache[$cache_key]+x} ]]; then
        output=${dig_mem_cache[$cache_key]}
        dig_rc=${dig_mem_rc[$cache_key]:-0}
    elif [[ -n ${work:-} && -f $prefetch_out && -f $prefetch_rc ]]; then
        output=$(<"$prefetch_out")
        dig_rc=$(<"$prefetch_rc")
        [[ $dig_rc =~ ^[0-9]+$ ]] || dig_rc=1
        dig_mem_cache[$cache_key]=$output
        dig_mem_rc[$cache_key]=$dig_rc
    else
        output=$(dig +time=1 +tries=1 +noall +comments +answer "$host" "$type" 2>&1) && dig_rc=0 || dig_rc=$?
        dig_mem_cache[$cache_key]=$output
        dig_mem_rc[$cache_key]=$dig_rc
    fi
    if (( dig_rc == 0 )); then
        status=$(printf '%s\n' "$output" | sed -n 's/.*status: \([A-Z]*\),.*/\1/p' | head -n 1)
        if [[ $status == NOERROR ]]; then
            addresses=$(printf '%s\n' "$output" | awk -v type="$type" '$4 == type {print $5}')
            if [[ -n $addresses ]]; then
                if [[ -n $cached_ip ]] && grep -Fxq -- "$cached_ip" <<< "$addresses"; then
                    result=$cached_ip
                else
                    result=${addresses%%$'\n'*}
                fi
                return 0
            fi
            # NOERROR 但暂时没有记录（DDNS 切换/记录传播中）继续走缓存回退，避免直接摘除转发
        fi
    fi
    if [[ -n $cached_ip ]]; then
        log_throttled "$host|$family|fallback" "[WARN] $host 的 $type 解析失败，使用该域名的缓存 $cached_ip"
        result=$cached_ip
        return 0
    fi
    log_throttled "$host|$family|fail" "[WARN] $host 的 $type 解析失败且没有匹配的缓存，暂停该目标的 IPv$family 转发"
    return 2
}

# 并行预取当前配置中所有域名的 DNS 结果（限制并发数），结果写入 work 目录供 resolve 读取
prefetch_family_dns() {
    local family=$1 limit=${2:-$dns_concurrency}
    local type host lport rport out_file rc_file batch=0 file_key
    local -a hosts=()
    local -A seen_hosts=()
    type=A
    [[ $family == 6 ]] && type=AAAA
    while read -r lport host rport; do
        [[ -z $host ]] && continue
        if [[ $host == *:* ]] || valid_ipv4 "$host"; then
            continue
        fi
        [[ -n ${seen_hosts[$host]+x} ]] && continue
        seen_hosts[$host]=1
        hosts+=("$host")
    done < "$work/config"
    (( ${#hosts[@]} > 0 )) || return 0
    for host in "${hosts[@]}"; do
        # 目录文件名上限 255 字节，超长主机名用固定长度哈希避免创建失败
        if (( ${#host} <= 200 )); then
            file_key=$host
        else
            file_key=$(printf '%s' "$host" | md5sum | awk '{print $1}')
        fi
        out_file="$work/dig${family}_${file_key}.out"
        rc_file="$work/dig${family}_${file_key}.rc"
        (
            if output=$(dig +time=1 +tries=1 +noall +comments +answer "$host" "$type" 2>&1); then
                rc=0
            else
                rc=$?
            fi
            printf '%s\n' "$rc" > "$rc_file"
            printf '%s\n' "$output" > "$out_file"
        ) &
        batch=$((batch + 1))
        if (( batch >= limit )); then
            wait
            batch=0
        fi
    done
    wait
    return 0
}

prepare_family() {
    local family=$1 lport host rport rc
    : > "$work/entries$family"
    while read -r lport host rport; do
        resolve "$host" "$family" "$lport"
        rc=$?
        ((rc != 0)) && continue
        # 单个目标的解析结果异常只跳过该条目，不能中断整个地址族的同步
        if [[ $family == 4 ]]; then
            valid_ipv4 "$result" || { log_throttled "invalid|$lport|$family" "[ERROR] 无效 IPv4 地址: $result"; continue; }
        else
            valid_ipv6 "$result" || { log_throttled "invalid|$lport|$family" "[ERROR] 无效 IPv6 地址: $result"; continue; }
        fi
        printf '%s %s %s %s\n' "$lport" "$host" "$result" "$rport" >> "$work/entries$family"
    done < "$work/config"
}

enable_forwarding() {
    local family=$1 lport host address rport route iface ra forwarding
    if [[ $family == 4 && -s $work/entries4 ]]; then
        [[ $(< /proc/sys/net/ipv4/ip_forward) == 1 ]] || echo 1 > /proc/sys/net/ipv4/ip_forward || return 1
    elif [[ $family == 6 && -s $work/entries6 ]]; then
        forwarding=$(< /proc/sys/net/ipv6/conf/all/forwarding)
        # 已经开启转发时无需再逐个目标查路由：某个目标暂时不可达不该阻断其它目标的规则更新。
        [[ $forwarding == 1 ]] && return 0
        # 开启转发会关掉内核的 RA 接收，先把即将转发的出口网卡设成 accept_ra=2 以保留 RA。
        while read -r lport host address rport; do
            route=$(ip -6 route get "$address" 2>/dev/null) || {
                log "[WARN] IPv6 目标 $address 暂时没有可用路由，跳过"
                continue
            }
            iface=$(awk '{for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); exit}}' <<< "$route")
            [[ -n $iface && -r /proc/sys/net/ipv6/conf/$iface/accept_ra ]] || continue
            read -r ra < "/proc/sys/net/ipv6/conf/$iface/accept_ra"
            if [[ $ra == 1 ]]; then
                echo 2 > "/proc/sys/net/ipv6/conf/$iface/accept_ra" ||
                    log "[WARN] 无法把 $iface 的 accept_ra 设为 2"
                log "[INFO] 保留 $iface 的 IPv6 RA 接收能力 (accept_ra=2)"
            fi
        done < "$work/entries6"
        echo 1 > /proc/sys/net/ipv6/conf/all/forwarding || return 1
    fi
}

# 取受管链的规则指纹（只含 -A 规则行，顺序敏感），用于发现外部改写/清空。
chain_fingerprint() {
    local cmd=$1 table=$2 chain=$3
    "$cmd" -w ${table:+-t "$table"} -S "$chain" 2>/dev/null |
        grep '^-A ' | md5sum | awk '{print $1}'
}

# 轻量自愈：规则未变化时也确保转发开关、受管链及其跳转都和上次同步结果一致
# （用户或其它脚本改动后可自动恢复）。直接读 /proc 判断转发开关，避免每轮派生子进程。
# 返回非 0 表示受管链/跳转缺失或被改动，调用方需走完整同步重建。
ensure_forwarding_state() {
    local cmd=$1 family=$2 value expected rules want_fwd want_pre want_post
    # 即使该地址族当前没有条目，受管链与跳转也应存在，不能跳过自愈
    [[ -n ${work:-} && -f $work/entries$family ]] || return 0
    if [[ $family == 4 ]]; then
        value=$(< /proc/sys/net/ipv4/ip_forward)
    else
        value=$(< /proc/sys/net/ipv6/conf/all/forwarding)
    fi
    if [[ $value != 1 ]]; then
        enable_forwarding "$family" ||
            log_throttled "fwd|$family" "[WARN] IPv$family 转发开关未能开启，请检查 /proc/sys/net/ipv$family/ 是否只读"
    fi
    # 三条 hook 跳转必须在位且位于 hook 链首位，否则流量会被前面规则提前跳过。
    # ensure_hook_jump 内部已做 -C 检查，受管链被删除时返回非 0，触发完整同步重建。
    ensure_hook_jump "$cmd" filter FORWARD DNATCFG_FWD || return 1
    ensure_hook_jump "$cmd" nat PREROUTING DNATCFG_PRE || return 1
    ensure_hook_jump "$cmd" nat POSTROUTING DNATCFG_POST || return 1
    if [[ $family == 4 ]]; then
        want_fwd=$last_fwd4 want_pre=$last_pre4 want_post=$last_post4
    else
        want_fwd=$last_fwd6 want_pre=$last_pre6 want_post=$last_post6
    fi
    # 链内容必须与上次同步写下的完全一致：被清空、被插入、被改写成别的规则都能发现。
    # 只比条数会漏掉“条数相同但内容不同”的情况。
    [[ -n $want_fwd && $(chain_fingerprint "$cmd" filter DNATCFG_FWD) == "$want_fwd" ]] || return 1
    [[ -n $want_pre && $(chain_fingerprint "$cmd" nat DNATCFG_PRE) == "$want_pre" ]] || return 1
    [[ -n $want_post && $(chain_fingerprint "$cmd" nat DNATCFG_POST) == "$want_post" ]] || return 1
    # 集合被外部 flush 后成员全丢，ACCEPT 规则再也匹配不到，新连接会被 FORWARD 丢弃。
    # 期望条目数按 (地址,协议,端口) 去重后计算，多个本地端口指向同一目标时不会误判。
    expected=$(awk '{c[$3 ",tcp:" $4]=1; c[$3 ",udp:" $4]=1} END {print length(c)+0}' "$work/entries$family")
    rules=$(ipset list -terse "dnatcfg$family" 2>/dev/null |
        awk '$1 == "Number" && $2 == "of" && $3 == "entries:" {print $4; exit}')
    [[ $rules =~ ^[0-9]+$ ]] || return 1
    (( rules == expected )) || return 1
    return 0
}

# 可选静态源地址映射：DNAT_USE_SNAT 默认 1（固定单出口静态 IP 节点），按目标路由的 src 生成 SNAT 源；
# 多出口/动态 IP 可设 DNAT_USE_SNAT=0 回退 MASQUERADE；路由找不到有效源地址时也自动回退。
generate_snat_map() {
    local family=$1 lport host address rport src addr_key local_addrs=""
    : > "$work/snat$family"
    [[ "${DNAT_USE_SNAT:-1}" == "1" ]] || return 0
    # 每轮取一次本机地址集合用于校验缓存的源地址：公网 IP 变更后旧地址已不属于本机，
    # SNAT --to-source 指向它会静默丢包，必须等下一次路由查询窗口（drift_interval）才纠正。
    local_addrs=$(
        ip -"$family" -o addr show scope global 2>/dev/null |
            awk '{for (i=1; i<=NF; i++) if ($i == "inet" || $i == "inet6") {print $(i+1); break}}' |
            while read -r src; do printf ' %s ' "${src%/*}"; done
    )
    while read -r lport host address rport; do
        addr_key="$family|$address"
        if [[ -n ${snat_cache[$addr_key]+x} ]] && (( sync_cycle % drift_interval != 0 )) &&
            [[ $local_addrs == *" ${snat_cache[$addr_key]} "* ]]; then
            src=${snat_cache[$addr_key]}
        else
            src=$(ip -"$family" route get "$address" 2>/dev/null |
                awk '{for (i=1; i<=NF; i++) if ($i == "src") {print $(i+1); exit}}')
            if [[ $family == 4 ]]; then
                valid_ipv4 "$src" || src=""
            else
                valid_ipv6 "$src" || src=""
            fi
            if [[ -n $src ]]; then
                snat_cache[$addr_key]=$src
            else
                unset 'snat_cache[$addr_key]'
            fi
        fi
        printf '%s %s\n' "$address" "$src" >> "$work/snat$family"
    done < "$work/entries$family"
}

# 探测 --random-fully 是否可用：只查帮助文本没意义（用户态支持不代表内核/xtables 支持），
# 在专用探测链里真实插入一条规则，结果缓存，避免每轮重复探测。
snat_random_fully() {
    local cmd=$1 probe=DNATCFG_PROBE probe_addr=192.0.2.1
    # 探测源地址必须与命令的地址族匹配，否则 ip6tables 会因地址非法直接失败
    [[ $cmd == ip6tables ]] && probe_addr=2001:db8::1
    [[ "${DNAT_RANDOM_FULLY:-1}" == "1" ]] || return 1
    if [[ -z ${random_fully_support[$cmd]+x} ]]; then
        random_fully_support[$cmd]=0
        # 探测链可能残留（上次异常退出或探测中途被杀），先清理再生
        clear_stale_probe "$cmd"
        if "$cmd" -w -t nat -N "$probe" 2>/dev/null; then
            if "$cmd" -w -t nat -A "$probe" -p tcp -m comment --comment dnatcfg-probe \
                -j SNAT --to-source "$probe_addr" --random-fully 2>/dev/null; then
                random_fully_support[$cmd]=1
            fi
            "$cmd" -w -t nat -F "$probe" 2>/dev/null
            "$cmd" -w -t nat -X "$probe" 2>/dev/null
        fi
    fi
    [[ ${random_fully_support[$cmd]} == 1 ]]
}

# 清理探测残留的 nat 链（正常情况下探测后已删除，这里兜底异常退出/被中断的情况）。
clear_stale_probe() {
    local cmd=$1 probe=DNATCFG_PROBE
    "$cmd" -w -t nat -S "$probe" >/dev/null 2>&1 || return 0
    "$cmd" -w -t nat -F "$probe" 2>/dev/null || return 0
    "$cmd" -w -t nat -X "$probe" 2>/dev/null || return 0
}

build_rules() {
    local family=$1 cmd=$2 active_set=$3 lport host address rport proto dst snat_src random_fully
    local filter=$work/filter$family nat=$work/nat$family
    local -A snat_map=()
    local saddr ssrc
    if [[ "${DNAT_USE_SNAT:-1}" == "1" && -f "$work/snat$family" ]]; then
        while read -r saddr ssrc; do
            [ -n "$saddr" ] && snat_map[$saddr]=$ssrc
        done < "$work/snat$family"
    fi
    {
        echo '*filter'
        echo ':DNATCFG_FWD - [0:0]'
        printf '%s\n' "-A DNATCFG_FWD -m conntrack --ctstate DNAT --ctdir ORIGINAL -m set --match-set $active_set dst,dst -j ACCEPT"
        printf '%s\n' "-A DNATCFG_FWD -m conntrack --ctstate DNAT --ctdir REPLY -m set --match-set $active_set src,src -j ACCEPT"
        while read -r lport host address rport; do
            printf '%s\n' "-A DNATCFG_FWD -m conntrack --ctstate RELATED --ctorigdstport $lport --ctreplsrc $address --ctreplsrcport $rport -j ACCEPT"
        done < "$work/entries$family"
        echo COMMIT
    } > "$filter"
    # 每轮只探测一次 --random-fully，不要放在条目循环里重复调用；退役空同步时无需探测
    random_fully=
    if [[ ${retiring_family:-} != "$family" ]]; then
        snat_random_fully "$cmd" && random_fully=" --random-fully"
    fi
    {
        echo '*nat'
        echo ':DNATCFG_PRE - [0:0]'
        echo ':DNATCFG_POST - [0:0]'
        if ! "$cmd" -w -t nat -C PREROUTING -m comment --comment dnatcfg -j DNATCFG_PRE 2>/dev/null; then
            echo '-A PREROUTING -m comment --comment dnatcfg -j DNATCFG_PRE'
        fi
        if ! "$cmd" -w -t nat -C POSTROUTING -m comment --comment dnatcfg -j DNATCFG_POST 2>/dev/null; then
            echo '-A POSTROUTING -m comment --comment dnatcfg -j DNATCFG_POST'
        fi
        while read -r lport host address rport; do
            dst="$address:$rport"
            [[ $family == 6 ]] && dst="[$address]:$rport"
            snat_src=${snat_map[$address]:-}
            for proto in tcp udp; do
                printf '%s\n' "-A DNATCFG_PRE -p $proto --dport $lport -j DNAT --to-destination $dst"
                if [[ -n $snat_src ]]; then
                    printf '%s\n' "-A DNATCFG_POST -p $proto -d $address --dport $rport -m conntrack --ctstate DNAT --ctorigdstport $lport -j SNAT --to-source $snat_src$random_fully"
                else
                    printf '%s\n' "-A DNATCFG_POST -p $proto -d $address --dport $rport -m conntrack --ctstate DNAT --ctorigdstport $lport -j MASQUERADE$random_fully"
                fi
            done
        done < "$work/entries$family"
        echo COMMIT
    } > "$nat"
}

ensure_set() {
    local name=$1 family=$2 details set_type set_family set_maxelem entries num_family
    num_family=4
    [[ $family == inet6 ]] && num_family=6
    # 已存在的集合不重建（ipset create -exist 在参数不一致时会失败），只校验类型/地址族
    if ! ipset list -terse "$name" >/dev/null 2>&1; then
        ipset create "$name" hash:ip,port family "$family" maxelem "${DNAT_MAXELEM:-262144}" || return 1
    fi
    details=$(ipset list -terse "$name") || { log "[ERROR] 无法读取 ipset $name"; return 1; }
    set_type=$(awk '$1 == "Type:" {print $2}' <<< "$details")
    set_family=$(awk '$1 == "Header:" {for (i=1; i<=NF; i++) if ($i == "family") {print $(i+1); exit}}' <<< "$details")
    set_maxelem=$(awk '$1 == "Header:" {for (i=1; i<=NF; i++) if ($i == "maxelem") {print $(i+1); exit}}' <<< "$details")
    if [[ $set_type != hash:ip,port || $set_family != "$family" ]]; then
        log "[ERROR] ipset $name 的类型或地址族不匹配"
        return 1
    fi
    entries=$(wc -l < "$work/entries$num_family" 2>/dev/null || echo 0)
    # 每个转发条目写入 tcp/udp 两个成员，成员数 = entries * 2
    if [[ $set_maxelem =~ ^[0-9]+$ ]] && (( set_maxelem < entries * 4 )); then
        log_throttled "maxelem|$name" "[WARN] ipset $name 的 maxelem ($set_maxelem) 已接近成员数 ($((entries * 2)))，请删除集合后重建以扩大容量"
    fi
}

check_active_references() {
    local name=$1 save=$2 details refs snapshot owned
    details=$(ipset list -terse "$name") || { log "[ERROR] 无法读取 ipset $name"; return 1; }
    refs=$(awk '$1 == "References:" {print $2}' <<< "$details")
    snapshot=$("$save" -t filter) || { log "[ERROR] 无法读取 $save 的 filter 规则"; return 1; }
    owned=$(awk -v name="$name" '$1 == "-A" && $2 == "DNATCFG_FWD" {
        for (i=3; i<NF; i++) if ($i == "--match-set" && $(i+1) == name) count++
    } END {print count+0}' <<< "$snapshot")
    if [[ ! $refs =~ ^[0-9]+$ || $refs != "$owned" ]]; then
        log "[ERROR] ipset $name 被其他规则或集合引用，拒绝修改"
        return 1
    fi
}

set_fingerprint() {
    local snapshot
    snapshot=$(ipset save "$1") || return 1
    # 忽略 create 行（含每次 set 创建随机生成的 initval，swap 后会变化），只对成员条目取指纹
    printf '%s\n' "$snapshot" | awk '$1 == "add"' | LC_ALL=C sort | md5sum | awk '{print $1}'
}

stage_set() {
    local family=$1 stage=$2 details refs lport host address rport
    details=$(ipset list -terse "$stage") || return 1
    refs=$(awk '$1 == "References:" {print $2}' <<< "$details")
    if [[ $refs != 0 ]]; then
        log "[ERROR] 临时 ipset $stage 正被其他规则引用，拒绝修改"
        return 1
    fi
    {
        printf 'flush %s\n' "$stage"
        while read -r lport host address rport; do
            printf 'add %s %s,tcp:%s -exist\n' "$stage" "$address" "$rport"
            printf 'add %s %s,udp:%s -exist\n' "$stage" "$address" "$rport"
        done < "$work/entries$family"
    } > "$work/set$family"
    if (( $(wc -l < "$work/set$family") > 1 )); then
        ipset restore < "$work/set$family"
    else
        # 无条目时仍需清空临时集合，否则切换后仍残留上一次的目标条目
        ipset flush "$stage"
    fi
}

fingerprint() {
    local save=$1 rules
    rules=$("$save") || return 1
    printf '%s\n' "$rules" | grep -E '^:DNATCFG_|^-A DNATCFG_|^-A (FORWARD|PREROUTING|POSTROUTING) .* -j DNATCFG_' | md5sum | awk '{print $1}'
}

clear_legacy() {
    local cmd=$1 table chain num output
    for table in nat filter; do
        if [[ $table == nat ]]; then
            set -- PREROUTING POSTROUTING
        else
            set -- FORWARD
        fi
        for chain in "$@"; do
            while :; do
                output=$("$cmd" -w -t "$table" -L "$chain" -n --line-numbers) || return 1
                num=$(awk '/\/\* dnat_rule \*\// {print $1; exit}' <<< "$output")
                [[ -n $num ]] || break
                "$cmd" -w -t "$table" -D "$chain" "$num" || return 1
            done
        done
    done
}

save_cache() {
    local family=$1 lport host address rport file port keep=" "
    while read -r lport host address rport; do
        if [[ ! -f $base/$lport.v$family || $(<"$base/$lport.v$family") != "$host $address" ]]; then
            if ! printf '%s %s\n' "$host" "$address" > "$work/cache$family" ||
                ! mv -f "$work/cache$family" "$base/$lport.v$family"; then
                log "[ERROR] IPv$family 缓存写入失败"
                return 1
            fi
        fi
        keep+="$lport "
    done < "$work/entries$family"
    for file in "$base"/*.v"$family"; do
        [[ -e $file || -L $file ]] || continue
        port=${file##*/}
        port=${port%.v"$family"}
        [[ $port =~ ^[0-9]+$ ]] || continue
        if [[ $keep != *" $port "* ]]; then
            rm -f "$file" || { log "[ERROR] 无法清理缓存 $file"; return 1; }
        fi
    done
}

# 跳转必须位于 hook 链第 1 位且只有一条（前面一旦被插入 RETURN/DROP/ACCEPT，或重复出现多条，
# 中转流量会被提前跳过/重复匹配）；restore 文件不支持 -I，所以单独处理。
# 返回非 0 表示受管链不存在或插入失败。
ensure_hook_jump() {
    local cmd=$1 table=$2 hook=$3 chain=$4 snapshot first num
    local want="-A $hook -m comment --comment dnatcfg -j $chain"
    local -a spec=(-m comment --comment dnatcfg -j "$chain")
    # 链被外部删除时不在这里报错，由调用方走完整同步重建
    "$cmd" -w -t "$table" -S "$chain" >/dev/null 2>&1 || return 1
    snapshot=$("$cmd" -w -t "$table" -S "$hook" 2>/dev/null) || return 1
    first=$(awk '$1 == "-A" {print; exit}' <<< "$snapshot")
    # 稳态：首条就是本服务那条无附加条件的跳转，且整链没有第二条跳向受管链的规则
    if [[ $first == "$want" ]] &&
        [[ $(grep -c -- "-j $chain\$" <<< "$snapshot") == 1 ]]; then
        return 0
    fi
    # 删掉所有跳向受管链的规则（含外部加的无注释/带条件的重复项），再插回第 1 位
    while :; do
        num=$(awk -v chain="$chain" '
            $1 == "-A" {
                n++
                if ($(NF - 1) == "-j" && $NF == chain) { print n; exit }
            }' <<< "$snapshot")
        [[ -n $num ]] || break
        "$cmd" -w -t "$table" -D "$hook" "$num" || return 1
        snapshot=$("$cmd" -w -t "$table" -S "$hook" 2>/dev/null) || return 1
    done
    "$cmd" -w -t "$table" -I "$hook" 1 "${spec[@]}" 2>/dev/null || return 1
    return 0
}

ensure_forward_jump() {
    ensure_hook_jump "$1" filter FORWARD DNATCFG_FWD
}

# 可选 TCP MSS clamping（默认开启，DNAT_MSS_CLAMP=0 可关闭），避免隧道/PPPoE 下的 PMTU 黑洞。
# 只作用于经 DNAT 的转发连接，避免影响节点上其它转发（Docker/其它代理）流量。
ensure_mss_clamp() {
    local cmd=$1 family=$2 snapshot first enabled=1
    local -a spec=(-p tcp --tcp-flags SYN,RST SYN -m conntrack --ctstate DNAT -m comment --comment dnatcfg-mss -j TCPMSS --clamp-mss-to-pmtu)
    local -a legacy=(-p tcp --tcp-flags SYN,RST SYN -m comment --comment dnatcfg-mss -j TCPMSS --clamp-mss-to-pmtu)
    local want='-A FORWARD -p tcp -m tcp --tcp-flags SYN,RST SYN -m conntrack --ctstate DNAT -m comment --comment dnatcfg-mss -j TCPMSS --clamp-mss-to-pmtu'
    local want_legacy='-A FORWARD -p tcp -m tcp --tcp-flags SYN,RST SYN -m comment --comment dnatcfg-mss -j TCPMSS --clamp-mss-to-pmtu'
    [[ "${DNAT_MSS_CLAMP:-1}" == "1" ]] || enabled=0
    # 该地址族被停用/退役时强制移除本服务留下的 MSS clamping 规则
    [[ ${3:-0} == 1 ]] && enabled=0
    snapshot=$("$cmd" -w -t mangle -S FORWARD 2>/dev/null) || snapshot=
    first=$(awk '$1 == "-A" {print; exit}' <<< "$snapshot")
    # 稳态只看“本服务那条规则”本身，不看注释关键词总数：
    # 别人若写了同样注释但匹配条件不同的规则，既不该被删，也不该让本服务每轮删插一次（计数器会归零）。
    if (( enabled )); then
        [[ $first == "$want" ]] && [[ $(grep -Fxc -- "$want" <<< "$snapshot") == 1 ]] && return 0
    else
        # 关闭状态：本服务的规则（含旧版写法）一条都不该在
        ! grep -Fq -- "$want" <<< "$snapshot" && ! grep -Fq -- "$want_legacy" <<< "$snapshot" && return 0
    fi
    # 只删与本服务规则完全一致的副本（含旧版未限定 ctstate 的写法），不动别人的规则
    while "$cmd" -w -t mangle -C FORWARD "${legacy[@]}" 2>/dev/null; do
        "$cmd" -w -t mangle -D FORWARD "${legacy[@]}" 2>/dev/null || break
    done
    while "$cmd" -w -t mangle -C FORWARD "${spec[@]}" 2>/dev/null; do
        "$cmd" -w -t mangle -D FORWARD "${spec[@]}" 2>/dev/null || break
    done
    (( enabled )) || return 0
    if ! "$cmd" -w -t mangle -I FORWARD 1 "${spec[@]}" 2>/dev/null; then
        log_throttled "mss|$cmd" "[WARN] 无法添加 IPv$family TCPMSS clamping 规则（内核可能不支持）"
    fi
    return 0
}

sync_family() {
    local family=$1 cmd save restore desired live old_digest old_live snapshot
    local active stage set_family set_live old_set retiring=0
    [[ ${retiring_family:-} == "$family" ]] && retiring=1
    if [[ $family == 4 ]]; then
        cmd=iptables; save=iptables-save; restore=iptables-restore
        old_digest=$last_desired4; old_live=$last_live4
        active=dnatcfg4; stage=dnatcfg4_stg; set_family=inet; old_set=$last_set4
    else
        cmd=ip6tables; save=ip6tables-save; restore=ip6tables-restore
        old_digest=$last_desired6; old_live=$last_live6
        active=dnatcfg6; stage=dnatcfg6_stg; set_family=inet6; old_set=$last_set6
    fi
    if (( retiring )); then
        : > "$work/snat$family"
    else
        generate_snat_map "$family"
    fi
    desired=$(cat "$work/entries$family" "$work/snat$family" | md5sum | awk '{print $1}')
    # 配置与 DNS 结果未变化时，非漂移检查周期直接跳过 ipset/iptables-save 指纹计算；
    # 受管链/跳转被外部删除时 ensure_forwarding_state 会失败，此时改走完整同步重建。
    # 退役空同步不走转发开关与自愈检查，只负责把遗留规则/缓存清掉。
    if [[ $desired == "$old_digest" ]] && (( sync_cycle % drift_interval != 0 )) &&
        { (( retiring )) || ensure_forwarding_state "$cmd" "$family"; }; then
        ensure_mss_clamp "$cmd" "$family" "$retiring"
        save_cache "$family"
        return $?
    fi
    if ! ensure_set "$active" "$set_family" || ! ensure_set "$stage" "$set_family"; then
        log_throttled "ipset|$family" "[ERROR] IPv$family ipset 初始化失败，保留旧规则"
        return 1
    fi
    check_active_references "$active" "$save" || return 1
    live=$(fingerprint "$save") || { log "[ERROR] 无法读取 IPv$family 规则"; return 1; }
    set_live=$(set_fingerprint "$active") || { log "[ERROR] 无法读取 ipset $active"; return 1; }
    if [[ $desired == "$old_digest" && $live == "$old_live" && $set_live == "$old_set" ]] &&
        { (( retiring )) || ensure_forwarding_state "$cmd" "$family"; }; then
        ensure_mss_clamp "$cmd" "$family" "$retiring"
        save_cache "$family"
        return $?
    fi
    if (( ! retiring )); then
        enable_forwarding "$family" || { log "[ERROR] IPv$family 转发初始化失败"; return 1; }
    fi
    stage_set "$family" "$stage" || { log "[ERROR] IPv$family ipset 构建失败，保留旧规则"; return 1; }
    build_rules "$family" "$cmd" "$active"
    if ! "$restore" -w --test --noflush < "$work/filter$family" ||
        ! "$restore" -w --test --noflush < "$work/nat$family"; then
        log "[ERROR] IPv$family 规则检查失败，保留旧规则"
        return 1
    fi

    # 仅保存本服务的 filter 链，NAT 更新失败时回滚它。
    snapshot=$("$save" -t filter) || { log "[ERROR] 无法备份 IPv$family FORWARD 链"; return 1; }
    {
        echo '*filter'
        echo ':DNATCFG_FWD - [0:0]'
        grep '^-A DNATCFG_FWD ' <<< "$snapshot" || true
        echo COMMIT
    } > "$work/rollback$family"
    if ! "$restore" -w --noflush < "$work/filter$family" || ! ensure_forward_jump "$cmd"; then
        log "[ERROR] IPv$family FORWARD 更新失败，回滚 FORWARD 链"
        "$restore" -w --noflush < "$work/rollback$family" || log "[CRITICAL] IPv$family FORWARD 回滚失败，请立即检查规则"
        return 1
    fi
    if ! ipset swap "$stage" "$active"; then
        log "[ERROR] IPv$family ipset 切换失败，回滚 FORWARD 链"
        "$restore" -w --noflush < "$work/rollback$family" || log "[CRITICAL] IPv$family FORWARD 回滚失败，请立即检查规则"
        return 1
    fi
    if ! "$restore" -w --noflush < "$work/nat$family"; then
        log "[ERROR] IPv$family NAT 更新失败，回滚 ipset 和 FORWARD 链"
        ipset swap "$stage" "$active" || log "[CRITICAL] IPv$family ipset 回滚失败，请立即检查规则"
        "$restore" -w --noflush < "$work/rollback$family" || log "[CRITICAL] IPv$family FORWARD 回滚失败，请立即检查规则"
        return 1
    fi
    # restore --noflush 只在跳转缺失时补规则，无法把被挤到后面的跳转挪回首位，这里统一校正
    ensure_hook_jump "$cmd" nat PREROUTING DNATCFG_PRE ||
        log "[WARN] IPv$family PREROUTING 跳转位置校正失败，请手动检查规则"
    ensure_hook_jump "$cmd" nat POSTROUTING DNATCFG_POST ||
        log "[WARN] IPv$family POSTROUTING 跳转位置校正失败，请手动检查规则"
    ensure_mss_clamp "$cmd" "$family" "$retiring"
    clear_legacy "$cmd" || { log "[ERROR] IPv$family 旧规则清理失败，将重试"; return 1; }
    clear_stale_probe "$cmd"
    save_cache "$family" || log "[WARN] IPv$family 缓存保存失败，下一轮将重试"
    live=$(fingerprint "$save") || { log "[ERROR] 无法读取 IPv$family 规则"; return 1; }
    set_live=$(set_fingerprint "$active") || { log "[ERROR] 无法读取 ipset $active"; return 1; }
    last_fwd_fp=$(chain_fingerprint "$cmd" filter DNATCFG_FWD)
    last_pre_fp=$(chain_fingerprint "$cmd" nat DNATCFG_PRE)
    last_post_fp=$(chain_fingerprint "$cmd" nat DNATCFG_POST)
    if [[ $family == 4 ]]; then
        last_desired4=$desired; last_live4=$live; last_set4=$set_live
        last_fwd4=$last_fwd_fp; last_pre4=$last_pre_fp; last_post4=$last_post_fp
    else
        last_desired6=$desired; last_live6=$live; last_set6=$set_live
        last_fwd6=$last_fwd_fp; last_pre6=$last_pre_fp; last_post6=$last_post_fp
    fi
    if (( retiring )); then
        log "[INFO] IPv$family 遗留规则已清理（该地址族当前不可用）"
    else
        log "[INFO] IPv$family 规则同步完成"
    fi
}

# 地址族由可用变为不可用（例如拔掉 IPv6、或在 env 中设置 DNAT_IPV6=0）时，
# 清理该族遗留的 DNAT 规则与解析缓存；从未启用过该族或内核不支持该族时直接跳过。
retire_disabled_family() {
    local family=$1 cmd save
    if [[ $family == 4 ]]; then
        cmd=iptables; save=iptables-save
    else
        cmd=ip6tables; save=ip6tables-save
    fi
    command -v "$cmd" >/dev/null 2>&1 && command -v "$save" >/dev/null 2>&1 || return 0
    "$cmd" -w -t nat -S DNATCFG_PRE >/dev/null 2>&1 || return 0
    : > "$work/entries$family"
    : > "$work/snat$family"
    retiring_family=$family
    sync_family "$family"
    retiring_family=
}

cleanup() {
    [[ -n ${work:-} && -d $work ]] || return 0
    rm -f "$work"/dig4_*.out "$work"/dig4_*.rc "$work"/dig6_*.out "$work"/dig6_*.rc
    rm -f "$work/config" "$work/entries4" "$work/entries6" "$work/filter4" "$work/filter6" \
        "$work/nat4" "$work/nat6" "$work/rollback4" "$work/rollback6" "$work/cache4" "$work/cache6" \
        "$work/set4" "$work/set6" "$work/snat4" "$work/snat6"
    rmdir "$work" || log "[WARN] 无法删除临时目录 $work"
    work=
}
trap cleanup EXIT
# 退出时顺手杀掉后台 sleep，避免留下一个空等到周期结束的孤儿进程
sleep_pid=''
trap '[[ -n $sleep_pid ]] && kill "$sleep_pid" 2>/dev/null; exit 0' INT TERM

last_desired4='' last_desired6='' last_live4='' last_live6='' last_set4='' last_set6=''
last_fwd4='' last_fwd6='' last_pre4='' last_pre6='' last_post4='' last_post6=''
drift_interval="${DNAT_DRIFT_INTERVAL:-10}"
[[ $drift_interval =~ ^[1-9][0-9]{0,3}$ ]] || drift_interval=10
sync_interval="${DNAT_SYNC_INTERVAL:-60}"
[[ $sync_interval =~ ^[1-9][0-9]{0,5}$ ]] || sync_interval=60
sync_cycle=0
while :; do
    sync_cycle=$((sync_cycle + 1))
    dig_mem_cache=()
    dig_mem_rc=()
    work=$(mktemp -d "$base/.dnat.XXXXXX") || { log "[ERROR] 无法创建临时目录"; exit 1; }
    if load_config_path && read_config; then
        enabled4=0 enabled6=0
        family_enabled 4 && enabled4=1
        family_enabled 6 && enabled6=1
        if (( ! enabled4 && ! enabled6 )); then
            log_throttled "family|none" "[WARN] 未检测到可用的 IPv4/IPv6 出口，暂停规则同步"
        fi
        # 双栈时并发平分，单栈时该族独享总并发上限
        if (( enabled4 && enabled6 )); then
            per_family_concurrency=$(( (dns_concurrency + 1) / 2 ))
            (( per_family_concurrency < 1 )) && per_family_concurrency=1
        else
            per_family_concurrency=$dns_concurrency
        fi
        pf4='' pf6=''
        if (( enabled4 )); then
            ( trap - EXIT; prefetch_family_dns 4 "$per_family_concurrency" ) &
            pf4=$!
        fi
        if (( enabled6 )); then
            ( trap - EXIT; prefetch_family_dns 6 "$per_family_concurrency" ) &
            pf6=$!
        fi
        [[ -n $pf4 ]] && wait "$pf4" 2>/dev/null || true
        [[ -n $pf6 ]] && wait "$pf6" 2>/dev/null || true
        if (( enabled4 )); then
            if prepare_family 4; then sync_family 4 || true; fi
        else
            retire_disabled_family 4 || true
        fi
        if (( enabled6 )); then
            if prepare_family 6; then sync_family 6 || true; fi
        else
            retire_disabled_family 6 || true
        fi
    fi
    cleanup
    # 用后台 sleep + wait 代替前台 sleep：bash 在前台命令阻塞时不会立刻处理 TERM/INT 的 trap，
    # 而 wait 可被信号立即打断，systemctl stop 才不会卡到整个同步周期结束。
    sleep "$sync_interval" &
    sleep_pid=$!
    wait "$sleep_pid" 2>/dev/null
    sleep_pid=''
done
SERVICE
    if ! bash -n "$service_tmp" || ! chmod 755 "$service_tmp" || ! mv -f "$service_tmp" /usr/local/bin/dnat.sh; then
        rm -f "$service_tmp"
        return 1
    fi
    unit_tmp=$(mktemp /lib/systemd/system/.dnat.service.XXXXXX) || return 1
    cat > "$unit_tmp" <<'UNIT' || { rm -f "$unit_tmp"; return 1; }
[Unit]
Description=Dynamic DNAT
Wants=network-online.target
After=network-online.target

[Service]
EnvironmentFile=-/etc/dnat/env
ExecStart=/bin/bash /usr/local/bin/dnat.sh
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
UNIT
    if ! chmod 644 "$unit_tmp" || ! mv -f "$unit_tmp" /lib/systemd/system/dnat.service; then
        rm -f "$unit_tmp"
        return 1
    fi
    if ! systemctl daemon-reload || ! systemctl enable dnat || ! systemctl restart dnat ||
        ! systemctl is-active --quiet dnat; then
        echo "服务启动失败，请运行 journalctl -u dnat -n 100 查看详情" >&2
        return 1
    fi
    echo -e "${red}服务已启动；规则应用结果请查看 journalctl -u dnat -f${black}"
}

write_config() {
    local port=$1 entry=${2:-} target tmp
    target=$(readlink -f "$conf") || return 1
    [ -f "$target" ] || return 1
    backup_file_once "$target"
    tmp=$(mktemp "${target}.XXXXXX") || return 1
    if ! cp -p "$target" "$tmp" ||
        # 删除条件与 read_config 的解析保持一致（解析时会去掉空白字符并忽略前导零），
        # 否则 `10001 > 1.2.3.4:80` 这类写法在 rmDnat 后仍会残留并继续转发。
        ! sed -i -E "/^[[:space:]]*0*${port}[[:space:]]*>/d" "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    if [[ -n $entry ]]; then
        if [[ -n $(tail -c1 "$tmp") ]]; then echo >> "$tmp"; fi
        if ! printf '%s\n' "$entry" >> "$tmp"; then
            rm -f "$tmp"
            return 1
        fi
    fi
    if ! mv -f "$tmp" "$target"; then
        rm -f "$tmp"
        return 1
    fi
}

valid_input_host() {
    local host=$1
    [[ $host == \[*\] ]] && host=${host:1:${#host}-2}
    valid_host "$host"
}

# 返回 0 表示有对外监听，1 表示没有，2 表示 ss 读取失败；回环地址不会被 DNAT 截走，忽略。
port_listened() {
    local out
    if [[ -n ${listen_snapshot:-} ]]; then
        out=$listen_snapshot
    else
        out=$(ss -lntu) || return 2
    fi
    # 快照为空（ss 无输出或读取异常）时按读取失败处理，避免把“读不到”当成“没监听”
    [[ -n ${out//[[:space:]]/} ]] || return 2
    # 按最后一个冒号切分端口并数值比较，避免 :80 与 :8080 之类的子串误匹配
    # 本地地址列由表头里的 Local 列决定（旧版 iproute2 不输出 Netid 列时列号不同）
    awk -v want="$1" '
        col == 0 {
            for (i = 1; i <= NF; i++) if ($i == "Local") { col = i; break }
            if (col) next
        }
        {
            if (col) addr = $(col); else addr = $5
            idx = 0
            for (i = length(addr); i > 0; i--) {
                if (substr(addr, i, 1) == ":") { idx = i; break }
            }
            if (!idx) next
            port = substr(addr, idx + 1)
            if (port !~ /^[0-9]+$/ || port + 0 != want + 0) next
            host = substr(addr, 1, idx - 1)
            if (host ~ /^127\./ || host == "[::1]" || host == "::1") next
            found = 1
            exit
        }
        END {exit !found}
    ' <<< "$out"
}

# 从 sshd 的实际配置读取端口，读取失败时回退到 22。
ssh_ports() {
    local ports
    ports=$(sshd -T 2>/dev/null | awk '$1 == "port" {print $2}') || true
    printf '%s\n' "${ports:-22}"
}

addDnat() {
    local lport rport rhost ssh_port rc
    load_config_path || return 1
    read -r -p "本地端口号: " lport
    read -r -p "远程端口号: " rport
    read -r -p "目标域名/IP: " rhost
    if ! valid_port "$lport" || ! valid_port "$rport" || ! valid_input_host "$rhost"; then
        echo "端口或目标无效" >&2
        return 1
    fi
    lport=$((10#$lport))
    rport=$((10#$rport))
    # 转发在 PREROUTING 生效，本机同端口的服务会被截走，因此需要检查。
    while read -r ssh_port; do
        if [[ $lport == "$ssh_port" ]]; then
            echo "不能转发 SSH 端口 ${ssh_port}，否则会导致本机无法远程登录" >&2
            return 1
        fi
    done < <(ssh_ports)
    rc=0
    port_listened "$lport" || rc=$?
    if ((rc == 2)); then
        echo "无法读取本机端口占用情况（ss 失败）" >&2
        return 1
    fi
    if ((rc == 0)); then
        echo "本机端口 $lport 正在对外监听，DNAT 会截走该端口流量；请先停止本地监听或更换端口后再添加" >&2
        return 1
    fi
    write_config "$lport" "$lport>$rhost:$rport" || {
        echo "保存配置失败" >&2
        return 1
    }
    echo "已添加: $lport>$rhost:$rport"
    setupService
}

rmDnat() {
    local lport
    load_config_path || return 1
    read -r -p "要删除的本地端口号: " lport
    if ! valid_port "$lport"; then
        echo "端口无效" >&2
        return 1
    fi
    lport=$((10#$lport))
    write_config "$lport" || { echo "保存配置失败" >&2; return 1; }
    rm -f "$base/$lport.v4" "$base/$lport.v6" || return 1
    setupService
}

setConfigPath() {
    local path tmp confirm
    load_config_path || return 1
    echo "当前配置文件: $conf"
    echo "需要输入绝对路径，比如: /root/ag/conf/default/dnatconf"
    read -r -p "配置文件绝对路径（留空恢复 /etc/dnat/conf）: " path
    [[ -n $path ]] || path=$base/conf
    if [[ $path != /* || $path == *$'\r'* || ! -f $path || ! -r $path ]]; then
        echo "请输入已存在且可读取的文件绝对路径: $path" >&2
        return 1
    fi
    if [[ $path -ef $base/config-path || $path -ef $base/service.lock ]]; then
        echo "不能将服务内部文件作为转发配置: $path" >&2
        return 1
    fi
    echo "切换后将按 $path 更新转发规则；如果文件为空，将清空现有转发。"
    read -r -p "确认切换？[y/N]: " confirm
    [[ $confirm == [yY] ]] || { echo "已取消"; return 0; }
    backup_file_once "$base/config-path"
    tmp=$(mktemp "$base/.config-path.XXXXXX") || return 1
    if ! printf '%s\n' "$path" > "$tmp" || ! mv -f "$tmp" "$base/config-path"; then
        rm -f "$tmp"
        echo "保存配置文件路径失败" >&2
        return 1
    fi
    conf=$path
    if ! setupService; then
        echo "路径已保存，但服务刷新失败；请检查服务状态并重试。" >&2
        return 1
    fi
    echo "配置文件路径已设置为: $conf"
}

init_dependency || exit 1
clear
echo -e "${red}>>> iptables DNAT 管理脚本 <<<${black}"
echo "当前配置文件: $conf"
select todo in 增加转发规则 删除转发规则 强制刷新服务 查看iptables配置 设置配置文件路径 查看ipset配置; do
    case $todo in
        增加转发规则) addDnat ;;
        删除转发规则) rmDnat ;;
        强制刷新服务) setupService ;;
        设置配置文件路径) setConfigPath ;;
        查看ipset配置)
            for set_name in dnatcfg4 dnatcfg6; do
                if ipset list -terse "$set_name" >/dev/null 2>&1; then
                    ipset list "$set_name"
                else
                    echo "--- ipset $set_name 不存在或不可用，已跳过 ---"
                fi
            done
            ;;
        查看iptables配置)
            for cmd in iptables ip6tables; do
                if ! "$cmd" -w -t nat -L -n >/dev/null 2>&1; then
                    echo "--- $cmd 不可用，已跳过 ---"
                    continue
                fi
                echo "--- $cmd NAT ---"
                "$cmd" -w -t nat -L -n --line-numbers
                echo "--- $cmd FORWARD ---"
                "$cmd" -w -L FORWARD -n --line-numbers
            done
            ;;
        *) exit ;;
    esac
done
