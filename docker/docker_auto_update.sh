#!/bin/bash
set -u
set -o pipefail

# ===== 单实例锁：防止手动执行与每小时 cron 重叠，导致同一批容器被并发 rm/up 或互抢临时文件/日志 =====
# 用非阻塞 flock，拿不到锁说明已有实例在跑，直接退出（对幂等定时任务来说退出是安全的）
if command -v flock >/dev/null 2>&1; then
  exec 9>"/var/lock/docker_auto_update.lock" 2>/dev/null || exec 9>"/tmp/docker_auto_update.lock"
  if ! flock -n 9; then
    echo "ℹ️ 已有一个 docker_auto_update 实例在运行，本次退出"
    exit 0
  fi
fi

COMPOSE_DIRS=("$@")

# 获取跟路径
HOME_DIR="${HOME:-/root}"
# 最后生成的本地脚本文件
RUNNER="$HOME_DIR/docker_auto_update.sh"

LOG="/var/log/docker_auto_update.log"
LOGROTATE_CONF="/etc/logrotate.d/docker_auto_update"

# 终端可见 + 写日志
log() {
  local msg
  msg="$(date '+%F %T') $1"
  echo "$msg" | tee -a "$LOG"
}

# 有效compose目录
VALID_COMPOSE_DIRS=()
# 校验compose目录
for dir in ${COMPOSE_DIRS[@]+"${COMPOSE_DIRS[@]}"}; do
  if [ ! -d "$dir" ]; then
    log "❌ directory not found: $dir"
    continue
  fi

  if [ ! -f "$dir/docker-compose.yml" ] && [ ! -f "$dir/compose.yml" ]; then
    log "❌ no compose file in $dir"
    continue
  fi

  VALID_COMPOSE_DIRS+=("$dir")
done

# ===== 前置校验：日志/runner 必须可写，否则 log() 里的 tee 会静默失败、cron 又丢弃 stderr，整轮空跑且毫无提示 =====
preflight() {
  local dir
  # 日志文件所在目录是否可写（文件不存在时以目录可写为准）
  dir="$(dirname "$LOG")"
  if [ ! -w "$dir" ]; then
    log "❌ 日志目录不可写: ${dir}（通常需要 root 或 docker 组权限）"
    exit 1
  fi
  if [ -e "$LOG" ] && [ ! -w "$LOG" ]; then
    log "❌ 日志文件不可写: $LOG"
    exit 1
  fi
  # runner 所在目录是否可写
  if [ ! -w "$(dirname "$RUNNER")" ]; then
    log "❌ runner 目录不可写: $(dirname "$RUNNER")"
    exit 1
  fi
  # docker 是否可用
  if ! docker info >/dev/null 2>&1; then
    log "❌ 无法访问 Docker daemon（未运行或当前用户无权限）"
    exit 1
  fi
}
preflight

# ===== 自动创建 logrotate 配置（只在目录可写、且配置不存在时） =====
if [ -w "$(dirname "$LOGROTATE_CONF")" ] && [ ! -f "$LOGROTATE_CONF" ]; then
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
}
EOF
fi

