#!/bin/bash
PATH=/bin:/sbin:/usr/bin:/usr/sbin:/usr/local/bin:/usr/local/sbin:~/bin
export PATH

LOCKFILE="/tmp/nginx_dns_monitor.lock"
POLL_INTERVAL=30
# 合法域名：每段字母数字/连字符，顶级域至少 2 个字母（会用于状态文件名，必须严格校验）
DOMAIN_RE='^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$'
LOCK_OWNED=false
SLEEP_PID=""

cleanup() {
    [ -n "$SLEEP_PID" ] && kill "$SLEEP_PID" 2>/dev/null
    # 只删除本进程持有的锁，避免误删其他实例的锁
    if [ "$LOCK_OWNED" = true ]; then
        rm -f "$LOCKFILE"
    fi
}
trap 'exit 0' INT TERM HUP
trap cleanup EXIT

# 获取单实例锁：成功返回 0 并标记 LOCK_OWNED；已有存活实例返回 1
acquire_lock() {
    if (set -o noclobber; printf '%s\n' "$$" > "$LOCKFILE") 2>/dev/null; then
        LOCK_OWNED=true
        return 0
    fi

    local owner
    owner=$(cat "$LOCKFILE" 2>/dev/null)
    if [[ "$owner" =~ ^[0-9]+$ ]] && kill -0 "$owner" 2>/dev/null; then
        return 1
    fi

    # 锁文件残留（进程已不存在），清理后重新获取
    rm -f "$LOCKFILE"
    if (set -o noclobber; printf '%s\n' "$$" > "$LOCKFILE") 2>/dev/null; then
        LOCK_OWNED=true
        return 0
    fi
    return 1
}

# 脚本工作目录（存放 IP 记录文件的目录）
STATE_DIR="/root/nginx_reload"
# 日志文件路径
LOG="/var/log/nginx_reload_log_domain.log"
# logrotate 配置文件路径
LOGROTATE_CONF="/etc/logrotate.d/nginx_reload_log_domain"

# ===== 自动创建 logrotate 配置（只在不存在且有权限时） =====
if [ ! -f "$LOGROTATE_CONF" ] && [ -w "/etc/logrotate.d/" ]; then
  cat > "$LOGROTATE_CONF" <<EOF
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
    create 0644 root root
}
EOF
fi

# 终端可见 + 写日志 + 重定向 stdout
log() {
  local msg
  msg="$(date '+%F %T') $1"
  echo "$msg" | tee -a "$LOG"
}

# 相同内容只记录一次，避免周期性检查刷屏
LAST_MSG=""
report_once() {
    if [ "$1" != "$LAST_MSG" ]; then
        log "$1"
        LAST_MSG="$1"
    fi
}

# 检查 docker 与 nginx 容器是否可用
check_docker() {
    if ! command -v docker >/dev/null 2>&1; then
        report_once "未找到 docker 命令，跳过本轮检查。"
        return 1
    fi
    local running
    running=$(timeout 10s docker inspect -f '{{.State.Running}}' nginx 2>/dev/null)
    if [ "$running" != "true" ]; then
        report_once "nginx 容器未运行或不存在，跳过本轮检查。"
        return 1
    fi
    return 0
}

# 适配 Alpine/BusyBox 与 glibc 的解析函数
nslookup_ip() {
    # 只取 "Name:" 之后的 Address 行，跳过 DNS Server 段；再用正则提取 IPv4，兼容两种输出格式
    local ip_list
    ip_list=$(timeout 10s docker exec nginx nslookup "$1" 2>/dev/null | \
        awk 'f && /^Address/ {print} /^Name:/ {f=1}' | \
        grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | \
        sort -u | tr '\n' ',' | sed 's/,$//')
    echo "$ip_list"
}

