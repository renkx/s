#!/usr/bin/env bash
# 监控本地文件或目录，变化后按远程分组同步；每台远程的一批同步完成后，执行一次该远程的命令。
#
# 用法: file_sync.sh <sync.conf> [--once]
#   默认: 守护模式，每 INTERVAL 秒检测变化并同步；远程免密登录失败只报错，不自动配置
#   --once: 只检查并同步一次；远程免密登录失败时自动配置密钥（需要时提示输入一次密码）
#
# sync.conf 示例:
#   INTERVAL=5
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
set -eo pipefail

CONF="${1:?用法: $0 <sync.conf> [--once]}"
ONCE=0
if [ "${2:-}" = "--once" ]; then
  ONCE=1
fi
[ -f "$CONF" ] || { echo "❌ 配置文件不存在: $CONF"; exit 1; }

INTERVAL=5
SSH_PORT=22
KEY_FILE="$HOME/.ssh/id_ed25519"

# 远程分组数据: G_* 为远程，S_* 为同步项（S_GROUP 指向所属远程），C_* 为后置命令（C_GROUP 指向所属远程）
G_HOST=()
G_PORT=()
G_ERR=()
S_GROUP=()
S_SRC=()
S_DST=()
S_MODE=()
S_STATE=()
C_GROUP=()
C_CMD=()
CUR_GROUP=-1

