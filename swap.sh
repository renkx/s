#!/usr/bin/env bash
set -Eeuo pipefail

# zram 压缩交换（默认 auto，仅对 ≤600MB 且内核支持的节点自动启用）：
#   ZRAM_MODE=off|auto|on   off=强制不启用；auto=小内存且内核支持时启用（默认）；on=全节点强制尝试
#   ZRAM_DISK_MB=N          手动指定 zram 容量(MB)，统一受 192MB / 内存 50% / calc_swap_mb 上限约束
#   ZRAM_COMP=NAME          压缩算法，默认 lz4（内核不支持时回退 lz4 / 跳过）
#   ZRAM_PRIORITY=N         zram swap 优先级，默认 100；/swapfile 使用负优先级(pri=-2)作兜底
Green="\033[32m"
Font="\033[0m"
Red="\033[31m"
Yellow="\033[33m"

SWAPFILE="/swapfile"
FSTAB="/etc/fstab"
ALPINE_SWAP_START="/etc/local.d/swap.start"
ZRAM_MODE="${ZRAM_MODE:-auto}"
ZRAM_DISK_MB="${ZRAM_DISK_MB:-}"
ZRAM_COMP="${ZRAM_COMP:-lz4}"
ZRAM_PRIORITY="${ZRAM_PRIORITY:-100}"
ZRAM_HELPER="/usr/local/sbin/swap-zram.sh"
ZRAM_SYSTEMD_UNIT="/etc/systemd/system/swap-zram.service"
ZRAM_MODULES_LOAD="/etc/modules-load.d/swap-zram.conf"
ZRAM_ALPINE_START="/etc/local.d/swap.zram.start"
ZRAM_ALPINE_STOP="/etc/local.d/swap.zram.stop"
temp_swap=""

cleanup(){
  if [ -n "$temp_swap" ] && [ -f "$temp_swap" ]; then
      rm -f "$temp_swap"
  fi
}
trap cleanup EXIT

die(){
  echo -e "${Red}错误：$*${Font}" >&2
  exit 1
}

# root权限
root_need(){
    if [[ $EUID -ne 0 ]]; then
        die "请以 root 权限运行此脚本"
    fi
}

# 检测ovz
ovz_no(){
    if [[ -d "/proc/vz" ]]; then
        die "当前 VPS 基于 OpenVZ，不受支持"
    fi
}

