#!/usr/bin/env bash
# 监控本地文件或目录，变化后按远程分组同步；每台远程的一批同步完成后，执行一次该远程的命令。
#
# 用法: file_sync.sh <sync.conf> [--once]
#   默认: 守护模式，每 INTERVAL 秒检测变化并同步；远程免密登录失败只报错，不自动配置
#   --once: 只检查并同步一次；远程免密登录失败时自动配置密钥（需要时提示输入一次密码）
#
# sync.conf 示例:
#   INTERVAL=5
#   VERIFY_INTERVAL=300                                # 定期全量校验远程的间隔（秒，默认 300），不一致才同步
#   SSH_PORT=22
#   KEY_FILE=$HOME/.ssh/id_ed25519                     # 可选，--once 自动配置时使用的本地密钥
#
#   remote root@1.2.3.4 2222                           # 端口可选，缺省用 SSH_PORT
#   sync_path /ag-data/ag.key                          # 远程路径缺省同本地路径
#   sync_path /ag-data/ag.pem /ag-data/ag.pem
#   sync_path /ag-data/ag.key /opt/ag.key 600          # 第三个参数: 远程文件权限（八进制，可选）
#   sync_path /ag-data/certs "" 644                    # 远程路径留空=同本地路径；权限作用于目录内文件
#   sync_path /ag-data/certs /opt/certs                # 目录: 同步目录内全部文件（不删除远程多余文件）
#   after_sync docker exec nginx nginx -s reload       # 本批有同步成功的项后执行，可写多条
#
#   remote root@5.6.7.8
#   sync_path /ag-data/certs /opt/certs
#   after_sync systemctl reload nginx
#
# 约束与说明:
#   - 同一配置文件同时只允许一个实例运行（需要 flock；缺失时告警并跳过该保护）
#   - 远程需要 sh / tar(目录同步时) / sha256sum 或 shasum / stat；缺 sha 工具或 stat 时
#     该远程退化为"仅本地变化触发同步"，不做一致性校验，避免反复重传和重复触发 after_sync
#   - 首次使用需先在本地手动 ssh 一次确认远程主机密钥（BatchMode 下不会自动接受）
#   - 文件名含换行/制表符的目录会被拒绝同步；目录内符号链接原样复制但不参与校验
set -Eeuo pipefail

# 带时间戳的日志输出: [YYYY-MM-DD HH:MM:SS] 内容
log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }

# 校验配置里的数值项：必须是纯数字且落在 [min, max] 内
check_int() {
  local name=$1 val=$2 min=$3 max=${4:-}
  case "$val" in
    ''|*[!0-9]*) log "❌ $name 必须是非负整数，当前值: $val"; return 1 ;;
  esac
  [ "$val" -ge "$min" ] || { log "❌ $name 不能小于 $min，当前值: $val"; return 1; }
  if [ -n "$max" ]; then
    [ "$val" -le "$max" ] || { log "❌ $name 不能大于 $max，当前值: $val"; return 1; }
  fi
}

# 配置文件路径（第一个参数）
case "${1:-}" in
  -h|--help)
    # supervisor 经进程替换(bash <(curl ...))启动时 $0 是 /dev/fd/63，读取会消耗脚本流，
    # 必须用 -f 判定为真实文件才打印文档，否则降级为精简用法
    if [ -f "$0" ] && [ -r "$0" ] && sed -n '2,31p' "$0"; then
      :
    else
      echo "用法: file_sync.sh <sync.conf> [--once]"
      echo "  配置项: INTERVAL / VERIFY_INTERVAL / SSH_PORT / KEY_FILE"
      echo "  指令: remote <user@host> [port] / sync_path <本地> [远程] [权限] / after_sync <命令>"
    fi
    exit 0
    ;;
esac
CONF="${1:?用法: $0 <sync.conf> [--once]  (--help 查看配置说明)}"
# 是否为 --once 模式（第二个参数）: 1=只同步一次并退出，0=守护模式
ONCE=0
if [ "${2:-}" = "--once" ]; then
  ONCE=1
