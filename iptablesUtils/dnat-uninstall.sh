#!/bin/bash

red="\033[31m"
black="\033[0m"

[[ $EUID -eq 0 ]] || { echo "必须以 root 运行" >&2; exit 1; }
echo "正在卸载 dnat 转发服务..."

# 1. 停止并禁用 Systemd 服务
# 单元不存在说明上次卸载已执行到这一步，跳过以便重复运行。
if systemctl cat dnat.service >/dev/null 2>&1; then
    if ! systemctl stop dnat || ! systemctl disable dnat; then
        echo "无法停止或禁用 dnat 服务，未清理规则。" >&2
        exit 1
    fi
fi
rm -f /lib/systemd/system/dnat.service || exit 1
systemctl daemon-reload || { echo "systemd 重新加载失败" >&2; exit 1; }

base=/etc/dnat

# 如果配置路径指向外部文件，卸载时只删除 /etc/dnat，外部配置需要提示用户保留
external_conf=""
if [[ -f "$base/config-path" && ! -L "$base/config-path" ]]; then
    candidate_conf=$(head -n 1 "$base/config-path" 2>/dev/null || true)
    if [[ -n "$candidate_conf" && $candidate_conf != "$base/conf" && ! $candidate_conf -ef "$base/conf" ]]; then
        external_conf=$candidate_conf
    fi
fi

# 3. 清理 IPv4 规则 (NAT & FORWARD)
echo "正在清理 IPv4 相关规则..."
if ! iptables -w -t nat -S PREROUTING >/dev/null || ! iptables -w -S FORWARD >/dev/null; then
    echo "无法读取 IPv4 防火墙规则" >&2
    exit 1
fi
for chain in PREROUTING POSTROUTING; do
    while num=$(iptables -w -t nat -L "$chain" -n --line-numbers | awk '/\/\* dnat_rule \*\// {print $1; exit}') && [ -n "$num" ]; do
        iptables -w -t nat -D "$chain" "$num" || exit 1
    done
done

while num=$(iptables -w -L FORWARD -n --line-numbers | awk '/\/\* dnat_rule \*\// {print $1; exit}') && [ -n "$num" ]; do
    iptables -w -D FORWARD "$num" || exit 1
done

# 4. 清理 IPv6 规则 (NAT & FORWARD)
echo "正在清理 IPv6 相关规则..."
if ! ip6tables -w -t nat -S PREROUTING >/dev/null || ! ip6tables -w -S FORWARD >/dev/null; then
    echo "无法读取 IPv6 防火墙规则" >&2
    exit 1
fi
for chain in PREROUTING POSTROUTING; do
    while num=$(ip6tables -w -t nat -L "$chain" -n --line-numbers | awk '/\/\* dnat_rule \*\// {print $1; exit}') && [ -n "$num" ]; do
        ip6tables -w -t nat -D "$chain" "$num" || exit 1
    done
done

while num=$(ip6tables -w -L FORWARD -n --line-numbers | awk '/\/\* dnat_rule \*\// {print $1; exit}') && [ -n "$num" ]; do
    ip6tables -w -D FORWARD "$num" || exit 1
done