remote() {
  G_HOST+=("$1")
  G_PORT+=("${2:-}")
  CUR_GROUP=$(( ${#G_HOST[@]} - 1 ))
}

sync_path() {
  [ "$CUR_GROUP" -ge 0 ] || { echo "❌ sync 必须写在 remote 之后"; exit 1; }
  [ -e "$1" ] || { echo "❌ 本地路径不存在: $1"; exit 1; }
  local mode=""
  if [ -n "${3:-}" ]; then
    [[ "$3" =~ ^[0-7]{3,4}$ ]] || { echo "❌ 权限必须是八进制，如 600: $3"; exit 1; }
    mode=$(printf '%o' "$((8#$3))")
  fi
  S_GROUP+=("$CUR_GROUP")
  S_SRC+=("$1")
  S_DST+=("${2:-$1}")
  S_MODE+=("$mode")
  S_STATE+=("")
}

after_sync() {
  [ "$CUR_GROUP" -ge 0 ] || { echo "❌ after_sync 必须写在 remote 之后"; exit 1; }
  C_GROUP+=("$CUR_GROUP")
  C_CMD+=("$*")
}

source "$CONF"

[ "${#G_HOST[@]}" -gt 0 ] || { echo "❌ 配置中没有 remote"; exit 1; }


sha_stdin() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | cut -d' ' -f1
  else
    shasum -a 256 | cut -d' ' -f1
  fi
}

# 本地状态: 文件为内容哈希；目录为其中每个文件的 相对路径+哈希 再求哈希
local_state() {
  local src="$1"
  if [ -d "$src" ]; then
    (cd "$src" && find . -type f | LC_ALL=C sort | while IFS= read -r f; do
      printf '%s  %s\n' "$(sha_stdin < "$f")" "$f"
    done) | sha_stdin
  else
    sha_stdin < "$src"
  fi
}

# 远程端口: 分组自带端口优先，否则用 SSH_PORT
port_of() { echo "${G_PORT[$1]:-$SSH_PORT}"; }

# 在远程 g 上执行命令（-n: 不占用 stdin，便于在 while 循环中使用）
rssh() {
  local g=$1; shift
  ssh -n -p "$(port_of "$g")" -o BatchMode=yes -o ConnectTimeout=10 "${G_HOST[$g]}" "$@"
}

# 免密登录检测；失败时输出 ssh 的具体错误。同一错误只输出一次，避免守护模式刷屏
check_login() {
  local g=$1 err
  if err=$(rssh "$g" true 2>&1); then
    G_ERR[$g]=""
    return 0
  fi
  if [ "$err" != "${G_ERR[$g]:-}" ]; then
    echo "❌ ${G_HOST[$g]}:$(port_of "$g") 免密登录失败: $err"
    G_ERR[$g]="$err"
  fi
  return 1
}

# --once 专用: 本地无密钥则生成；用密码登录远程，把公钥追加到 authorized_keys（ssh 会提示输入密码）
setup_key() {
  local g=$1 pub="$KEY_FILE.pub"
  if [ ! -f "$pub" ]; then
    echo "👉 本地没有密钥，生成: $KEY_FILE"
    ssh-keygen -t ed25519 -f "$KEY_FILE" -N "" -q || return 1
  fi
  echo "👉 正在配置 ${G_HOST[$g]} 的免密登录，需要时请输入远程密码"
  ssh -p "$(port_of "$g")" -o ConnectTimeout=10 "${G_HOST[$g]}" \
    'mkdir -p ~/.ssh && chmod 700 ~/.ssh && touch ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys && key=$(cat) && { grep -qxF "$key" ~/.ssh/authorized_keys || echo "$key" >> ~/.ssh/authorized_keys; }' \
    < "$pub" || return 1
  check_login "$g"
}

# 确保该远程可免密登录: --once 下失败则自动配置，守护模式下失败则仅报错
ensure_login() {
  local g=$1
  check_login "$g" && return 0
  [ "$ONCE" -eq 1 ] || return 1
  setup_key "$g"
}

# 仅文件有远程比对（内容哈希 + 权限）；目录无法低成本比对，始终视为需要同步
item_matches() {
  local k=$1 src="${S_SRC[$1]}" g="${S_GROUP[$1]}" mode="${S_MODE[$1]}" want remote_out
  [ -f "$src" ] || return 1
  want=$(local_state "$src")
  remote_out=$(rssh "$g" "sha256sum '${S_DST[$k]}' 2>/dev/null | cut -d' ' -f1; stat -c %a '${S_DST[$k]}' 2>/dev/null || stat -f %Lp '${S_DST[$k]}' 2>/dev/null" || true)
  if [ -n "$mode" ]; then
    [ "$remote_out" = "$want"$'\n'"$mode" ]
  else
    [ "$(printf '%s\n' "$remote_out" | head -1)" = "$want" ]
  fi
}

# 文件: 先传到 .tmp 再 mv，避免远程服务读到写了一半的文件；目录: tar 流式覆盖解压
sync_item() {
  local k=$1 src="${S_SRC[$1]}" g="${S_GROUP[$1]}" dst="${S_DST[$1]}" mode="${S_MODE[$1]}" host port
  host="${G_HOST[$g]}"
  port=$(port_of "$g")
  if [ -d "$src" ]; then
    rssh "$g" "mkdir -p '$dst'" || return 1
    tar -C "$src" -cf - . | ssh -p "$port" -o BatchMode=yes -o ConnectTimeout=10 "$host" "tar -C '$dst' -xf -" || return 1
    if [ -n "$mode" ]; then
      rssh "$g" "find '$dst' -type f -exec chmod $mode {} +" || return 1
    fi
  else
    rssh "$g" "mkdir -p '$(dirname "$dst")'" || return 1
    scp -P "$port" -p -q -o BatchMode=yes "$src" "$host:$dst.tmp" || return 1
    if [ -n "$mode" ]; then
      rssh "$g" "chmod $mode '$dst.tmp'" || return 1
    fi
    rssh "$g" "mv -f '$dst.tmp' '$dst'" || return 1
  fi
}

# 该远程的后置命令: 按配置顺序各执行一次，单条失败只告警
run_after() {
  local g=$1 k
  for k in "${!C_CMD[@]}"; do
    [ "${C_GROUP[$k]}" = "$g" ] || continue
    if rssh "$g" "${C_CMD[$k]}"; then
      echo "✅ $host 执行成功: ${C_CMD[$k]}"
    else
      echo "⚠️ $host 执行失败: ${C_CMD[$k]}"
    fi
  done
}

# 处理一台远程的一批同步: 只同步有变化的项；只要本批有成功项，就执行该远程的后置命令一次
# 有失败项时返回 1（失败项守护模式下下个周期自动重试）
sync_group() {
  local g=$1 k src host="${G_HOST[$1]}" state ok=0 failed=0
  ensure_login "$g" || return 1
  for k in "${!S_SRC[@]}"; do
    [ "${S_GROUP[$k]}" = "$g" ] || continue
    src="${S_SRC[$k]}"
    if [ "$ONCE" -eq 1 ]; then
      if item_matches "$k"; then
        echo "✅ $src 与 $host:${S_DST[$k]} 一致，无需同步"
        continue
      fi
    else
      [ -e "$src" ] || continue
      state=$(local_state "$src")
      [ "$state" != "${S_STATE[$k]}" ] || continue
      echo "👉 $src 有变化，同步到 $host:${S_DST[$k]}"
    fi
    if sync_item "$k"; then
      [ "$ONCE" -eq 1 ] || S_STATE[$k]="$state"
      ok=$((ok + 1))
      echo "✅ 已同步: $src -> $host:${S_DST[$k]}"
    else
      failed=$((failed + 1))
      echo "❌ 同步 $src 到 $host 失败"
    fi
  done
  [ "$ok" -eq 0 ] || run_after "$g"
  [ "$failed" -eq 0 ]
}


if [ "$ONCE" -eq 1 ]; then
  status=0
  for g in "${!G_HOST[@]}"; do
    sync_group "$g" || status=1
  done
  exit "$status"
fi

# 守护模式: 每 INTERVAL 秒检测各同步项变化，变化才同步；失败项下个周期自动重试
echo "👉 守护模式: ${#G_HOST[@]} 台远程，${#S_SRC[@]} 个同步项，检测间隔 ${INTERVAL}s"

while true; do
  for g in "${!G_HOST[@]}"; do
    sync_group "$g" || true
  done
  sleep "$INTERVAL"
done