# nginx重载（reload 前先做配置语法检查）
nginx_reload() {
    local max_retries=5
    local retry_count=0
    local output

    if ! output=$(timeout 20s docker exec nginx nginx -t 2>&1); then
        log "nginx -t 配置检查失败，跳过 reload: $output"
        return 1
    fi

    while [ $retry_count -lt $max_retries ]; do
        # 加上超时控制，防止 docker exec 卡死整个脚本
        output=$(timeout 10s docker exec nginx nginx -s reload 2>&1)
        if [ $? -eq 0 ]; then
            log "Success: docker exec nginx nginx -s reload."
            # 关键：reload 成功后强制等待，给系统时间回收旧的连接
            sleep 10
            return 0
        else
            log "Attempt $((retry_count + 1)) Fail: $output"
            retry_count=$((retry_count + 1))
            sleep 2
        fi
    done
    return 1
}

domain_check() {
    # 自动创建状态目录
    if [ ! -d "$STATE_DIR" ]; then
        mkdir -p "$STATE_DIR"
        log "创建状态存储目录: $STATE_DIR"
    fi

    check_docker || return 0

    # 每次检查时重新提取域名，实现“配置热同步”
    # 先去掉注释再匹配，并用严格正则过滤（域名会用于状态文件名）
    local -a domains=()
    mapfile -t domains < <(docker exec nginx grep -rhE '^\s*server\s+' /etc/nginx/conf.d/ 2>/dev/null | \
        sed -E 's/#.*//; s/^\s*server\s+([^:;[:space:]]+).*/\1/' | \
        grep -E "$DOMAIN_RE" | sort -u)

    if [ ${#domains[@]} -eq 0 ]; then
        report_once "未发现有效域名，跳过本次检查。"
        return 0
    fi
    LAST_MSG=""

    # 清理已从配置中移除的域名的状态文件
    local f name d keep
    for f in "$STATE_DIR"/nginx_reload_ip_*.txt; do
        [ -e "$f" ] || continue
        name=${f##*/nginx_reload_ip_}
        name=${name%.txt}
        keep=false
        for d in "${domains[@]}"; do
            [ "$d" = "$name" ] && keep=true && break
        done
        if [ "$keep" = false ]; then
            rm -f "$f"
            log "域名 $name 已不在配置中，删除状态文件。"
        fi
    done

    local domain ip_file new_ip old_ip
    local should_reload=false
    local -a changed_domains=()
    local -a changed_ips=()
    for domain in "${domains[@]}"; do
        ip_file="${STATE_DIR}/nginx_reload_ip_${domain}.txt"
        new_ip=$(nslookup_ip "$domain")
        # 减缓对 Docker 守护进程的瞬时压力
        sleep 0.1

        # 如果解析不到 IP，跳过该域名，防止误删旧 IP 导致 reload 失败
        [ -z "$new_ip" ] && { log "$domain 解析失败，跳过"; continue; }

        if [ -f "$ip_file" ]; then
            old_ip=$(cat "$ip_file")
            if [ "$new_ip" != "$old_ip" ]; then
                should_reload=true
                changed_domains+=("$domain")
                changed_ips+=("$new_ip")
                log "$domain IP 变动: $old_ip -> $new_ip"
            fi
        else
            should_reload=true
            changed_domains+=("$domain")
            changed_ips+=("$new_ip")
            log "$domain 初始解析 IP: $new_ip"
        fi
    done

    if [ "$should_reload" = true ]; then
        if nginx_reload; then
            local i
            for i in "${!changed_domains[@]}"; do
                domain="${changed_domains[$i]}"
                ip_file="${STATE_DIR}/nginx_reload_ip_${domain}.txt"
                printf '%s\n' "${changed_ips[$i]}" > "${ip_file}.tmp" &&
                    mv "${ip_file}.tmp" "$ip_file"
            done
        else
            log "Nginx reload 未成功，IP 状态保留，等待下次变更或重试。"
        fi
    fi
    # 明确返回成功
    return 0
}

if ! acquire_lock; then
    log "已有实例在运行（PID: $(cat "$LOCKFILE" 2>/dev/null)），本实例退出。"
    exit 1
fi

while true; do
    domain_check

    # 后台 sleep + wait，使 TERM/INT 信号可以立即响应
    sleep "$POLL_INTERVAL" &
    SLEEP_PID=$!
    wait "$SLEEP_PID"
    SLEEP_PID=""
done