remove_managed_chains() {
    local cmd=$1 table hook chain spec snapshot num
    for spec in "filter FORWARD DNATCFG_FWD" "nat PREROUTING DNATCFG_PRE" "nat POSTROUTING DNATCFG_POST"; do
        read -r table hook chain <<< "$spec"
        # 按行号删掉所有跳向受管链的规则（含外部加的无注释项），
        # 否则 -X 会因仍有引用而失败（CHAIN_DEL failed: Device or resource busy）。
        while :; do
            snapshot=$("$cmd" -w -t "$table" -S "$hook" 2>/dev/null) || return 1
            num=$(awk -v chain="$chain" '
                $1 == "-A" {
                    n++
                    if ($(NF - 1) == "-j" && $NF == chain) { print n; exit }
                }' <<< "$snapshot")
            [[ -n $num ]] || break
            "$cmd" -w -t "$table" -D "$hook" "$num" || return 1
        done
        if "$cmd" -w -t "$table" -S "$chain" >/dev/null 2>&1; then
            "$cmd" -w -t "$table" -F "$chain" && "$cmd" -w -t "$table" -X "$chain" || return 1
        fi
    done
}

if ! remove_managed_chains iptables || ! remove_managed_chains ip6tables; then
    echo "清理规则失败，请手动检查 iptables 和 ip6tables。" >&2
    exit 1
fi

# 清理 --random-fully 探测过程中异常退出留下的临时链
for cmd in iptables ip6tables; do
    if "$cmd" -w -t nat -S DNATCFG_PROBE >/dev/null 2>&1; then
        "$cmd" -w -t nat -F DNATCFG_PROBE 2>/dev/null
        "$cmd" -w -t nat -X DNATCFG_PROBE 2>/dev/null
    fi
done

# 清理 dnatcfg 管理的 TCPMSS clamping 规则（mangle FORWARD）
# 同时覆盖新版（限定 ctstate DNAT）与旧版（未限定）两种写法
for cmd in iptables ip6tables; do
    if "$cmd" -w -t mangle -S FORWARD >/dev/null 2>&1; then
        while "$cmd" -w -t mangle -C FORWARD -p tcp --tcp-flags SYN,RST SYN \
            -m conntrack --ctstate DNAT -m comment --comment dnatcfg-mss -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do
            "$cmd" -w -t mangle -D FORWARD -p tcp --tcp-flags SYN,RST SYN \
                -m conntrack --ctstate DNAT -m comment --comment dnatcfg-mss -j TCPMSS --clamp-mss-to-pmtu || exit 1
        done
        while "$cmd" -w -t mangle -C FORWARD -p tcp --tcp-flags SYN,RST SYN \
            -m comment --comment dnatcfg-mss -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do
            "$cmd" -w -t mangle -D FORWARD -p tcp --tcp-flags SYN,RST SYN \
                -m comment --comment dnatcfg-mss -j TCPMSS --clamp-mss-to-pmtu || exit 1
        done
    fi
done

# 5. 销毁 ipset 集合 (v4 & v6)
echo "正在清理 ipset 集合..."
if command -v ipset >/dev/null 2>&1; then
    sets=$(ipset list -n) || { echo "无法读取 ipset 集合" >&2; exit 1; }
    for set_name in dnatcfg4 dnatcfg4_stg dnatcfg6 dnatcfg6_stg dnat_whitelist dnat_whitelist_v6; do
        if grep -Fxq "$set_name" <<< "$sets"; then
            ipset destroy "$set_name" || {
                echo "无法删除 ${set_name}；它可能仍被其他规则引用。" >&2
                exit 1
            }
        fi
    done
else
    echo "未找到 ipset，无法确认集合已清理；请安装 ipset 后重试。" >&2
    exit 1
fi

# 如果配置是软链接，只删除链接本身，不删除其目标。
if [ -L "$base/conf" ]; then
    rm -f "$base/conf"
fi
rm -rf "$base"
rm -f /usr/local/bin/dnat.sh || { echo "无法删除 /usr/local/bin/dnat.sh" >&2; exit 1; }

echo -e "${red}双栈卸载完成！${black}"
if [ -n "$external_conf" ]; then
    echo "提示：外部配置文件 $external_conf 未删除；如不再需要请手动清理。"
fi
echo "内核转发参数保持开启（关闭可能影响 Docker/其他转发服务）。"
if command -v docker >/dev/null 2>&1 && systemctl is-active --quiet docker 2>/dev/null; then
    echo "检测到 Docker 正在运行，请勿关闭 ip_forward/ipv6 forwarding。"
else
    echo "如确认无 Docker 或其他转发服务，可手动关闭："
    echo "sysctl -w net.ipv4.ip_forward=0"
    echo "sysctl -w net.ipv6.conf.all.forwarding=0"
fi