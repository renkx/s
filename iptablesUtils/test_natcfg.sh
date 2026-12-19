#!/bin/bash
set -e

script=$(cd "$(dirname "$0")" && pwd)/natcfg.sh
testdir=$(mktemp -d)
base=$testdir/base
work=$testdir/work
conf=$base/conf
mkdir -p "$base" "$work"
trap 'rm -f "$base/conf" "$base/config-path" "$base/8443.v4" "$work/config" "$work/entries4" "$work/entries6" "$work/filter4" "$work/nat4" "$work/set4" "$work/rollback4" "$testdir/custom conf" "$testdir/functions" "$testdir/restored" "$testdir/swaps" "$testdir/restore_log"; rmdir "$base" "$work" "$testdir"' EXIT

sed -n '/^load_config_path() {/,/^}/p' "$script" > "$testdir/functions"
sed -n '/^log() {/,/^cleanup() {/p' "$script" | sed '$d' >> "$testdir/functions"
# shellcheck source=/dev/null
source "$testdir/functions"
result=''

load_config_path
[[ $conf == "$base/conf" ]]
printf '1234>192.0.2.1:53\n' > "$testdir/custom conf"
printf '%s\n' "$testdir/custom conf" > "$base/config-path"
load_config_path
[[ $conf == "$testdir/custom conf" ]]
read_config
grep -Fxq '1234 192.0.2.1 53' "$work/config"

printf 'relative/path\n' > "$base/config-path"
if load_config_path; then
    echo "非绝对路径未被拒绝" >&2
    exit 1
fi
printf '%s\n' "$testdir/custom conf" > "$base/config-path"
load_config_path
rm -f "$testdir/custom conf"
if read_config; then
    echo "不存在的配置文件未被拒绝" >&2
    exit 1
fi
grep -Fxq '1234 192.0.2.1 53' "$work/config"

rm -f "$base/config-path"
printf '1234>192.0.2.1:53\n' > "$testdir/custom conf"
ln -s "$testdir/custom conf" "$base/conf"
load_config_path
read_config
grep -Fxq '1234 192.0.2.1 53' "$work/config"

dig() {
    case $dns_mode in
        failure) return 1 ;;
        nodata) printf ';; status: NOERROR, id: 1\n' ;;
        answer)
            printf ';; status: NOERROR, id: 1\n'
            [[ $7 != A ]] || printf 'example.com. 60 IN A 192.0.2.1\nexample.com. 60 IN A 192.0.2.2\n'
            ;;
    esac
}

printf '8443 example.com 192.0.2.2 443\n' > "$work/config"
printf 'example.com 192.0.2.2\n' > "$base/8443.v4"
dns_mode=answer
resolve example.com 4 8443
[[ $result == 192.0.2.2 ]] || { echo "未保留 DNS 地址池中的缓存地址" >&2; exit 1; }

dns_mode=failure
resolve example.com 4 8443
[[ $result == 192.0.2.2 ]] || { echo "临时 DNS 失败时未复用缓存" >&2; exit 1; }
if resolve other.example 4 8443; then
    echo "新域名错误地复用了旧域名的缓存" >&2
    exit 1
else
    [[ $? == 2 ]]
fi
printf '8443 other.example 443\n' > "$work/config"
prepare_family 4 || { echo "DNS 失败时准备规则失败" >&2; exit 1; }
[[ ! -s $work/entries4 ]] || { echo "新域名错误地保留了旧目标" >&2; exit 1; }
save_cache 4
[[ ! -e $base/8443.v4 ]] || { echo "无效的旧缓存未清理" >&2; exit 1; }

printf 'example.com 192.0.2.2\n' > "$base/8443.v4"
dns_mode=nodata
if resolve example.com 4 8443; then
    echo "无 A 记录时不应继续使用缓存" >&2
    exit 1
else
    [[ $? == 1 ]]
fi
save_cache 4
[[ ! -e $base/8443.v4 ]] || { echo "无 A 记录时缓存未清理" >&2; exit 1; }

