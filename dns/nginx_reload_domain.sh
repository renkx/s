#!/bin/bash
PATH=/bin:/sbin:/usr/bin:/usr/sbin:/usr/local/bin:/usr/local/sbin:~/bin
export PATH

LOCKFILE="/tmp/nginx_dns_monitor.lock"
POLL_INTERVAL=30

cleanup() {
    rm -f "$LOCKFILE"
}
trap 'exit 0' INT TERM HUP
trap cleanup EXIT

acquire_lock() {
    if (set -o noclobber; printf '%s\n' "$$" > "$LOCKFILE") 2>/dev/null; then
        return 0
    fi

    if [ -r "$LOCKFILE" ]; then
        local owner
        owner=$(cat "$LOCKFILE" 2>/dev/null)
        if [ -n "$owner" ] && [[ "$owner" =~ ^[0-9]+$ ]] && kill -0 "$owner" 2>/dev/null; then
            return 1
        fi
    fi

    rm -f "$LOCKFILE"
    (set -o noclobber; printf '%s\n' "$$" > "$LOCKFILE") 2>/dev/null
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

# 适配 Alpine/BusyBox 容器的获取函数
nslookup_ip() {
    # 跳过第一条 Address（容器 DNS Server），提取剩余解析结果
    local ip_list
    ip_list=$(timeout 10s docker exec nginx nslookup "$1" 2>/dev/null | \
        awk '/^Address/ {if (seen++) print $NF}' | \
        sed 's/:[0-9]*$//' | \
        grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | \
        sort -u | tr '\n' ',' | sed 's/,$//')
    echo "$ip_list"
}

# nginx重载
nginx_reload() {
    local max_retries=5
    local retry_count=0
    local output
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

    # 每次检查时重新提取域名，实现“配置热同步”
    local domains=()
    # 后面加上 || true，确保即使 grep 结果为空，这一行也不会返回错误状态码
    mapfile -t domains < <(docker exec nginx grep -rhE '^\s*server\s+[a-zA-Z0-9.-]+\.[a-z]{2,}' /etc/nginx/conf.d/ 2>/dev/null | \
        grep -v "#" | \
        sed -E 's/^\s*server\s+([^:; ]+).*/\1/' | \
        grep -vE '127.0.0.1|localhost|0.0.0.0' | sort -u || true)

    if [ ${#domains[@]} -eq 0 ]; then
        log "未发现有效域名，跳过本次检查。"
        return 0
    fi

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
            log "Nginx reload 最终失败，IP 状态保留，等待下次变更或重试。"
        fi
    fi
    # 明确返回成功
    return 0
}

while true; do
    if ! acquire_lock; then
        echo "[$(date '+%F %T')] 上一次任务尚未结束，跳过。"
    else
        domain_check
        rm -f "$LOCKFILE"
    fi

    sleep "$POLL_INTERVAL"
done