# 设置 crontab 任务
set_cronjob() {
  [ -f "$RUNNER" ] || {
    log "❌ runner 不存在，跳过 cron 设置"
    return 1
  }

  # 1. 生成随机分钟 (0-59)，基于主机名保证每台机器固定但各不相同
  local seed
  seed="$(hostname | cksum | cut -d' ' -f1)"
  local rand_min=$(( seed % 60 ))

  # 2. 构造命令部分和完整行
  # 路径用 %q 转义以适配 sh（含空格、引号等），cron 中 % 需转义为 \%
  # 唯一特征标识：bash $RUNNER
  local runner_q cmd_part
  runner_q="$(printf '%q' "$RUNNER")"
  cmd_part="bash $runner_q"

  # 如果有参数，拼接到命令中（每个参数单独转义，防止目录名含空格或引号时被 crontab 拆开）
  local full_cmd_with_args="$cmd_part"
  if [ "${#COMPOSE_DIRS[@]}" -gt 0 ]; then
    local d
    for d in "${COMPOSE_DIRS[@]}"; do
      full_cmd_with_args="$full_cmd_with_args $(printf '%q' "$d")"
    done
  fi
  cmd_part="${cmd_part//%/\\%}"
  full_cmd_with_args="${full_cmd_with_args//%/\\%}"

  # 最终的 cron 行：随机分钟 每小时 执行；stderr 写入日志，方便排查启动失败
  local cron_time="$rand_min * * * *"
  local full_entry="$cron_time $full_cmd_with_args > /dev/null 2>>\"$LOG\""

  # 3. 获取当前 crontab
  local current_cron
  current_cron="$(crontab -l 2>/dev/null || true)"

  # 4. 幂等检查：如果完全一致，直接返回
  if grep -qF "$full_entry" <<<"$current_cron"; then
    log "ℹ️ 任务已存在且配置一致 (时间: $cron_time)，跳过"
    return 0
  fi

  # 5. 原位替换或追加
  local new_cron
  if grep -qF "$cmd_part" <<<"$current_cron"; then
    # 发现包含 "bash $RUNNER" 的行，进行原位替换
    # 使用 ENVIRON 方式传递变量给 awk，绝对安全
    new_cron=$(export SEARCH="$cmd_part" REPLACE="$full_entry"; \
               echo "$current_cron" | awk '{ if (index($0, ENVIRON["SEARCH"]) > 0) print ENVIRON["REPLACE"]; else print $0 }')
    log "🔄 任务已原位更新 (随机分钟: $rand_min)"
  else
    # 彻底不存在，追加到末尾
    new_cron=$(printf "%s\n%s" "$current_cron" "$full_entry")
    log "✅ 任务已新增 (随机分钟: $rand_min)"
  fi

  # 6. 回写并清理空行
  echo "$new_cron" | grep -v '^$' | crontab -
}

