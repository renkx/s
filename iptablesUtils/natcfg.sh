#!/bin/bash

red="\033[31m"
black="\033[0m"
base=/etc/dnat

[[ $EUID -eq 0 ]] || { echo "Error: 必须以 root 运行" >&2; exit 1; }
mkdir -p "$base" || exit 1

valid_ipv4() {
    local a b c d part
    [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    IFS=. read -r a b c d <<< "$1"
    for part in "$a" "$b" "$c" "$d"; do
        ((10#$part <= 255)) || return 1
    done
}

valid_host() {
    local host=$1
    if [[ $host == *:* ]]; then
        [[ $host =~ ^[0-9a-fA-F:.]+$ ]] && getent hosts "$host" >/dev/null 2>&1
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

init_dependency() {
    local missing=() command
    for command in dig getent ip ipset iptables ip6tables iptables-save ip6tables-save iptables-restore ip6tables-restore flock; do
        command -v "$command" >/dev/null 2>&1 || missing+=("$command")
    done
    if ((${#missing[@]})); then
        echo "缺少命令: ${missing[*]}，正在安装依赖..."
        command -v apt-get >/dev/null 2>&1 || { echo "请手动安装 dnsutils、iproute2、ipset、iptables 和 util-linux" >&2; return 1; }
        DEBIAN_FRONTEND=noninteractive apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y dnsutils iproute2 ipset iptables util-linux || return 1
        for command in "${missing[@]}"; do
            command -v "$command" >/dev/null 2>&1 || { echo "仍缺少命令: $command" >&2; return 1; }
        done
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
    declare -f valid_ipv4 valid_host load_config_path port_listened ssh_ports >> "$service_tmp" || { rm -f "$service_tmp"; return 1; }
    cat >> "$service_tmp" <<'SERVICE' || { rm -f "$service_tmp"; return 1; }
exec 9>"$base/service.lock" || exit 1
flock -n 9 || { echo "[ERROR] 另一个 dnat 服务正在运行" >&2; exit 1; }

log() { echo "[$(date '+%F %T')] $*" >&2; }

valid_port() {
    [[ $1 =~ ^[0-9]{1,5}$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535))
}

# 输出通过校验的端口、目标和端口；格式错误时保留现有规则。
read_config() {
    local line lport target host rport rc seen=" "
    if [[ ! -f $conf || ! -r $conf ]]; then
        log "[ERROR] 配置文件不存在或不可读取: ${conf}；保留现有规则"
        return 1
    fi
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
        if printf '%s\n' "$(ssh_ports)" | grep -qx "$lport"; then
            log "[WARN] 本地端口 ${lport} 是 SSH 端口，已跳过转发: ${line}"
            continue
        fi
        rc=0
        port_listened "$lport" || rc=$?
        if ((rc == 2)); then
            log "[ERROR] 无法读取本机端口占用情况；保留现有规则"
            return 1
        fi
        if ((rc == 0)); then
            log "[WARN] 本地端口 ${lport} 正在对外监听，已跳过转发: ${line}"
            continue
        fi
        seen+="$lport "
        printf '%s %s %s\n' "$lport" "$host" "$rport" >> "$work/config"
    done < "$conf"
}

# 结果通过全局变量返回：0 有地址，1 无该地址族记录，2 暂时失败且无缓存。
resolve() {
    local host=$1 family=$2 port=$3 type output status addresses cached_host cached_ip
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
    if output=$(dig +time=1 +tries=1 +noall +comments +answer "$host" "$type" 2>&1); then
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
            return 1
        fi
    fi
    if [[ -n $cached_ip ]]; then
        log "[WARN] $host 的 $type 解析失败，使用该域名的缓存 $cached_ip"
        result=$cached_ip
        return 0
    fi
    log "[WARN] $host 的 $type 解析失败且没有匹配的缓存，暂停该目标的 IPv$family 转发"
    return 2
}

prepare_family() {
    local family=$1 lport host rport rc
    : > "$work/entries$family"
    while read -r lport host rport; do
        resolve "$host" "$family" "$lport"
        rc=$?
        ((rc != 0)) && continue
        if [[ $family == 4 ]]; then
            valid_ipv4 "$result" || { log "[ERROR] 无效 IPv4 地址: $result"; return 1; }
        else
            [[ $result =~ ^[0-9a-fA-F:.]+$ ]] || { log "[ERROR] 无效 IPv6 地址: $result"; return 1; }
        fi
        printf '%s %s %s %s\n' "$lport" "$host" "$result" "$rport" >> "$work/entries$family"
    done < "$work/config"
}

enable_forwarding() {
    local family=$1 lport host address rport route iface ra forwarding
    if [[ $family == 4 && -s $work/entries4 ]]; then
        [[ $(sysctl -n net.ipv4.ip_forward) == 1 ]] || sysctl -w net.ipv4.ip_forward=1 >/dev/null || return 1
    elif [[ $family == 6 && -s $work/entries6 ]]; then
        forwarding=$(sysctl -n net.ipv6.conf.all.forwarding) || return 1
        while read -r lport host address rport; do
            route=$(ip -6 route get "$address" 2>/dev/null) || {
                log "[WARN] IPv6 目标 $address 没有可用路由"
                return 1
            }
            iface=$(awk '{for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); exit}}' <<< "$route")
            [[ -n $iface && -r /proc/sys/net/ipv6/conf/$iface/accept_ra ]] || return 1
            read -r ra < "/proc/sys/net/ipv6/conf/$iface/accept_ra"
            if [[ $forwarding != 1 && $ra == 1 ]]; then
                echo 2 > "/proc/sys/net/ipv6/conf/$iface/accept_ra" || return 1
                log "[INFO] 保留 $iface 的 IPv6 RA 接收能力 (accept_ra=2)"
            fi
        done < "$work/entries6"
        [[ $forwarding == 1 ]] || sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null || return 1
    fi
}

build_rules() {
    local family=$1 cmd=$2 active_set=$3 lport host address rport proto dst
    local filter=$work/filter$family nat=$work/nat$family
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
            for proto in tcp udp; do
                printf '%s\n' "-A DNATCFG_PRE -p $proto --dport $lport -j DNAT --to-destination $dst"
                printf '%s\n' "-A DNATCFG_POST -p $proto -d $address --dport $rport -m conntrack --ctstate DNAT --ctorigdstport $lport -j MASQUERADE"
            done
        done < "$work/entries$family"
        echo COMMIT
    } > "$nat"
}

ensure_set() {
    local name=$1 family=$2 details set_type set_family
    ipset create "$name" hash:ip,port family "$family" -exist || return 1
    details=$(ipset list -terse "$name") || { log "[ERROR] 无法读取 ipset $name"; return 1; }
    set_type=$(awk '$1 == "Type:" {print $2}' <<< "$details")
    set_family=$(awk '$1 == "Header:" {for (i=1; i<=NF; i++) if ($i == "family") {print $(i+1); exit}}' <<< "$details")
    if [[ $set_type != hash:ip,port || $set_family != "$family" ]]; then
        log "[ERROR] ipset $name 的类型或地址族不匹配"
        return 1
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
    printf '%s\n' "$snapshot" | LC_ALL=C sort | md5sum | awk '{print $1}'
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
    ipset restore < "$work/set$family"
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

# 跳转必须插入到 FORWARD 第 1 位，避免被前面的 DROP 规则挡住；restore 文件不支持 -I，所以单独处理。
ensure_forward_jump() {
    local cmd=$1
    if ! "$cmd" -w -C FORWARD -m comment --comment dnatcfg -j DNATCFG_FWD 2>/dev/null; then
        "$cmd" -w -I FORWARD 1 -m comment --comment dnatcfg -j DNATCFG_FWD
    fi
}

sync_family() {
    local family=$1 cmd save restore desired live old_digest old_live snapshot
    local active stage set_family set_live old_set
    if [[ $family == 4 ]]; then
        cmd=iptables; save=iptables-save; restore=iptables-restore
        old_digest=$last_desired4; old_live=$last_live4
        active=dnatcfg4; stage=dnatcfg4_stg; set_family=inet; old_set=$last_set4
    else
        cmd=ip6tables; save=ip6tables-save; restore=ip6tables-restore
        old_digest=$last_desired6; old_live=$last_live6
        active=dnatcfg6; stage=dnatcfg6_stg; set_family=inet6; old_set=$last_set6
    fi
    if ! ensure_set "$active" "$set_family" || ! ensure_set "$stage" "$set_family"; then
        log "[ERROR] IPv$family ipset 初始化失败，保留旧规则"
        return 1
    fi
    check_active_references "$active" "$save" || return 1
    desired=$(md5sum "$work/entries$family" | awk '{print $1}')
    live=$(fingerprint "$save") || { log "[ERROR] 无法读取 IPv$family 规则"; return 1; }
    set_live=$(set_fingerprint "$active") || { log "[ERROR] 无法读取 ipset $active"; return 1; }
    if [[ $desired == "$old_digest" && $live == "$old_live" && $set_live == "$old_set" ]]; then
        save_cache "$family"
        return $?
    fi
    enable_forwarding "$family" || { log "[ERROR] IPv$family 转发初始化失败"; return 1; }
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
    clear_legacy "$cmd" || { log "[ERROR] IPv$family 旧规则清理失败，将重试"; return 1; }
    save_cache "$family" || log "[WARN] IPv$family 缓存保存失败，下一轮将重试"
    live=$(fingerprint "$save") || { log "[ERROR] 无法读取 IPv$family 规则"; return 1; }
    set_live=$(set_fingerprint "$active") || { log "[ERROR] 无法读取 ipset $active"; return 1; }
    if [[ $family == 4 ]]; then
        last_desired4=$desired; last_live4=$live; last_set4=$set_live
    else
        last_desired6=$desired; last_live6=$live; last_set6=$set_live
    fi
    log "[INFO] IPv$family 规则同步完成"
}

cleanup() {
    [[ -n ${work:-} && -d $work ]] || return 0
    rm -f "$work/config" "$work/entries4" "$work/entries6" "$work/filter4" "$work/filter6" \
        "$work/nat4" "$work/nat6" "$work/rollback4" "$work/rollback6" "$work/cache4" "$work/cache6" \
        "$work/set4" "$work/set6"
    rmdir "$work" || log "[WARN] 无法删除临时目录 $work"
    work=
}
trap cleanup EXIT
trap 'exit 0' INT TERM

last_desired4='' last_desired6='' last_live4='' last_live6='' last_set4='' last_set6=''
while :; do
    work=$(mktemp -d "$base/.dnat.XXXXXX") || { log "[ERROR] 无法创建临时目录"; exit 1; }
    if load_config_path && read_config; then
        if prepare_family 4; then sync_family 4 || true; fi
        if prepare_family 6; then sync_family 6 || true; fi
    fi
    cleanup
    sleep 60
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
    tmp=$(mktemp "${target}.XXXXXX") || return 1
    if ! cp -p "$target" "$tmp" || ! sed -i "/^$port>.*/d" "$tmp"; then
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
    out=$(ss -lntu) || return 2
    awk -v p=":$1" '$5 ~ p"$" && $5 !~ /^(127\.|\[::1\])/ {found=1} END {exit !found}' <<< "$out"
}

# 从 sshd 的实际配置读取端口，读取失败时回退到 22。
ssh_ports() {
    local ports
    ports=$(sshd -T 2>/dev/null | awk '$1 == "port" {print $2}') || true
    printf '%s\n' "${ports:-22}"
}

addDnat() {
    local lport rport rhost confirm ssh_port rc
    load_config_path || return 1
    read -r -p "本地端口号: " lport
    read -r -p "远程端口号: " rport
    read -r -p "目标域名/IP: " rhost
    if [[ ! $lport =~ ^[0-9]{1,5}$ || ! $rport =~ ^[0-9]{1,5}$ ]] ||
        ((10#$lport < 1 || 10#$lport > 65535 || 10#$rport < 1 || 10#$rport > 65535)) ||
        ! valid_input_host "$rhost"; then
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
        read -r -p "本机已有端口 $lport 在对外监听，转发会影响它，确认继续？[y/N]: " confirm
        [[ $confirm == [yY] ]] || { echo "已取消"; return 1; }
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
    if [[ ! $lport =~ ^[0-9]{1,5}$ ]] || ((10#$lport < 1 || 10#$lport > 65535)); then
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
                ipset list "$set_name" || echo "无法读取 ipset: $set_name" >&2
            done
            ;;
        查看iptables配置)
            for cmd in iptables ip6tables; do
                echo "--- $cmd NAT ---"
                "$cmd" -w -t nat -L -n --line-numbers
                echo "--- $cmd FORWARD ---"
                "$cmd" -w -L FORWARD -n --line-numbers
            done
            ;;
        *) exit ;;
    esac
done