fi
[ -f "$CONF" ] || { log "❌ 配置文件不存在: $CONF"; exit 1; }
# 避免 source 对不含斜杠的文件名去 PATH 中查找
case "$CONF" in /*) ;; *) CONF="./$CONF" ;; esac

# 默认值，配置文件中可覆盖
# 守护模式下检测本地变化的间隔（秒）
INTERVAL=5
# 守护模式下全量校验远程的间隔（秒）
VERIFY_INTERVAL=300
# 默认 SSH 端口，远程未单独指定端口时使用
SSH_PORT=22
# 默认本地密钥路径，--once 下缺失时会自动生成
# systemd/supervisor 环境可能没有 HOME（set -u 下裸 $HOME 会直接崩，配置文件里
# 引用 $HOME 同样会崩），这里回退 passwd 数据库并导出，保证脚本与配置都能使用
if [ -z "${HOME:-}" ]; then
  HOME=$(getent passwd "$(id -u)" 2>/dev/null | cut -d: -f6) || HOME=""
  [ -n "$HOME" ] || HOME="/root"
  export HOME
fi
KEY_FILE="$HOME/.ssh/id_ed25519"
# ssh 连接复用: 同一远程的多次 ssh/scp 共用一条连接，减少握手开销；连接空闲 600 秒后自动关闭，ServerAliveInterval 保持长连接存活
CM_OPTS=(-o ControlMaster=auto -o ControlPersist=600 -o ServerAliveInterval=30 -o "ControlPath=/tmp/file_sync-%C")

# 远程分组数据: G_* 为远程，S_* 为同步项（S_GROUP 指向所属远程），C_* 为后置命令（C_GROUP 指向所属远程）
G_HOST=()
G_PORT=()
G_ERR=()
G_CAP=()
G_CAP_WARN=()
S_GROUP=()
S_SRC=()
S_DST=()
S_MODE=()
S_STATE=()
S_NEW=()
S_ERR=()
S_FP=()
S_FP_NEW=()
C_GROUP=()
C_CMD=()
# 当前所在远程的下标，sync_path/after_sync 据此归组；-1 表示还没有 remote
CUR_GROUP=-1

# 声明一台远程: remote <user@host> [port]，之后的 sync_path/after_sync 归属于它
remote() {
  [ "$#" -ge 1 ] && [ -n "${1:-}" ] || { log "❌ remote 缺少参数: remote <user@host> [port]"; exit 1; }
  if [ "$#" -ge 2 ] && [ -n "${2:-}" ]; then
    case "$2" in
      ''|*[!0-9]*) log "❌ remote 端口必须是数字: $2"; exit 1 ;;
    esac
  fi
  G_HOST+=("$1")
  G_PORT+=("${2:-}")
  CUR_GROUP=$(( ${#G_HOST[@]} - 1 ))
}

# 声明一个同步项: sync_path <本地路径> [远程路径] [八进制权限]；远程路径缺省同本地路径，权限缺省不修改
sync_path() {
  [ "$CUR_GROUP" -ge 0 ] || { log "❌ sync 必须写在 remote 之后"; exit 1; }
  [ "$#" -ge 1 ] && [ -n "${1:-}" ] || { log "❌ sync_path 缺少本地路径参数"; exit 1; }
  # 本地路径不存在不在这里退出: 由同步阶段逐项处理，避免影响其他同步项
  local mode=""
  if [ -n "${3:-}" ]; then
    [[ "$3" =~ ^[0-7]{3,4}$ ]] || { log "❌ 权限必须是八进制，如 600: $3"; exit 1; }
    mode=$(printf '%o' "$((8#$3))")
  fi
  S_GROUP+=("$CUR_GROUP")
  S_SRC+=("$1")
  S_DST+=("${2:-$1}")
  S_MODE+=("$mode")
  S_STATE+=("")
}

# 声明后置命令: after_sync <命令...>；本批有成功同步的项后，在所属远程上执行一次
after_sync() {
  [ "$CUR_GROUP" -ge 0 ] || { log "❌ after_sync 必须写在 remote 之后"; exit 1; }
  [ "$#" -ge 1 ] && [ -n "$*" ] || { log "❌ after_sync 缺少命令内容"; exit 1; }
  C_GROUP+=("$CUR_GROUP")
  C_CMD+=("$*")
}

# 配置路径是运行时参数，ShellCheck 无法静态跟踪，忽略 SC1090
# shellcheck source=/dev/null
source "$CONF"

[ "${#G_HOST[@]}" -gt 0 ] || { log "❌ 配置中没有 remote"; exit 1; }
[ "${#S_SRC[@]}" -gt 0 ] || { log "❌ 配置中没有 sync_path"; exit 1; }

# 数值配置校验：非法值会让守护模式 sleep 失败退出（set -e）或陷入忙循环打爆远程 sshd
check_int INTERVAL "$INTERVAL" 1 86400 || exit 1
check_int VERIFY_INTERVAL "$VERIFY_INTERVAL" 1 86400 || exit 1
check_int SSH_PORT "$SSH_PORT" 1 65535 || exit 1
# 至少有一个远程的默认端口要能被 port_of 使用；逐分组校验显式指定的端口
for _g in "${!G_PORT[@]}"; do
  if [ -n "${G_PORT[$_g]}" ]; then
    check_int "remote ${G_HOST[$_g]} 的端口" "${G_PORT[$_g]}" 1 65535 || exit 1
  fi
done
unset _g

# 本地依赖预检：ssh 必需；tar 仅在存在目录项时必需；flock 缺失只降级（无并发保护）
command -v ssh >/dev/null 2>&1 || { log "❌ 缺少依赖命令: ssh（openssh-client）"; exit 1; }
for _s in "${!S_SRC[@]}"; do
  if [ -d "${S_SRC[$_s]}" ]; then
    command -v tar >/dev/null 2>&1 || { log "❌ 存在目录同步项但缺少依赖命令: tar"; exit 1; }
    break
  fi
done
unset _s
HAS_FLOCK=0
command -v flock >/dev/null 2>&1 && HAS_FLOCK=1

# 重复实例保护：同一配置文件只允许一个实例，避免两个实例用同名 .tmp 互相踩踏写坏文件
if [ "$HAS_FLOCK" -eq 1 ]; then
  LOCK_DIR=/run/lock
  mkdir -p "$LOCK_DIR" 2>/dev/null || LOCK_DIR=/tmp
  CONF_ABS=$(cd "$(dirname "$CONF")" && printf '%s/%s' "$(pwd)" "$(basename "$CONF")")
  if command -v cksum >/dev/null 2>&1; then
    LOCK_ID=$(printf '%s' "$CONF_ABS" | cksum | tr -cd '0-9')
  else
    LOCK_ID=$(printf '%s' "$CONF_ABS" | sum | tr -cd '0-9')
  fi
  exec 9>"$LOCK_DIR/file_sync-${LOCK_ID:-shared}.lock"
  if ! flock -n 9; then
    log "❌ 已有实例正在同步该配置（锁: $LOCK_DIR/file_sync-${LOCK_ID:-shared}.lock），本次退出"
    exit 1
  fi
else
  log "⚠️ 未找到 flock，跳过重复实例保护；请勿并发运行同一配置的多个实例"
fi

# 选择 sha256 工具（优先 sha256sum，macOS 上使用 shasum -a 256），启动时确定一次
if command -v sha256sum >/dev/null 2>&1; then SHA_BIN=(sha256sum); else SHA_BIN=(shasum -a 256); fi
command -v "${SHA_BIN[0]}" >/dev/null 2>&1 || { log "❌ 缺少哈希工具: ${SHA_BIN[*]}"; exit 1; }
# stat 参数: GNU 使用 -c，BSD/macOS 使用 -f；字段为 名称 mtime ctime 大小 inode
if stat -c %s / >/dev/null 2>&1; then STAT_ARGS=(-c '%n %Y %Z %s %i'); else STAT_ARGS=(-f '%N %m %c %z %i'); fi
# 读取标准输入并输出 sha256 哈希值
sha_stdin() {
  "${SHA_BIN[@]}" | cut -d' ' -f1
}

# 目录内是否存在文件名含换行/制表符的项（会破坏逐行清单解析）
# 必须用 $'\n' 字面量：$(printf '\n') 会被命令替换剥离尾部换行而变成空串
dir_has_bad_names() {
  local bad
  bad=$(cd "$1" && find . -type f \( -name $'*\n*' -o -name $'*\t*' \) -print -quit 2>/dev/null) || true
  [ -n "$bad" ]
}

# 目录清单: 目录内每个文件一行 "哈希  ./相对路径"，按整行(即哈希)排序以保证结果确定；
# 一次 find 调用批量求哈希，只起少量进程。调用前需先用 dir_has_bad_names 把关
dir_manifest() {
  (cd "$1" && find . -type f -exec "${SHA_BIN[@]}" {} + | LC_ALL=C sort)
}

# 本地状态: 文件为内容哈希；目录为 dir_manifest 清单再求哈希
local_state() {
  local src="$1"
  if [ -d "$src" ]; then
    dir_manifest "$src" | sha_stdin
  else
    sha_stdin < "$src"
  fi
}

# 本地快速指纹（路径+mtime+ctime+大小+inode），不读取文件内容；守护模式据此跳过未变化的项
quick_fp() {
  local src="$1"
  if [ -d "$src" ]; then
    (cd "$src" && find . -type f -exec stat "${STAT_ARGS[@]}" {} + | LC_ALL=C sort) | sha_stdin
  else
    stat "${STAT_ARGS[@]}" "$src" | sha_stdin
  fi
}

# 远程端口: 分组自带端口优先，否则用 SSH_PORT
port_of() { echo "${G_PORT[$1]:-$SSH_PORT}"; }

# 本地密钥存在时，所有 ssh/scp 都显式使用它（--once 生成密钥后也要重新设置）
# SSH_ID 为 ssh/scp 的密钥参数数组，密钥不存在时为空数组
set_key_opts() {
  SSH_ID=()
  if [ -f "$KEY_FILE" ]; then SSH_ID=(-i "$KEY_FILE"); fi
}

# 转义远程 shell 中使用的路径，防止空格和引号破坏命令
q() { printf '%q' "$1"; }

# 在远程 g 上执行命令（-n: 不占用 stdin，便于在 while 循环中使用）
rssh() {
  local g=$1; shift
  # 9>&-: 不让 ssh 的 ControlPersist 主连接进程继承实例锁 fd，否则脚本退出后锁仍被持有
  ssh -n -p "$(port_of "$g")" -o BatchMode=yes -o ConnectTimeout=10 "${CM_OPTS[@]}" ${SSH_ID[@]+"${SSH_ID[@]}"} "${G_HOST[$g]}" "$@" 9>&-
}

# 同 rssh，但保留 stdin（用于通过 stdin 传输清单或 tar 流）
rssh_in() {
  local g=$1; shift
  ssh -p "$(port_of "$g")" -o BatchMode=yes -o ConnectTimeout=10 "${CM_OPTS[@]}" ${SSH_ID[@]+"${SSH_ID[@]}"} "${G_HOST[$g]}" "$@" 9>&-
}

# 探测远程是否具备校验所需工具（sha/stat/tar）。缺 sha 或 stat 时无法低成本比对，
# 若仍按"校验不一致就重传"处理，会导致每个校验周期重复传输并反复触发 after_sync，
# 因此探测失败时降级为"仅本地变化触发同步"
probe_remote() {
  local g=$1 out
  # shellcheck disable=SC2016  # 单引号内容由远程 sh 展开
  out=$(rssh "$g" 'ok=1; { command -v sha256sum >/dev/null 2>&1 || command -v shasum >/dev/null 2>&1; } || ok=0; command -v stat >/dev/null 2>&1 || ok=0; command -v sh >/dev/null 2>&1 || ok=0; [ "$ok" = 1 ] && echo CAP_OK') || true
  if [ "$out" = "CAP_OK" ]; then
    G_CAP[g]=1
  else
    G_CAP[g]=0
    if [ "${G_CAP_WARN[g]:-}" != "1" ]; then
      log "⚠️ ${G_HOST[$g]} 缺少 sha256sum/shasum 或 stat，无法做一致性校验；退化为仅本地变化时同步"
      G_CAP_WARN[g]=1
    fi
  fi
}

# 免密登录检测；失败时输出 ssh 的具体错误。同一错误只输出一次，避免守护模式刷屏
check_login() {
  local g=$1 err
  if err=$(rssh "$g" true 2>&1); then
    G_ERR[g]=""
    # 能力探测结果缓存，避免守护模式每轮重复 ssh
    [ -n "${G_CAP[$g]:-}" ] || probe_remote "$g"
    return 0
  fi
  if [ "$err" != "${G_ERR[$g]:-}" ]; then
    log "❌ ${G_HOST[$g]}:$(port_of "$g") 免密登录失败: $err"
    case "$err" in
      *"Host key verification failed"*|*"No user exists"*|*"Permission denied"*)
        log "👉 首次使用请先手动执行一次: ssh -p $(port_of "$g") ${G_HOST[$g]} 'true'（确认主机密钥并配置免密）"
        ;;
      *"REMOTE HOST IDENTIFICATION HAS CHANGED"*)
        log "🛑 ${G_HOST[$g]} 主机密钥发生变化，可能是 DNS 重绑定/中间人，确认无误后再用 ssh-keygen -R 清理旧记录"
        ;;
    esac
    G_ERR[g]="$err"
  fi
  return 1
}

# --once 专用: 本地无密钥则生成；用密码登录远程，把公钥追加到 authorized_keys（ssh 会提示输入密码）
setup_key() {
  local g=$1 pub="$KEY_FILE.pub"
  if [ ! -f "$pub" ]; then
    if [ -f "$KEY_FILE" ]; then
      # 私钥在但公钥丢失：绝不能用 ssh-keygen -f 覆盖私钥（会交互式提示且可能毁掉已有密钥）
      log "❌ 私钥存在但公钥缺失: $pub；请从私钥重新导出公钥后重试"
      return 1
    fi
    log "👉 本地没有密钥，生成: $KEY_FILE"
    ssh-keygen -t ed25519 -f "$KEY_FILE" -N "" -q || return 1
    chmod 600 "$KEY_FILE"
    set_key_opts
  fi
  log "👉 正在配置 ${G_HOST[$g]} 的免密登录，需要时请输入远程密码"
  ssh -p "$(port_of "$g")" -o ConnectTimeout=10 "${G_HOST[$g]}" \
    'mkdir -p ~/.ssh && chmod 700 ~/.ssh && touch ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys && key=$(cat) && { grep -qxF "$key" ~/.ssh/authorized_keys || echo "$key" >> ~/.ssh/authorized_keys; }' \
    < "$pub" || return 1
  check_login "$g"
}

# 确保该远程可免密登录: --once 下失败则自动配置，守护模式下失败则仅报错
ensure_login() {
  local g=$1
  if check_login "$g"; then
    # 新连接建立后清理可能残留的过期 control socket 记录（远程换 IP 后旧 socket 已失效）
    return 0
  fi
  [ "$ONCE" -eq 1 ] || return 1
  setup_key "$g"
}

# 仅文件有远程比对（内容哈希 + 权限）；目录无法低成本比对，始终视为需要同步
item_matches() {
  local k=$1 src="${S_SRC[$1]}" g="${S_GROUP[$1]}" mode="${S_MODE[$1]}" want remote_out dst
  dst=$(q "${S_DST[$k]}")
  [ -f "$src" ] || return 1
  want=$(local_state "$src")
  remote_out=$(rssh "$g" "{ sha256sum $dst 2>/dev/null || shasum -a 256 $dst 2>/dev/null; } | cut -d' ' -f1; stat -c %a $dst 2>/dev/null || stat -f %Lp $dst 2>/dev/null" || true)
  if [ -n "$mode" ]; then
    [ "$remote_out" = "$want"$'\n'"$mode" ]
  else
    [ "$(printf '%s\n' "$remote_out" | head -1)" = "$want" ]
  fi
}

# 目录校验脚本: $1=远程目录 $2=权限(可空)；stdin 为 "哈希 相对路径" 清单，输出与本地不一致的文件
# shellcheck disable=SC2016  # 单引号内的变量由远程 bash 展开
VERIFY_SCRIPT='cd "$1" 2>/dev/null || exit 1; m=$2; while read -r h f; do a=$(sha256sum "$f" 2>/dev/null || shasum -a 256 "$f" 2>/dev/null); a=${a%% *}; if [ "$a" != "$h" ]; then echo "$f"; elif [ -n "$m" ] && [ "$(stat -c %a "$f" 2>/dev/null || stat -f %Lp "$f")" != "$m" ]; then echo "$f"; fi; done'

# 只比对不同步。文件: 内容哈希 + 权限；目录: 逐个文件比对内容哈希与权限，远程多出的文件忽略
verify_item() {
  local k=$1 src="${S_SRC[$1]}" g="${S_GROUP[$1]}" mode="${S_MODE[$1]}" manifest out
  # 远程缺少校验工具时不做比对（返回 1=不一致），由 sync_item 直接覆盖一次；
  # 调用方会在同步后记录状态，避免每个校验周期重复传输与重复触发 after_sync
  [ "${G_CAP[$g]:-0}" = "1" ] || return 1
  if [ -f "$src" ]; then
    item_matches "$k"
    return
  fi
  [ -d "$src" ] || return 1
  # 目录类型冲突：远程同名路径若是文件，永远无法校验一致，直接判定需同步（由 sync_item 报错提示）
  manifest=$(dir_manifest "$src") || return 1
  if [ -z "$manifest" ]; then
    # 空目录也要保证远程目录存在，否则依赖该目录的服务会启动失败
    rssh "$g" "[ -d $(q "${S_DST[$k]}") ]"
    return
  fi
  out=$(printf '%s\n' "$manifest" | rssh_in "$g" "sh -c $(q "$VERIFY_SCRIPT") _ $(q "${S_DST[$k]}") $(q "$mode")") || return 1
  [ -z "$out" ]
}

# 文件: 先传到 .tmp 再 mv，避免远程服务读到写了一半的文件；目录: tar 流式覆盖解压
sync_item() {
  local k=$1 src="${S_SRC[$1]}" g="${S_GROUP[$1]}" mode="${S_MODE[$1]}" dst tmp dir remote_cmd
  dst=$(q "${S_DST[$k]}")
  if [ -d "$src" ]; then
    # 目录: 一次 ssh 完成建目录、解压覆盖，并按需设置权限
    # 用 [ -e ] 而非直接 mkdir -p：远程同名路径若是文件，mkdir -p 会失败并给出明确错误
    remote_cmd="if [ -e $dst ] && [ ! -d $dst ]; then echo \"❌ 远程路径已存在且不是目录: ${S_DST[$k]}\" >&2; exit 1; fi; mkdir -p $dst && tar -C $dst -xf -"
    if [ -n "$mode" ]; then
      remote_cmd+=" && find $dst -type f -exec chmod $mode {} +"
    fi
    tar -C "$src" -cf - . | rssh_in "$g" "$remote_cmd"
  else
    # 文件: 一次 ssh 通过 stdin 写入 .tmp，再设置权限并 mv 覆盖，避免远程读到写了一半的文件
    # 关键: mv -f tmp dst 在 dst 是目录时会把文件移入目录内并返回成功（假成功），
    # 必须先显式拒绝"远程已存在同名目录"，否则每个校验周期都会重传并反复触发 after_sync
    tmp=$(q "${S_DST[$k]}.tmp.$$.${RANDOM}")
    dir=$(q "$(dirname "${S_DST[$k]}")")
    remote_cmd="if [ -d $dst ]; then echo \"❌ 远程路径已存在且是目录: ${S_DST[$k]}（本地是文件，类型冲突）\" >&2; exit 1; fi; mkdir -p $dir && cat > $tmp"
    if [ -n "$mode" ]; then
      remote_cmd+=" && chmod $mode $tmp"
    fi
    remote_cmd+=" && mv -f $tmp $dst"
    rssh_in "$g" "$remote_cmd" < "$src"
  fi
}

# 该远程的后置命令: 按配置顺序各执行一次，单条失败只告警
run_after() {
  local g=$1 k host="${G_HOST[$1]}"
  for k in "${!C_CMD[@]}"; do
    [ "${C_GROUP[$k]}" = "$g" ] || continue
    if rssh "$g" "${C_CMD[$k]}"; then
      log "✅ $host 执行成功: ${C_CMD[$k]}"
    else
      log "⚠️ $host 执行失败: ${C_CMD[$k]}"
    fi
  done
}

# 目录内文件名含换行/制表符时清单解析不可靠，整项跳过（同一原因只报一次）；命中返回 0
blocked() {
  if [ -d "${S_SRC[$1]}" ] && dir_has_bad_names "${S_SRC[$1]}"; then
    [ "${S_ERR[$1]:-}" = "badname" ] || log "❌ 目录内存在文件名含换行或制表符的文件，无法安全同步: ${S_SRC[$1]}"
    S_ERR[$1]=badname
    return 0
  fi
  return 1
}

# 处理一台远程的一批同步: 只同步有变化的项；只要本批有成功项，就执行该远程的后置命令一次
# 有失败项时返回 1（失败项守护模式下下个周期自动重试）
sync_group() {
  # 局部变量: g 远程下标；k 同步项下标；todo 本批待处理的同步项；ok/failed 本批成功/失败计数
  local g=$1 k src host="${G_HOST[$1]}" state fp out ok=0 failed=0 todo=()
  if [ "$ONCE" -eq 1 ]; then
    for k in "${!S_SRC[@]}"; do
      [ "${S_GROUP[$k]}" = "$g" ] && todo+=("$k")
    done
  else
    # 守护模式: 先在本地判断是否有变化，没有变化就不发起任何 ssh 连接
    for k in "${!S_SRC[@]}"; do
      [ "${S_GROUP[$k]}" = "$g" ] || continue
      src="${S_SRC[$k]}"
      if [ ! -e "$src" ]; then
        # 只提示一次，路径出现后自动同步
        [ "${S_ERR[$k]:-}" = "missing" ] || log "⚠️ 本地路径不存在，等待出现: $src"
        S_ERR[k]=missing
        continue
      fi
      # 快速指纹（路径+mtime+大小+inode，不读内容）与上次已同步时一致，则跳过哈希，大目录尤其省时
      fp=$(quick_fp "$src" 2>/dev/null) || fp=""
      if [ -n "$fp" ] && [ -n "${S_STATE[$k]}" ] && [ "$fp" = "${S_FP[$k]:-}" ]; then
        continue
      fi
      if ! state=$(local_state "$src" 2>&1); then
        if [ "$state" != "${S_ERR[$k]:-}" ]; then
          log "❌ 无法读取本地 $src: $state"
        fi
        S_ERR[k]=$state
        continue
      fi
      if [ "$state" != "${S_STATE[$k]}" ]; then
        S_NEW[k]=$state
        S_FP_NEW[k]=$fp
        todo+=("$k")
      else
        S_FP[k]=$fp
      fi
    done
    [ "${#todo[@]}" -gt 0 ] || return 0
  fi
  ensure_login "$g" || return 1
  for k in ${todo[@]+"${todo[@]}"}; do
    src="${S_SRC[$k]}"
    # 两种模式统一在此拦截非法文件名（覆盖 --once 与守护模式）
    if blocked "$k"; then
      failed=$((failed + 1))
      continue
    fi
    if [ ! -e "$src" ]; then
      failed=$((failed + 1))
      log "❌ 本地路径不存在: $src"
      continue
    fi
    if [ "$ONCE" -eq 1 ]; then
      if verify_item "$k"; then
        log "✅ $src 与 $host:${S_DST[$k]} 一致，无需同步"
        continue
      fi
    else
      # 启动后的首次处理及定期校验（状态为空）: 先比对远程，一致则只记录状态，避免无谓重传和重载服务
      if [ -z "${S_STATE[$k]:-}" ] && verify_item "$k"; then
        S_STATE[k]="${S_NEW[k]:-}"
        S_FP[k]="${S_FP_NEW[k]:-}"
        log "✅ $host:${S_DST[$k]} 与 $src 一致，跳过"
        continue
      fi
      log "👉 $src 有变化，同步到 $host:${S_DST[$k]}"
    fi
    if out=$(sync_item "$k" 2>&1); then
      if [ "$ONCE" -eq 0 ]; then
        S_STATE[k]="${S_NEW[k]:-}"
        S_FP[k]="${S_FP_NEW[k]:-}"
      fi
      S_ERR[k]=""
      ok=$((ok + 1))
      log "✅ 已同步: $src -> $host:${S_DST[$k]}"
    else
      failed=$((failed + 1))
      # 守护模式下同一错误只输出一次；失败项下个周期自动重试
      if [ "$ONCE" -eq 1 ] || [ "$out" != "${S_ERR[$k]:-}" ]; then
        log "❌ 同步 $src 到 $host 失败: $out"
      fi
      S_ERR[k]=$out
    fi
  done
  [ "$ok" -eq 0 ] || run_after "$g"
  [ "$failed" -eq 0 ]
}


set_key_opts

if [ "$ONCE" -eq 1 ]; then
  # 退出码: 任一远程有失败项则为 1
  status=0
  for g in "${!G_HOST[@]}"; do
    sync_group "$g" || status=1
  done
  exit "$status"
fi

# 守护模式: 每 INTERVAL 秒检测各同步项变化，变化才同步；失败项下个周期自动重试
# 每 VERIFY_INTERVAL 秒清空状态，所有同步项重新与远程比对一次（处理 DDNS 换 IP、远程被改动等情况）
# 注意：远程缺少校验工具（G_CAP=0）时不清空，否则每个校验周期都会无意义重传并重复触发 after_sync
log "👉 守护模式: ${#G_HOST[@]} 台远程，${#S_SRC[@]} 个同步项，检测间隔 ${INTERVAL}s，全量校验间隔 ${VERIFY_INTERVAL}s"

# 上次全量校验的时间戳（秒），初始为 0 使启动后立即校验一次
LAST_VERIFY=0
while true; do
  now=$(date +%s)
  if [ $((now - LAST_VERIFY)) -ge "$VERIFY_INTERVAL" ]; then
    LAST_VERIFY=$now
    for k in "${!S_SRC[@]}"; do
      [ "${G_CAP[${S_GROUP[$k]}]:-0}" = "1" ] || continue
      S_STATE[k]=""
    done
  fi
  for g in "${!G_HOST[@]}"; do
    sync_group "$g" || true
  done
  # INTERVAL 已由 check_int 保证为 >=1 的整数，不会出现 sleep 失败退出或忙循环
  # 9>&-: 子进程不继承实例锁 fd，否则被 kill 后残留的 sleep 会继续持锁阻塞下次运行
  sleep "$INTERVAL" 9>&-
done