# 显示内存和 swap
show_mem_swap(){
  echo -e "\n${Green}=== 当前内存和 swap 状态 ===${Font}"
  # 直接读 /proc/meminfo，不依赖 procps 的 free（裸系统常未安装 procps）
  mem_info=$(LC_ALL=C awk '
      /^MemTotal:/{t=$2} /^MemFree:/{f=$2} /^Buffers:/{b=$2}
      /^Cached:/{c=$2} /^SReclaimable:/{s=$2}
      END{ if(t>0){u=t-f-b-c-s; printf "%.2f/%.2f MB (%.2f%%)", u/1024, t/1024, u*100/t} }
  ' /proc/meminfo)
  echo -e "当前物理内存: ${Green}$mem_info${Font}"

  swap_total=$(LC_ALL=C awk '/^SwapTotal:/{print int($2/1024)}' /proc/meminfo)
  swap_used=$(LC_ALL=C awk '/^SwapTotal:/{t=$2} /^SwapFree:/{print int((t-$2)/1024)}' /proc/meminfo)
  swap_total=${swap_total:-0}
  swap_used=${swap_used:-0}
  swap_percentage=$(( swap_total==0 ? 0 : swap_used * 100 / swap_total ))

  echo -e "当前 swap 状态:"
  if [ "$swap_total" -eq 0 ]; then
      echo -e "  ${Yellow}无 swap${Font}"
  else
      LC_ALL=C awk 'NR>1 {printf "  %-15s %-8.0f MB  已用 %-8.0f MB\n", $1, $3/1024, $4/1024}' /proc/swaps
      echo -e "  总计: ${swap_used}/${swap_total} MB (${swap_percentage}%)"
  fi
  if [ -r /sys/block/zram0/mm_stat ]; then
      LC_ALL=C awk '
          NR==1 {
              orig=$1; comp=$2
              if (orig>0 && comp>0) {
                  printf "  zram 压缩率: %.2f:1 (原始 %.1f MB → 占用 %.1f MB)\n", orig/comp, orig/1024/1024, comp/1024/1024
              }
          }
      ' /sys/block/zram0/mm_stat
  fi
  echo -e "================================\n"
}

# 是否已启用指定 swap
is_swap_active(){
  local target=$1
  LC_ALL=C awk -v target="$target" 'NR>1 && $1==target {found=1} END{exit(found ? 0 : 1)}' /proc/swaps
}

# 从 fstab 删除所有 swap 行，并保留注释和其他条目
remove_all_swap_fstab(){
  [ -f "$FSTAB" ] || die "找不到 $FSTAB"
  local tmp
  tmp=$(mktemp "${FSTAB}.tmp.XXXXXX") || die "无法创建 $FSTAB 临时文件"
  if ! LC_ALL=C awk '! /^[[:space:]]*(#|$)/ && $3=="swap" {next} {print}' "$FSTAB" > "$tmp"; then
      rm -f "$tmp"
      die "读取 $FSTAB 失败"
  fi
  chmod --reference="$FSTAB" "$tmp" 2>/dev/null || chmod 0644 "$tmp"
  mv -f "$tmp" "$FSTAB" || die "更新 $FSTAB 失败"
}

# 只删除 /swapfile 旧条目，再追加唯一条目
set_swapfile_fstab(){
  [ -f "$FSTAB" ] || die "找不到 $FSTAB"
  local tmp
  tmp=$(mktemp "${FSTAB}.tmp.XXXXXX") || die "无法创建 $FSTAB 临时文件"
  if ! LC_ALL=C awk '
      /^[[:space:]]*(#|$)/ {print; next}
      $1=="/swapfile" && $3=="swap" {next}
      {print}
      END {print "/swapfile none swap sw,pri=-2 0 0"}
  ' "$FSTAB" > "$tmp"; then
      rm -f "$tmp"
      die "读取 $FSTAB 失败"
  fi
  chmod --reference="$FSTAB" "$tmp" 2>/dev/null || chmod 0644 "$tmp"
  mv -f "$tmp" "$FSTAB" || die "更新 $FSTAB 失败"
}

ensure_alpine_swap_start(){
  [ -f /etc/alpine-release ] || return 0
  [ -d /etc/local.d ] || mkdir -p /etc/local.d
  touch "$ALPINE_SWAP_START"
  if ! grep -Fqx 'swapon /swapfile' "$ALPINE_SWAP_START"; then
      printf '%s\n' 'swapon /swapfile' >> "$ALPINE_SWAP_START"
  fi
  chmod 0755 "$ALPINE_SWAP_START"
  if command -v rc-update >/dev/null 2>&1; then
      rc-update add local >/dev/null 2>&1 || die "rc-update 添加 local 服务失败"
  fi
}

remove_alpine_swap_start(){
  [ -f "$ALPINE_SWAP_START" ] || return 0
  local tmp
  tmp=$(mktemp "${ALPINE_SWAP_START}.tmp.XXXXXX") || die "无法创建 Alpine 启动脚本临时文件"
  if ! awk '$0!="swapon /swapfile" && $0!="nohup swapon /swapfile" {print}' "$ALPINE_SWAP_START" > "$tmp"; then
      rm -f "$tmp"
      die "读取 $ALPINE_SWAP_START 失败"
  fi
  chmod 0755 "$tmp"
  mv -f "$tmp" "$ALPINE_SWAP_START"
}

# 清理所有当前启用的 swap，并从启动配置中移除
clear_all_swap(){
  echo -e "${Red}正在关闭并清理所有 swap...${Font}"
  local active=()
  mapfile -t active < <(LC_ALL=C awk 'NR>1 {print $1}' /proc/swaps)
  # bash<4.4 下空数组 + set -u 会触发 unbound variable，先判空返回
  if [ "${#active[@]}" -eq 0 ]; then
      echo -e "${Yellow}当前没有已启用的 swap${Font}"
  fi
  local swap
  for swap in ${active[@]+"${active[@]}"}; do
      echo -e "正在关闭 ${swap}"
      swapoff "$swap" || die "关闭 swap $swap 失败"
  done

  remove_all_swap_fstab
  remove_alpine_swap_start
  remove_zram_boot_hook

  if [ -L "$SWAPFILE" ]; then
      rm -f "$SWAPFILE" || die "删除旧的 /swapfile 符号链接失败"
  elif [ -e "$SWAPFILE" ] && [ ! -f "$SWAPFILE" ]; then
      die "$SWAPFILE 存在但不是普通文件，已停止以避免误删"
  elif [ -f "$SWAPFILE" ]; then
      rm -f "$SWAPFILE" || die "删除旧的 /swapfile 失败"
  fi

  echo -e "${Green}所有 swap 已安全关闭并清理完启动配置。${Font}"
}

validate_swap_mb(){
  local value=$1
  if ! [[ "$value" =~ ^[0-9]+$ ]]; then
      die "输入无效，请输入大于 0 的纯数字"
  fi
  while [ "${#value}" -gt 1 ] && [ "${value#0}" != "$value" ]; do
      value=${value#0}
  done
  if [ "$value" -le 0 ]; then
      die "swap 大小必须大于 0 MB"
  fi
  if [ "${#value}" -gt 7 ]; then
      die "单次创建不能超过 1048576 MB（1 TB）"
  fi
  if [ "$value" -gt 1048576 ]; then
      die "单次创建不能超过 1048576 MB（1 TB）"
  fi
  REPLY_SWAP_MB=$value
}

# 判断 swap 目标所在文件系统是否为 btrfs。btrfs 的写时复制(CoW)会让 swap 文件产生
# 空洞，内核拒绝挂载(报 Invalid argument)，必须先 chattr +C 关闭 CoW 再写入真实数据。
is_btrfs(){
    [ "$(LC_ALL=C stat -f -c %T "$(dirname "$SWAPFILE")" 2>/dev/null)" = "btrfs" ]
}

# 创建或调整 /swapfile；重复执行相同大小不会重建
ensure_swapfile(){
  local new_swap=$1
  validate_swap_mb "$new_swap"
  new_swap=$REPLY_SWAP_MB

  local desired_bytes=$((new_swap * 1024 * 1024))
  local current_bytes=0
  if [ -L "$SWAPFILE" ]; then
      die "$SWAPFILE 是符号链接，已停止以避免误操作"
  elif [ -e "$SWAPFILE" ] && [ ! -f "$SWAPFILE" ]; then
      die "$SWAPFILE 存在但不是普通文件"
  elif [ -f "$SWAPFILE" ]; then
      current_bytes=$(LC_ALL=C wc -c < "$SWAPFILE" 2>/dev/null) || die "无法读取 $SWAPFILE 大小"
      current_bytes=${current_bytes//[[:space:]]/}
  fi

  # 空间检查放在"大小相同则跳过"之后；替换时旧文件的空间也计入可用
  local available_kb
  available_kb=$(LC_ALL=C df -Pk / | awk 'NR==2 {print $4+0}')
  [ -n "$available_kb" ] && [ "$available_kb" -gt 0 ] || die "无法检测根目录可用空间"
  available_kb=$((available_kb + current_bytes / 1024))

  local reserve_kb=$((512 * 1024))
  local desired_kb=$((new_swap * 1024))
  if [ "$desired_kb" -gt $((available_kb - reserve_kb)) ]; then
      local max_swap_mb=$(( (available_kb - reserve_kb) / 1024 ))
      if [ "$max_swap_mb" -lt 0 ]; then
          max_swap_mb=0
      fi
      die "可用磁盘空间不足：为避免磁盘耗尽，至少需保留 512 MB，最大可创建约 ${max_swap_mb} MB"
  fi

  if [ "$current_bytes" -eq "$desired_bytes" ]; then
      echo -e "${Green}[INFO]${Font} $SWAPFILE 已是 ${new_swap} MB，无需重建"
      chmod 0600 "$SWAPFILE" || die "设置 $SWAPFILE 权限失败"
      set_swapfile_fstab
      ensure_alpine_swap_start
      if is_swap_active "$SWAPFILE"; then
          echo -e "${Green}[INFO]${Font} $SWAPFILE 已处于启用状态"
      else
          mkswap "$SWAPFILE" >/dev/null || die "初始化 $SWAPFILE 为 swap 失败"
          swapon "$SWAPFILE" || die "挂载 $SWAPFILE 失败"
      fi
      show_mem_swap
      return 0
  fi

  if [ "$current_bytes" -gt 0 ]; then
      echo -e "${Yellow}[INFO]${Font} $SWAPFILE 当前为 $((current_bytes / 1024 / 1024)) MB，目标为 ${new_swap} MB，将安全替换"
  fi

  temp_swap="${SWAPFILE}.tmp.$$"
  rm -f "$temp_swap"

  echo -e "正在创建 $SWAPFILE (${Green}${new_swap}${Font} MB)..."
  # btrfs: 先 touch 再 chattr +C 关闭 CoW，然后必须用 dd 写真实数据(fallocate 不产生数据块)
  if is_btrfs; then
      : > "$temp_swap" || die "无法创建 $SWAPFILE 临时文件"
      chattr +C "$temp_swap" 2>/dev/null || echo -e "${Yellow}[WARN]${Font} chattr +C 失败，btrfs 上 swap 可能无法启用"
      dd if=/dev/zero of="$temp_swap" bs=1M count="$new_swap" conv=fsync status=none || die "创建 swap 临时文件失败"
  elif command -v fallocate >/dev/null 2>&1; then
      if ! fallocate -l "${new_swap}M" "$temp_swap"; then
          rm -f "$temp_swap"
          dd if=/dev/zero of="$temp_swap" bs=1M count="$new_swap" || die "创建 swap 临时文件失败"
      fi
  else
      dd if=/dev/zero of="$temp_swap" bs=1M count="$new_swap" || die "创建 swap 临时文件失败"
  fi

  chmod 0600 "$temp_swap" || die "设置 swap 临时文件权限失败"
  mkswap "$temp_swap" >/dev/null || die "初始化 swap 临时文件失败"
  if is_swap_active "$SWAPFILE"; then
      swapoff "$SWAPFILE" || die "关闭旧的 $SWAPFILE 失败"
  fi
  mv -f "$temp_swap" "$SWAPFILE" || die "替换 $SWAPFILE 失败"
  temp_swap=""

  set_swapfile_fstab
  ensure_alpine_swap_start
  swapon "$SWAPFILE" || die "挂载 $SWAPFILE 失败"

  if ! is_swap_active "$SWAPFILE"; then
      die "$SWAPFILE 未能成功挂载"
  fi

  echo -e "${Green}$SWAPFILE 已成功挂载并可在开机自动启用。${Font}"
  echo -e "虚拟内存大小已调整为 ${Green}${new_swap}${Font} MB"
  show_mem_swap
}

# 推荐 swap 大小（MB），输出到 stdout：
# 内存 ≤1G 取 1G，≤2G 取等同内存，其余取 2G；再不超过根目录总容量的 10%，
# 以及根目录可用空间（已有的 /swapfile 会被替换，计入可用）减 512 MB。
# 低于 256 MB 输出 0 表示跳过。
calc_swap_mb(){
    local mem_mb avail_mb total_mb existing_mb target cap
    mem_mb=$(LC_ALL=C awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo)
    avail_mb=$(LC_ALL=C df -Pk / | awk 'NR==2 {print int($4/1024)}')
    total_mb=$(LC_ALL=C df -Pk / | awk 'NR==2 {print int($2/1024)}')
    existing_mb=0
    if [ -f "$SWAPFILE" ] && [ ! -L "$SWAPFILE" ]; then
        existing_mb=$(( $(LC_ALL=C wc -c < "$SWAPFILE") / 1024 / 1024 ))
    fi
    avail_mb=$((avail_mb + existing_mb))
    if [ "$mem_mb" -le 1024 ]; then
        target=1024
    elif [ "$mem_mb" -le 2048 ]; then
        target=$mem_mb
    else
        target=2048
    fi
    cap=$((total_mb / 10))
    if [ "$cap" -lt "$target" ]; then
        target=$cap
    fi
    cap=$((avail_mb - 512))
    if [ "$cap" -lt "$target" ]; then
        target=$cap
    fi
    if [ "$target" -lt 256 ]; then
        echo 0
    else
        echo "$target"
    fi
}

# 按推荐值创建 /swapfile；推荐值为 0 时只提示，不做任何改动
ensure_recommended_swapfile(){
  local recommended
  recommended=$(calc_swap_mb)
  if [ "$recommended" -le 0 ]; then
      echo -e "${Yellow}[WARN]${Font} 可用磁盘空间不足（需保留 512 MB），跳过推荐的虚拟内存设置"
      return 0
  fi
  echo -e "${Green}[INFO]${Font} 推荐虚拟内存大小: ${Green}${recommended}${Font} MB"
  ensure_swapfile "$recommended"
}

# =========================
# zram 压缩交换（默认 auto，仅 ≤600MB 节点启用）
# =========================
validate_zram_env(){
  case "$ZRAM_MODE" in
      off|auto|on) ;;
      *) die "ZRAM_MODE 只能为 off|auto|on" ;;
  esac
  if [ -n "$ZRAM_DISK_MB" ]; then
      if ! [[ "$ZRAM_DISK_MB" =~ ^[0-9]+$ ]]; then
          die "ZRAM_DISK_MB 必须为大于 0 的纯数字"
      fi
      while [ "${#ZRAM_DISK_MB}" -gt 1 ] && [ "${ZRAM_DISK_MB#0}" != "$ZRAM_DISK_MB" ]; do
          ZRAM_DISK_MB=${ZRAM_DISK_MB#0}
      done
      [ "$ZRAM_DISK_MB" -gt 0 ] || die "ZRAM_DISK_MB 必须大于 0"
  fi
  [[ "$ZRAM_COMP" =~ ^[a-zA-Z0-9_-]+$ ]] || die "ZRAM_COMP 包含非法字符"
  [[ "$ZRAM_PRIORITY" =~ ^[0-9]+$ ]] && [ "$ZRAM_PRIORITY" -le 32767 ] || die "ZRAM_PRIORITY 必须是 0~32767 的整数"
}

systemd_running(){
  [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1
}

# 原子写入配置文件；失败返回 1（不 die），便于 zram 可选能力优雅降级
write_file_if_changed(){
  local target=$1 mode=$2 tmp dir
  dir=$(dirname "$target")
  if ! mkdir -p "$dir"; then
      echo -e "${Yellow}[WARN]${Font} 无法创建目录 $dir" >&2
      return 1
  fi
  tmp=$(mktemp "${target}.tmp.XXXXXX") || { echo -e "${Yellow}[WARN]${Font} 无法创建 $target 临时文件" >&2; return 1; }
  cat > "$tmp"
  if [ -f "$target" ] && cmp -s "$target" "$tmp"; then
      rm -f "$tmp"
      chmod "$mode" "$target" 2>/dev/null || true
      return 0
  fi
  if ! chmod "$mode" "$tmp"; then
      rm -f "$tmp"
      echo -e "${Yellow}[WARN]${Font} 设置 $target 权限失败" >&2
      return 1
  fi
  if ! mv -f "$tmp" "$target"; then
      rm -f "$tmp"
      echo -e "${Yellow}[WARN]${Font} 更新 $target 失败" >&2
      return 1
  fi
}

zram_dev_active(){
  LC_ALL=C awk '$1=="/dev/zram0" {found=1} END{exit(found ? 0 : 1)}' /proc/swaps
}

zram_disksize_mb(){
  local bytes
  [ -r /sys/block/zram0/disksize ] || { echo 0; return 0; }
  bytes=$(cat /sys/block/zram0/disksize 2>/dev/null || echo 0)
  case "$bytes" in ''|*[!0-9]*) bytes=0 ;; esac
  echo $(( bytes / 1024 / 1024 ))
}

zram_comp_available(){
  local comp=$1 line
  [ -r /sys/block/zram0/comp_algorithm ] || return 1
  line=$(cat /sys/block/zram0/comp_algorithm 2>/dev/null || true)
  LC_ALL=C awk -v c="$comp" '{gsub(/[\[\]]/," "); for(i=1;i<=NF;i++) if($i==c) found=1} END{exit(found?0:1)}' <<< "$line"
}

# 计算 zram 容量（MB）：默认内存 40%，手动值以 ZRAM_DISK_MB 为准；
# 统一安全上限为 min(192MB, 内存 50%, calc_swap_mb)，低于 64MB 输出 0 表示跳过
calc_zram_mb(){
  local mem_mb target cap swap_ref half
  mem_mb=$(LC_ALL=C awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo)
  [ "$mem_mb" -gt 0 ] || { echo 0; return 0; }
  swap_ref=$(calc_swap_mb)
  cap=192
  half=$((mem_mb * 50 / 100))
  if [ "$half" -lt "$cap" ]; then
      cap=$half
  fi
  if [ "$swap_ref" -gt 0 ] && [ "$swap_ref" -lt "$cap" ]; then
      cap=$swap_ref
  fi
  if [ -n "$ZRAM_DISK_MB" ]; then
      target=$ZRAM_DISK_MB
  else
      target=$((mem_mb * 40 / 100))
  fi
  if [ "$target" -gt "$cap" ]; then
      echo -e "${Yellow}[WARN]${Font} zram 目标 ${target} MB 超过安全上限 ${cap} MB，已按上限调整" >&2
      target=$cap
  fi
  if [ "$target" -lt 64 ]; then
      echo 0
  else
      echo "$target"
  fi
}

# 生成开机钩子（systemd/modules-load 或 Alpine local），并启用服务
install_zram_boot_hook(){
  local desired_mb=$1 comp=$2
  if ! write_file_if_changed "$ZRAM_HELPER" 0755 <<EOF
#!/bin/sh
# 由 swap.sh 生成：开机重建 zram 压缩交换（重启后清空属正常行为，swap 不保存业务数据）
set -eu
ZRAM_MB="$desired_mb"
ZRAM_COMP="$comp"
ZRAM_PRIO="$ZRAM_PRIORITY"

case "\${1:-apply}" in
  apply)
    modprobe zram num_devices=1 >/dev/null 2>&1 || true
    [ -w /sys/block/zram0/disksize ] || exit 0
    if grep -q '^/dev/zram0[[:space:]]' /proc/swaps; then
      current=\$(cat /sys/block/zram0/disksize)
      want=\$((ZRAM_MB * 1024 * 1024))
      if [ "\$current" = "\$want" ]; then exit 0; fi
      swapoff /dev/zram0
    fi
    printf '%s\n' "\$ZRAM_COMP" > /sys/block/zram0/comp_algorithm 2>/dev/null || true
    printf '%s\n' "\$((ZRAM_MB * 1024 * 1024))" > /sys/block/zram0/disksize
    mkswap /dev/zram0 >/dev/null
    swapon -p "\$ZRAM_PRIO" /dev/zram0
    ;;
  stop)
    if grep -q '^/dev/zram0[[:space:]]' /proc/swaps; then
      swapoff /dev/zram0
    fi
    ;;
  *)
    echo "usage: \$0 [apply|stop]" >&2
    exit 1
    ;;
esac
EOF
  then
      echo -e "${Yellow}[WARN]${Font} 写入 $ZRAM_HELPER 失败，zram 本次生效但重启后不会自动恢复"
      return 0
  fi

  if [ -f /etc/alpine-release ]; then
      write_file_if_changed "$ZRAM_ALPINE_START" 0755 <<EOF || echo -e "${Yellow}[WARN]${Font} 写入 $ZRAM_ALPINE_START 失败"
#!/bin/sh
[ -x "$ZRAM_HELPER" ] && "$ZRAM_HELPER" apply
EOF
      write_file_if_changed "$ZRAM_ALPINE_STOP" 0755 <<EOF || echo -e "${Yellow}[WARN]${Font} 写入 $ZRAM_ALPINE_STOP 失败"
#!/bin/sh
[ -x "$ZRAM_HELPER" ] && "$ZRAM_HELPER" stop
EOF
      if command -v rc-update >/dev/null 2>&1; then
          rc-update add local >/dev/null 2>&1 || echo -e "${Yellow}[WARN]${Font} rc-update 添加 local 服务失败"
      fi
  else
      write_file_if_changed "$ZRAM_MODULES_LOAD" 0644 <<'EOF' || echo -e "${Yellow}[WARN]${Font} 写入 $ZRAM_MODULES_LOAD 失败"
zram
EOF
      write_file_if_changed "$ZRAM_SYSTEMD_UNIT" 0644 <<EOF || echo -e "${Yellow}[WARN]${Font} 写入 $ZRAM_SYSTEMD_UNIT 失败"
[Unit]
Description=zram compressed swap
After=systemd-modules-load.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$ZRAM_HELPER apply
ExecStop=$ZRAM_HELPER stop

[Install]
WantedBy=multi-user.target
EOF
      if systemd_running; then
          systemctl daemon-reload >/dev/null 2>&1 || true
          systemctl enable swap-zram.service >/dev/null 2>&1 || true
      fi
  fi
}