# 生成本地可执行脚本
generate_update() {
  local tmp_runner="$RUNNER.new"
  cat > "$tmp_runner" <<'EOF'
#!/usr/bin/env bash
set -u
set -o pipefail

COMPOSE_DIRS=("$@")

# 有效compose目录
VALID_COMPOSE_DIRS=()
# 校验compose目录
for dir in ${COMPOSE_DIRS[@]+"${COMPOSE_DIRS[@]}"}; do
  if [ ! -d "$dir" ]; then
    echo "❌ directory not found: $dir"
    continue
  fi

  if [ ! -f "$dir/docker-compose.yml" ] && [ ! -f "$dir/compose.yml" ]; then
    echo "❌ no compose file in $dir"
    continue
  fi

  VALID_COMPOSE_DIRS+=("$dir")
done

# 检测网络
check_network_env() {
  [ -n "${IsGlobal:-}" ] && return

  echo "🔍 正在分析网络路由 ..."

  # 1. 核心判断：使用 Google 204 服务进行内容校验
  # -L: 跟踪重定向 (防止某些机房劫持到自己的登录页)
  # -w %{http_code}: 只输出 HTTP 状态码
  # --connect-timeout 2: 尝试建立连接的最长等待时间
  # -m 4: 整个请求（包括下载数据）的总限时
  local check_code
  check_code=$(curl -sL --connect-timeout 2 -m 4 -w "%{http_code}" "https://www.google.com/generate_204" -o /dev/null 2>/dev/null)

  if [ "$check_code" = "204" ]; then
    ENV_TIP="🌍 海外 (Global)"
    IsGlobal=1
  else
    # 2. 如果 Google 不通，尝试国内高可靠地址确认是否断网
    # 阿里或百度的 HTTPS 服务在国内是绝对稳定的
    local cn_code
    cn_code=$(curl -sL --connect-timeout 2 -m 3 -w "%{http_code}" "https://www.baidu.com" -o /dev/null 2>/dev/null)

    if [ "$cn_code" = "200" ]; then
      ENV_TIP="🇨🇳 国内 (Mainland China)"
      IsGlobal=0
    else
      ENV_TIP="🚫 网络连接异常"
      IsGlobal=0
    fi
  fi

  export IsGlobal
  echo "📍 网络定位: $ENV_TIP"
}

check_network_env

CURL_OPTS=(
  # 关键：HTTP >=400 时直接失败退出码非 0，否则 404 错误页会被当成脚本内容执行，
  # 而且 GitHub -> Gitee 的备用源逻辑永远不会触发
  --fail
  # 静默执行，不展示下载进度条
  --silent
  # 有错误提示
  --show-error
  # 自动跟随 HTTP 重定向（3xx）
  --location
  # 最多等待 6 秒建立 TCP 连接
  --connect-timeout 6
  # 整个 curl 命令最大执行时间 = 15 秒
  --max-time 15
  # 失败后自动重试 2 次
  --retry 2
  # 每次重试前等待 1 秒
  --retry-delay 1
)

GITHUB_URL="https://raw.githubusercontent.com/renkx/s/main/docker/docker_auto_update.sh"
GITEE_URL="https://gitee.com/renkx/ss/raw/main/docker/docker_auto_update.sh"

# ===== 安全临时目录（避免 /tmp 固定文件名被本地用户预置/软链投毒，也避免并发互踩）=====
umask 077
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/docker_auto_update.XXXXXX")" || {
  echo "❌ 无法创建安全临时目录"
  exit 1
}
TMP_SCRIPT="$TMP_DIR/update.sh"
TMP_ERR="$TMP_DIR/curl.err"
cleanup_tmp() { rm -rf "$TMP_DIR"; }
trap cleanup_tmp EXIT INT TERM

# 可选的 SHA256 固定校验：存在该文件时，下载的脚本必须与其中记录的哈希一致才会执行
# 生成方式：sha256sum docker_auto_update.sh | awk '{print $1}' > ~/docker_auto_update.sha256
PIN_FILE="${HOME:-/root}/docker_auto_update.sha256"

# 下载并校验：必须拿到真正的脚本（首行是 shebang），而不是 404/错误页/HTML
download_from() {
  local url="$1"
  if ! curl "${CURL_OPTS[@]}" "$url" > "$TMP_SCRIPT" 2>"$TMP_ERR"; then
    return 1
  fi
  if ! head -n 1 "$TMP_SCRIPT" | grep -q '^#!'; then
    echo "⚠️ 下载内容不像脚本（可能是错误页），拒绝执行"
    return 1
  fi
  if [ -f "$PIN_FILE" ]; then
    local expected actual
    expected="$(awk 'NR==1{print $1}' "$PIN_FILE")"
    actual="$(sha256sum "$TMP_SCRIPT" | awk '{print $1}')"
    if [ "$expected" != "$actual" ]; then
      echo "⚠️ 脚本 SHA256 与 $PIN_FILE 不一致，拒绝执行" >&2
      return 1
    fi
  fi
  return 0
}

OK_DL=0
if [[ "$IsGlobal" == "1" ]]; then
  echo "🌍 检测到海外环境，优先使用 GitHub 源：$GITHUB_URL"
  # 尝试读取 GitHub，如果失败则自动切换到 Gitee
  if download_from "$GITHUB_URL"; then
    echo "🚀 GitHub 源下载成功"
    OK_DL=1
  else
    echo "⚠️ GitHub 连接超时或失败，错误日志如下："
    cat "$TMP_ERR"
    echo "🔄 正在尝试切换到 Gitee 备用源：$GITEE_URL"
    if download_from "$GITEE_URL"; then
      echo "🚀 Gitee 备用源下载成功"
      OK_DL=1
    fi
  fi
else
  echo "🇨🇳 检测到国内环境，使用 Gitee 源：$GITEE_URL"
  if download_from "$GITEE_URL"; then
    echo "🚀 Gitee 源下载成功"
    OK_DL=1
  else
    echo "⚠️ Gitee 源下载失败，错误日志如下："
    cat "$TMP_ERR"
    # 备用：尝试 GitHub
    echo "🔄 正在尝试切换到 GitHub 备用源：$GITHUB_URL"
    if download_from "$GITHUB_URL"; then
      echo "🚀 GitHub 备用源下载成功"
      OK_DL=1
    fi
  fi
fi

if [ "$OK_DL" -ne 1 ]; then
  echo "❌ 所有更新源均不可用，执行失败" >&2
  exit 1
fi

# 直接执行下载好的临时脚本（退出时由 trap 统一清理临时目录）
if [ "${#VALID_COMPOSE_DIRS[@]}" -gt 0 ]; then
  if ! bash "$TMP_SCRIPT" "${VALID_COMPOSE_DIRS[@]}"; then
    echo "❌ 更新脚本执行失败" >&2
    exit 1
  fi
else
  if ! bash "$TMP_SCRIPT"; then
    echo "❌ 更新脚本执行失败" >&2
    exit 1
  fi
fi

EOF

  chmod +x "$tmp_runner"
  # 原子替换：旧 runner 若正在执行，保留的是旧 inode，不会被半写入的内容影响
  mv -f "$tmp_runner" "$RUNNER"
  log "✅ 已生成 cron: $RUNNER"
}