printf '8443>[2001:db8::1]:443\n1234>192.0.2.1:53\n' > "$conf"
read_config
prepare_family 4 || { echo "IPv4 配置解析失败" >&2; exit 1; }
prepare_family 6 || { echo "IPv6 配置解析失败" >&2; exit 1; }
grep -Fxq '1234 192.0.2.1 192.0.2.1 53' "$work/entries4"
grep -Fxq '8443 2001:db8::1 2001:db8::1 443' "$work/entries6"
[[ $(wc -l < "$work/entries4") -eq 1 && $(wc -l < "$work/entries6") -eq 1 ]]

printf '8443>192.0.2.1:443\n8443>192.0.2.2:443\n' > "$conf"
if read_config; then
    echo "重复本地端口未被拒绝" >&2
    exit 1
fi
printf '0>192.0.2.1:443\n' > "$conf"
if read_config; then
    echo "无效端口未被拒绝" >&2
    exit 1
fi

# Used indirectly by the extracted stage_set function.
# shellcheck disable=SC2329
ipset() {
    case $1 in
        list) printf 'References: %s\n' "$ipset_refs" ;;
        restore) cat > "$testdir/restored" ;;
        *) return 1 ;;
    esac
}
mock_iptables() { return 1; }
mock_save() {
    printf '%s\n' '-A DNATCFG_FWD -m set --match-set dnatcfg4 dst,dst -j ACCEPT'
    printf '%s\n' '-A DNATCFG_FWD -m set --match-set dnatcfg4 src,src -j ACCEPT'
}
ipset_refs=2
check_active_references dnatcfg4 mock_save
ipset_refs=3
if check_active_references dnatcfg4 mock_save; then
    echo "不应修改被其他规则引用的活动集合" >&2
    exit 1
fi
printf '1234 one.example 192.0.2.1 443\n2345 two.example 192.0.2.2 53\n' > "$work/entries4"
ipset_refs=0
stage_set 4 dnatcfg4_stg
grep -Fxq 'add dnatcfg4_stg 192.0.2.1,tcp:443 -exist' "$testdir/restored"
grep -Fxq 'add dnatcfg4_stg 192.0.2.2,udp:53 -exist' "$testdir/restored"
build_rules 4 mock_iptables dnatcfg4
[[ $(grep -c -- '--match-set dnatcfg4' "$work/filter4") -eq 2 ]]
[[ $(grep -c -- '--ctstate RELATED' "$work/filter4") -eq 2 ]]
ipset_refs=1
if stage_set 4 dnatcfg4_stg; then
    echo "不应修改被引用的临时集合" >&2
    exit 1
fi

ensure_set() { return 0; }
check_active_references() { return 0; }
enable_forwarding() { return 0; }
stage_set() { return 0; }
fingerprint() { echo old-rules; }
set_fingerprint() { echo old-set; }
build_rules() {
    printf '*filter\n:DNATCFG_FWD - [0:0]\nCOMMIT\n' > "$work/filter4"
    printf '*nat\nCOMMIT\n' > "$work/nat4"
}
ipset() {
    [[ $1 == swap ]] || return 1
    printf '%s %s\n' "$2" "$3" >> "$testdir/swaps"
}
iptables-save() { printf '*filter\n-A DNATCFG_FWD -j RETURN\nCOMMIT\n'; }
iptables-restore() {
    local data
    data=$(cat)
    [[ $* == *--test* ]] && return 0
    [[ $data == \*nat* ]] && return 1
    printf '%s\n' "$data" >> "$testdir/restore_log"
}
# Read by the extracted sync_family function.
# shellcheck disable=SC2034
last_desired4='' last_live4='' last_set4=''
if sync_family 4; then
    echo "NAT 更新失败时不应报告同步成功" >&2
    exit 1
fi
[[ $(wc -l < "$testdir/swaps") -eq 2 ]]
grep -Fxq -- '-A DNATCFG_FWD -j RETURN' "$testdir/restore_log"
echo "natcfg 配置、DNS 和 ipset 测试通过"