remove_zram_boot_hook(){
  if systemd_running; then
      systemctl disable swap-zram.service >/dev/null 2>&1 || true
      systemctl daemon-reload >/dev/null 2>&1 || true
  fi
  rm -f -- "$ZRAM_SYSTEMD_UNIT" "$ZRAM_MODULES_LOAD" "$ZRAM_ALPINE_START" "$ZRAM_ALPINE_STOP" "$ZRAM_HELPER"
}

# 按 ZRAM_MODE 启用 zram；内核不支持或权限不足时警告并回退到 /swapfile
ensure_zram(){
  local mem_mb desired_mb current_mb comp
  case "$ZRAM_MODE" in
      off)
          # 确保 off 是彻底的关闭：移除旧钩子，避免重启后又被拉起
          if [ -e "$ZRAM_HELPER" ] || [ -e "$ZRAM_SYSTEMD_UNIT" ] || [ -e "$ZRAM_MODULES_LOAD" ] \
             || [ -e "$ZRAM_ALPINE_START" ] || [ -e "$ZRAM_ALPINE_STOP" ]; then
              echo -e "${Green}[INFO]${Font} ZRAM_MODE=off，清理此前生成的 zram 开机钩子"
              remove_zram_boot_hook
          fi
          if zram_dev_active; then
              if swapoff /dev/zram0; then
                  echo -e "${Green}[INFO]${Font} 已关闭 /dev/zram0"
              else
                  echo -e "${Yellow}[WARN]${Font} 关闭 /dev/zram0 失败，当前会话仍保留该 swap"
              fi
          fi
          return 0
          ;;
      auto)
          mem_mb=$(LC_ALL=C awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo)
          if [ "$mem_mb" -gt 600 ]; then
              echo -e "${Green}[INFO]${Font} 内存 ${mem_mb}MB，ZRAM_MODE=auto 仅对 ≤600MB 节点启用 zram"
              return 0
          fi
          ;;
  esac

  if [ ! -e /sys/block/zram0 ]; then
      if ! modprobe zram num_devices=1 >/dev/null 2>&1; then
          echo -e "${Yellow}[WARN]${Font} 无法加载 zram 模块，仅使用 /swapfile"
          return 0
      fi
  fi
  if [ ! -w /sys/block/zram0/disksize ]; then
      echo -e "${Yellow}[WARN]${Font} /sys/block/zram0/disksize 不可写，仅使用 /swapfile"
      return 0
  fi

  desired_mb=$(calc_zram_mb)
  if [ "$desired_mb" -le 0 ]; then
      echo -e "${Yellow}[WARN]${Font} zram 安全容量不足 64MB，跳过 zram"
      return 0
  fi

  current_mb=$(zram_disksize_mb)
  if zram_dev_active; then
      if [ "$current_mb" -eq "$desired_mb" ]; then
          echo -e "${Green}[INFO]${Font} /dev/zram0 已启用（${current_mb} MB），无需重建"
          install_zram_boot_hook "$desired_mb" "$ZRAM_COMP"
          show_mem_swap
          return 0
      fi
      echo -e "${Yellow}[INFO]${Font} /dev/zram0 容量 ${current_mb} MB → ${desired_mb} MB，将重建"
      if ! swapoff /dev/zram0; then
          echo -e "${Yellow}[WARN]${Font} 关闭旧 /dev/zram0 失败，保留现有 swap 配置"
          return 0
      fi
  fi

  comp=$ZRAM_COMP
  if ! zram_comp_available "$comp"; then
      echo -e "${Yellow}[WARN]${Font} 压缩算法 $comp 不可用，尝试回退 lz4"
      comp=lz4
      if ! zram_comp_available "$comp"; then
          echo -e "${Yellow}[WARN]${Font} lz4 亦不可用，仅使用 /swapfile"
          return 0
      fi
  fi
  printf '%s\n' "$comp" > /sys/block/zram0/comp_algorithm 2>/dev/null || true

  if ! printf '%s\n' "$((desired_mb * 1024 * 1024))" > /sys/block/zram0/disksize; then
      echo -e "${Yellow}[WARN]${Font} 设置 zram disksize 失败，仅使用 /swapfile"
      return 0
  fi
  if ! mkswap /dev/zram0 >/dev/null; then
      echo -e "${Yellow}[WARN]${Font} mkswap /dev/zram0 失败，仅使用 /swapfile"
      return 0
  fi
  if ! swapon -p "$ZRAM_PRIORITY" /dev/zram0; then
      echo -e "${Yellow}[WARN]${Font} swapon /dev/zram0 失败，仅使用 /swapfile"
      return 0
  fi
  echo -e "${Green}${Font} /dev/zram0 已启用（${desired_mb} MB，${comp}，优先级 ${ZRAM_PRIORITY}）"
  install_zram_boot_hook "$desired_mb" "$comp"
  show_mem_swap
}