# 本次运行是否真正更新过容器/镜像（决定末尾是否只做一次清理）
CHANGED=0

# compose更新
docker_compose_update() {
  local dir="$1"
  log "===== 开始更新 compose 项目: $dir ====="
  cd "$dir" || {
    log "❌ 无法进入目录: $dir"
    return
  }

  # --- 判断是否存在 deploy.sh（用数组保存命令，避免路径含空格时靠单词拆分出错）---
  local -a COMPOSE_CMD
  if [ -f "./deploy.sh" ]; then
    chmod +x "./deploy.sh"  # 确保有执行权限
    COMPOSE_CMD=(./deploy.sh)
    log "⚡️ 检测到 deploy.sh，将使用自定义脚本执行命令"
  else
    COMPOSE_CMD=(docker compose)
  fi
  # ---------------------------------

  # 读取 compose.yml 中的 services
  local SERVICES
  SERVICES=$("${COMPOSE_CMD[@]}" config --services 2>/dev/null || true)

  [ -z "$SERVICES" ] && {
    log "⚠️ 未解析到任何 services，跳过: $dir"
    return
  }

  # 严格找出“已运行”的 services（取交集）
  local -a RUNNING_SERVICES=()
  local svc status

  for svc in $SERVICES; do
    status=$("${COMPOSE_CMD[@]}" ps "$svc" --status running --services 2>/dev/null)
    if [ -n "$status" ]; then
      # --- 校验 auto.update 标签 ---
      # 获取该服务对应容器的 ID (取第一个)
      local container_id
      container_id=$("${COMPOSE_CMD[@]}" ps -q "$svc" | head -n 1)

      if [ -n "$container_id" ]; then
        local auto_update
        auto_update=$(docker inspect -f '{{ index .Config.Labels "auto.update" }}' "$container_id" 2>/dev/null || echo "true")

        if [ "$auto_update" == "false" ]; then
          log "⏭  服务 $svc 已标记为 auto.update=false，跳过更新"
          continue
        fi
      fi
      # ---------------------------------
      RUNNING_SERVICES+=("$svc")
    fi
  done

  if [ ${#RUNNING_SERVICES[@]} -eq 0 ]; then
    log "无需要更新的已启动 service（或均被标记为跳过），跳过"
    return
  fi

  log "待更新 services: ${RUNNING_SERVICES[*]}"

  # pull 已运行 service 的镜像（检查退出码，失败记入日志，方便排查；单个失败不阻断其余）
  local pull_failed=0
  for svc in "${RUNNING_SERVICES[@]}"; do
    log "拉取镜像: $svc"
    if ! "${COMPOSE_CMD[@]}" pull "$svc" >> "$LOG" 2>&1; then
      log "⚠️ 拉取失败: ${svc}（继续，重建时可能沿用旧镜像）"
      pull_failed=$((pull_failed + 1))
    fi
  done
  [ "$pull_failed" -gt 0 ] && log "⚠️ 本项目共 $pull_failed 个 service 拉取失败"

  # 只重建待更新的 service（检查退出码；输出里出现 Created/Recreated 说明有容器被新建或重建）
  log "重建 services"
  local up_out up_rc
  up_out=$("${COMPOSE_CMD[@]}" up -d "${RUNNING_SERVICES[@]}" 2>&1); up_rc=$?
  printf '%s\n' "$up_out" >> "$LOG"
  if [ "$up_rc" -ne 0 ]; then
    log "❌ up -d 失败: ${dir}（详见日志）"
  elif [[ "$up_out" == *Created* || "$up_out" == *Recreated* ]]; then
    CHANGED=1
  fi

  log "===== 更新完成: $dir ====="
}

# docker 野生容器更新
update_docker_run_containers() {
  log "===== 开始检查 docker run 野生容器 ====="

  # 先获取符合条件的容器 ID（用 while read 兼容 bash 3.2，避免 mapfile 缺失导致崩溃）
  local -a CONTAINERS=()
  local _line cid
  while IFS= read -r _line; do
    [ -n "$_line" ] && CONTAINERS+=("$_line")
  done < <(
    docker ps \
      --filter "label=auto.update=true" \
      --format '{{.ID}}'
  )

  # 一个都没有，直接返回
  if [ "${#CONTAINERS[@]}" -eq 0 ]; then
    log "ℹ️ 未发现带 auto.update=true 标签的 docker run 野生容器，跳过"
    return
  fi

  log "发现 ${#CONTAINERS[@]} 个可自动更新的 docker run 容器"

  for cid in "${CONTAINERS[@]}"; do
    local name image run_cmd argv_b64 compose_project old_id new_id backup_name
    name=$(docker inspect -f '{{.Name}}' "$cid" | sed 's#^/##')
    image=$(docker inspect -f '{{ index .Config.Labels "auto.update.image" }}' "$cid")
    argv_b64=$(docker inspect -f '{{ index .Config.Labels "auto.update.argv" }}' "$cid")
    run_cmd=$(docker inspect -f '{{ index .Config.Labels "auto.update.run" }}' "$cid")

    if [ -z "$image" ] || { [ -z "$argv_b64" ] && [ -z "$run_cmd" ]; }; then
      log "⚠️ 跳过 ${name}（缺少 image 或 run 命令）"
      continue
    fi

    # 参数优先从 base64 编码的 label 还原（NUL 分隔，不经过 shell 解析）；
    # 旧版 label 是 shell 转义格式，只能 eval，先拒绝含命令替换、管道、分号等的内容
    local -a argv=()
    if [ -n "$argv_b64" ]; then
      local tok
      while IFS= read -r -d '' tok; do
        argv+=("$tok")
      done < <(printf '%s' "$argv_b64" | base64 -d 2>/dev/null)
    else
      # 旧版 label 含 shell 元字符时拒绝（SC2016：这里的 '$(' 是字面模式，不是展开）
      # shellcheck disable=SC2016
      case "$run_cmd" in
        *'$('*|*'`'*|*';'*|*'|'*|*'&'*|*'>'*|*'<'*)
          log "❌ 旧版 run 命令含不允许的字符，拒绝执行: $name"
          continue
          ;;
      esac
      eval "argv=($run_cmd)"
    fi

    if [ "${#argv[@]}" -lt 2 ] || [ "${argv[0]}" != "docker" ] || [ "${argv[1]}" != "run" ]; then
      log "❌ 非法 run 命令，拒绝执行: $name"
      continue
    fi

    # 跳过 compose 管理的容器（compose 的 label 也会匹配 auto.update=true，
    # 交给上面的 docker_compose_update 处理；注意 docker 的 label=!key 负向过滤在 29.x 上不生效，只能显式排除）
    compose_project=$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.project" }}' "$cid" 2>/dev/null || true)
    if [ -n "$compose_project" ]; then
      continue
    fi

    log "🔍 检查镜像: $image ($name)"
    docker pull "$image" >> "$LOG" 2>&1 || {
      log "⚠️ 镜像拉取失败，跳过: $name"
      continue
    }

    old_id=$(docker inspect -f '{{.Image}}' "$cid")
    new_id=$(docker image inspect "$image" -f '{{.Id}}')

    if [ "$old_id" = "$new_id" ]; then
      log "✅ $name 镜像未变化，跳过"
      continue
    fi

    # ===== 过滤旧的 auto.update 系列 label，并补齐 --name / -d（缺失时分别会导致每次都回滚、以及 cron 前台阻塞）=====
    local -a filtered=() body=() new_argv=()
    local idx=0 tok has_name=0 has_detach=0
    while [ "$idx" -lt ${#argv[@]} ]; do
      tok="${argv[$idx]}"
      # --label / -l 后面紧跟 auto.update* 时，整对一起丢掉
      if { [ "$tok" = "--label" ] || [ "$tok" = "-l" ]; } && [[ "${argv[$((idx + 1))]:-}" == auto.update* ]]; then
        idx=$((idx + 2))
        continue
      fi
      # --label=auto.update* 这种等号写法
      if [[ "$tok" == --label=auto.update* || "$tok" == -l=auto.update* ]]; then
        idx=$((idx + 1))
        continue
      fi
      filtered+=("$tok")
      idx=$((idx + 1))
    done

    for tok in "${filtered[@]}"; do
      case "$tok" in
        --name|--name=*) has_name=1 ;;
        --detach|-d) has_detach=1 ;;
        -[a-zA-Z]*d[a-zA-Z]*) has_detach=1 ;;
      esac
    done

    local injected=0
    for tok in "${filtered[@]}"; do
      body+=("$tok")
      if [ "$injected" -eq 0 ] && [ "$tok" = "run" ]; then
        [ "$has_name" -eq 0 ] && body+=(--name "$name")
        [ "$has_detach" -eq 0 ] && body+=(-d)
        injected=1
      fi
    done

    # 规范化后的参数（不含 auto.update label）用 base64 存回 label，下次原样还原，避免越更新越长
    local argv_b64_new
    argv_b64_new="$(printf '%s\0' "${body[@]}" | base64 | tr -d '\n')"

    # 重新注入最新的 auto.update label，插在 `run` 之后、镜像名之前
    local labeled=0
    for tok in "${body[@]}"; do
      new_argv+=("$tok")
      if [ "$labeled" -eq 0 ] && [ "$tok" = "run" ]; then
        new_argv+=(
          --label "auto.update=true"
          --label "auto.update.image=$image"
          --label "auto.update.argv=$argv_b64_new"
        )
        labeled=1
      fi
    done

    log "🔁 重建命令: ${new_argv[*]}"

    # ===== 先停旧容器并改名保留，新容器确认运行后再删，失败则回滚（stop 到新容器启动之间仍有短暂停机）=====
    backup_name="${name}.old-$(date +%s)"
    if ! docker stop "$name" >> "$LOG" 2>&1; then
      log "❌ 停止旧容器失败，跳过: $name"
      continue
    fi
    if ! docker rename "$name" "$backup_name" >> "$LOG" 2>&1; then
      log "❌ 备份改名失败，尝试启动原容器"
      docker start "$name" >> "$LOG" 2>&1 || true
      continue
    fi

    if "${new_argv[@]}" >> "$LOG" 2>&1 && [ -n "$(docker ps -qf "name=^/${name}$" 2>/dev/null)" ]; then
      log "♻️ 新容器已启动，移除旧容器 $backup_name"
      docker rm -f "$backup_name" >> "$LOG" 2>&1 || true
      CHANGED=1
      log "✅ $name 更新完成"
    else
      log "❌ 重建失败: ${name}，正在回滚到旧容器"
      docker rm -f "$name" >> "$LOG" 2>&1 || true
      if docker rename "$backup_name" "$name" >> "$LOG" 2>&1 && docker start "$name" >> "$LOG" 2>&1; then
        log "↩️ $name 已回滚并恢复运行（镜像未更新）"
      else
        log "🚨 回滚失败！旧容器保留为 ${backup_name}，请手动检查"
      fi
    fi
  done

  log "===== docker run 野生容器 更新完成 ====="
}

# 清理容器
cleanup_images() {
  log "🧹 清理未使用的 Docker 镜像"

  docker image prune -f >> "$LOG" 2>&1 || {
    log "⚠️ 镜像清理失败（忽略）"
    return 0
  }

  log "✅ 镜像清理完成"
}

generate_update
set_cronjob

if [ "${#VALID_COMPOSE_DIRS[@]}" -gt 0 ]; then
  for dir in "${VALID_COMPOSE_DIRS[@]}"; do
    docker_compose_update "$dir"
  done
else
  log "ℹ️ 未发现有效 compose 目录，跳过 compose 更新"
fi

update_docker_run_containers

# ===== 全量镜像清理只在末尾做一次，且仅当本次真正更新过才做，避免多项目重复 prune 与无谓扫描 =====
if [ "$CHANGED" -eq 1 ]; then
  cleanup_images
else
  log "ℹ️ 本次无镜像变更，跳过清理"
fi