# 主菜单
main(){
    root_need
    ovz_no
    validate_zram_env

    if [ "$#" -gt 1 ]; then
        die "最多只能传入一个参数：swap 大小（MB）"
    fi

    if [ -n "${1:-}" ]; then
        if [ "$1" = "auto" ]; then
            echo -e "${Green}[INFO]${Font} 检测到自动推荐参数: auto"
            ensure_recommended_swapfile
            ensure_zram
        else
            echo -e "${Green}[INFO]${Font} 检测到自动创建参数: ${Green}$1${Font} MB"
            ensure_swapfile "$1"
            ensure_zram
        fi
        return
    fi

    show_mem_swap
    echo -e "1. 自动推荐大小（按内存和磁盘计算，清理所有 swap 后重建 /swapfile）"
    echo -e "2. 手动输入大小（清理所有 swap 后重建 /swapfile）"
    echo -e "0. 退出"
    # 交互输入：stdin 是终端时直读；stdin 被上游菜单占用时读 /dev/tty（不设超时，
    # 否则用户思考超过几秒就会被误判失败）；无控制终端时打开 /dev/tty 会立即失败，
    # 此时回退读 stdin 以支持管道/容器输入
    if [ -t 0 ]; then
        IFS= read -r -p "请选择(0/1/2): " choice
    elif ! IFS= read -r -p "请选择(0/1/2): " choice < /dev/tty 2>/dev/null; then
        IFS= read -r -p "请选择(0/1/2): " choice || die "无法读取输入（无终端且标准输入已关闭），请改用参数 auto 或指定大小"
    fi
    case "$choice" in
        1)
            local recommended
            recommended=$(calc_swap_mb)
            if [ "$recommended" -le 0 ]; then
                echo -e "${Yellow}[WARN]${Font} 可用磁盘空间不足（需保留 512 MB），未做任何改动"
                return 0
            fi
            echo -e "${Green}[INFO]${Font} 推荐虚拟内存大小: ${Green}${recommended}${Font} MB"
            clear_all_swap
            ensure_swapfile "$recommended"
            ensure_zram
            ;;
        2)
            clear_all_swap
            if [ -t 0 ]; then
                IFS= read -r -p "请输入新的虚拟内存大小(MB): " new_swap
            elif ! IFS= read -r -p "请输入新的虚拟内存大小(MB): " new_swap < /dev/tty 2>/dev/null; then
                IFS= read -r -p "请输入新的虚拟内存大小(MB): " new_swap || die "无法读取输入（无终端且标准输入已关闭）"
            fi
            ensure_swapfile "$new_swap"
            ensure_zram
            ;;
        *)
            echo "已取消"
            ;;
    esac
}

main "$@"