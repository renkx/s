#!/bin/bash
set -Eeuo pipefail

if [[ -z "${HOME:-}" ]]; then
  printf '[错误] HOME 环境变量未设置\n' >&2
  exit 1
fi

PATH="/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/local/sbin:/bin:/sbin:/usr/bin:/usr/sbin:$HOME/bin${PATH:+:$PATH}"
export PATH

command_exists() {
  command -v "$1" >/dev/null 2>&1
}

if ! command_exists uname; then
  printf '[错误] 未检测到 uname，无法识别操作系统\n' >&2
  exit 1
fi

OS_TYPE=$(uname -s)

cd "$(
    cd "$(dirname "$0")" || exit
    pwd
)" || exit

Green=$'\033[32m'
Red=$'\033[31m'
GreenBG=$'\033[42;37m'
RedBG=$'\033[41;37m'
Font=$'\033[0m'

echo_info() {
  if [[ -t 1 ]]; then
    printf '%s[信息]%s %s %s\n' "$Green" "$GreenBG" "$*" "$Font"
  else
    printf '[信息] %s\n' "$*"
  fi
}

echo_ok() {
  if [[ -t 1 ]]; then
    printf '%s[OK]%s %s %s\n' "$Green" "$GreenBG" "$*" "$Font"
  else
    printf '[OK] %s\n' "$*"
  fi
}

echo_error() {
  if [[ -t 2 ]]; then
    printf '%s[错误]%s %s %s\n' "$Red" "$RedBG" "$*" "$Font" >&2
  else
    printf '[错误] %s\n' "$*" >&2
  fi
}

if [[ "$OS_TYPE" == "Linux" && -r /etc/os-release ]]; then
  # shellcheck source=/dev/null
  . /etc/os-release
fi

OS_ID=${ID:-}
OS_ID_LIKE=${ID_LIKE:-}
zshrc_file="$HOME/.zshrc"
ZSH="$HOME/.oh-my-zsh"
TEMP_ZSHRC=""
TEMP_ZSHRC_RESULT=""
TEMP_CLONE_DIR=""
OHMYZSH_REPO=""
PLUGIN_REPO_PREFIX=""
ZSHRC_START_MARKER="# >>> myzsh managed config >>>"
ZSHRC_END_MARKER="# <<< myzsh managed config <<<"

cleanup_temp_files() {
  if [[ -n "$TEMP_ZSHRC" ]] && ! rm -f "$TEMP_ZSHRC"; then
    echo_error "无法清理临时文件: $TEMP_ZSHRC"
  fi
  if [[ -n "$TEMP_ZSHRC_RESULT" ]] && ! rm -f "$TEMP_ZSHRC_RESULT"; then
    echo_error "无法清理临时文件: $TEMP_ZSHRC_RESULT"
  fi
  if [[ -n "$TEMP_CLONE_DIR" ]] && ! rm -rf "$TEMP_CLONE_DIR"; then
    echo_error "无法清理临时目录: $TEMP_CLONE_DIR"
  fi
  return 0
}
on_error() {
  echo_error "执行失败 (退出码: $1, 行: $2): $3"
  exit 1
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR
trap cleanup_temp_files EXIT

configure_repo_urls() {
  if [[ "$IsGlobal" == "1" ]]; then
    OHMYZSH_REPO="https://github.com/ohmyzsh/ohmyzsh.git"
    PLUGIN_REPO_PREFIX="https://github.com/zsh-users"
  else
    OHMYZSH_REPO="https://gitee.com/renkx/ohmyzsh.git"
    PLUGIN_REPO_PREFIX="https://gitee.com/renkx"
  fi
}

required_commands=(cat cmp install mktemp dirname rm mkdir mv grep date cp)
for required_command in "${required_commands[@]}"; do
  if ! command_exists "$required_command"; then
    echo_error "缺少必要命令: $required_command"
    exit 1
  fi
done

check_network_env() {
  local check_code cn_code

  if [[ -n "${IsGlobal:-}" ]]; then
    case "$IsGlobal" in
      1)
        echo_info "使用手动指定的 GitHub 源"
        ;;
      0)
        echo_info "使用手动指定的 Gitee 源"
        ;;
      *)
        echo_error "IsGlobal 仅支持 0 或 1，当前值: $IsGlobal"
        return 1
        ;;
    esac
    export IsGlobal
    configure_repo_urls
    return 0
  fi

  if ! command_exists curl; then
    echo_error "未检测到 curl，无法自动选择 Git 下载源；请安装 curl 或设置 IsGlobal=1/0"
    return 1
  fi

  echo_info "检测下载源连通性（不用于判断用户所在地区）..."
  check_code=$(curl -sS -L --connect-timeout 2 --max-time 4 \
    -w '%{http_code}' -o /dev/null 'https://www.google.com/generate_204' 2>/dev/null) || check_code=""

  if [[ "$check_code" == "204" ]]; then
    IsGlobal=1
    echo_info "Google 探测点可访问，选择 GitHub 源"
  else
    cn_code=$(curl -sS -L --connect-timeout 2 --max-time 3 \
      -w '%{http_code}' -o /dev/null 'https://www.baidu.com' 2>/dev/null) || cn_code=""

    if [[ "$cn_code" == "200" ]]; then
      IsGlobal=0
      echo_info "百度探测点可访问，选择 Gitee 源"
    else
      echo_error "Google 和百度探测点均不可访问；请检查网络或设置 IsGlobal=1/0 手动选择下载源"
      return 1
    fi
  fi

  export IsGlobal
  configure_repo_urls
}

configure_git_status() {
  local hide_status hide_dirty answer git_config_status
  if hide_status=$(git config --global --get oh-my-zsh.hide-status); then
    :
  else
    git_config_status=$?
    if (( git_config_status != 1 )); then
      echo_error "读取全局 Git 配置 oh-my-zsh.hide-status 失败"
      return 1
    fi
    hide_status=""
  fi
  if hide_dirty=$(git config --global --get oh-my-zsh.hide-dirty); then
    :
  else
    git_config_status=$?
    if (( git_config_status != 1 )); then
      echo_error "读取全局 Git 配置 oh-my-zsh.hide-dirty 失败"
      return 1
    fi
    hide_dirty=""
  fi

  if [[ "$hide_status" == "1" && "$hide_dirty" == "1" ]]; then
    echo_info "Git 状态检查优化已配置"
    return 0
  fi

  if [[ "${CONFIGURE_GIT_STATUS:-}" != "1" ]]; then
    if [[ -t 0 ]]; then
      read -r -p "是否设置全局 Git 配置以隐藏 Oh My Zsh 状态检查？[y/N] " answer
      case "$answer" in
        y|Y|yes|YES) ;;
        *) echo_info "跳过全局 Git 配置"; return 0 ;;
      esac
    else
      echo_info "非交互模式跳过全局 Git 配置；设置 CONFIGURE_GIT_STATUS=1 可启用"
      return 0
    fi
  fi

  if ! git config --global --replace-all oh-my-zsh.hide-status 1 ||
     ! git config --global --replace-all oh-my-zsh.hide-dirty 1; then
    echo_error "写入全局 Git 配置失败"
    return 1
  fi
  echo_ok "已设置全局 Git 状态检查配置"
}

is_ohmyzsh_source() {
  [[ "$1" =~ ^[[:space:]]*(source|\.)[[:space:]]+.*oh-my-zsh\.sh ]]
}

write_zshrc_block() {
  printf '%s\n' "$ZSHRC_START_MARKER"
  cat "$TEMP_ZSHRC"
  printf '%s\n' "$ZSHRC_END_MARKER"
}

edit_zshrc() {
  local backup_timestamp start_count end_count source_count
  local in_block found_source line

  if [[ "$OS_TYPE" != "Linux" && "$OS_TYPE" != "Darwin" ]]; then
    echo_error "暂不支持为此系统管理 .zshrc: $OS_TYPE"
    return 1
  fi

  if [[ "$OS_TYPE" == "Darwin" && ( -e "$zshrc_file" || -L "$zshrc_file" ) ]]; then
    if [[ -f "$zshrc_file" && ! -L "$zshrc_file" ]]; then
      :
    else
      echo_error "macOS .zshrc 不是普通文件，拒绝修改: $zshrc_file"
      return 1
    fi
  elif [[ -L "$zshrc_file" ]]; then
    echo_error ".zshrc 是符号链接，拒绝自动修改: $zshrc_file"
    return 1
  elif [[ -e "$zshrc_file" && ! -f "$zshrc_file" ]]; then
    echo_error ".zshrc 路径存在但不是普通文件: $zshrc_file"
    return 1
  fi

  TEMP_ZSHRC=$(mktemp)
  cat >"$TEMP_ZSHRC" <<'EOF'
# 允许未匹配的通配符原样保留，避免 zsh 因找不到匹配项而报错
setopt no_nomatch

# 指定 Oh My Zsh 的安装目录
export ZSH="$HOME/.oh-my-zsh"

# 设置默认主题
ZSH_THEME="ys"

# 禁用 Oh My Zsh 自动更新提示
zstyle ':omz:update' mode disabled

# 启用 Git、命令建议、历史搜索和语法高亮插件
plugins=(git zsh-autosuggestions zsh-history-substring-search zsh-syntax-highlighting)

# 加载 Oh My Zsh 及上述插件
source "$ZSH/oh-my-zsh.sh"

# 粘贴文本时临时调整输入处理，完成后恢复原有行为
autoload -Uz url-quote-magic
pasteinit() {
OLD_SELF_INSERT=${${(s.:.)widgets[self-insert]}[2,3]}
zle -N self-insert url-quote-magic
}
pastefinish() {
zle -N self-insert $OLD_SELF_INSERT
}
zstyle :bracketed-paste-magic paste-init pasteinit
zstyle :bracketed-paste-magic paste-finish pastefinish

# 兼容 Docker Compose v2；若不可用则回退到独立的 docker-compose 命令
docker-compose() {
if command docker compose version >/dev/null 2>&1; then
command docker compose "$@"
elif (( $+commands[docker-compose] )); then
command docker-compose "$@"
else
print -u2 "docker-compose 或 docker compose 不可用"
return 127
fi
}

# 开启本机代理；端口可通过环境变量 MYZSH_HTTP_PROXY_PORT / MYZSH_SOCKS_PROXY_PORT 覆盖
proxy_on() {
local http_port=${MYZSH_HTTP_PROXY_PORT:-10801}
local socks_port=${MYZSH_SOCKS_PROXY_PORT:-10800}
export http_proxy=http://127.0.0.1:$http_port
export https_proxy=http://127.0.0.1:$http_port
export all_proxy=socks5://127.0.0.1:$socks_port
}

# 关闭本脚本设置的代理环境变量
proxy_off() {
unset http_proxy https_proxy all_proxy
}
EOF

  TEMP_ZSHRC_RESULT=$(mktemp)

  if [[ -f "$zshrc_file" ]]; then
    start_count=$(grep -Fxc "$ZSHRC_START_MARKER" "$zshrc_file" || true)
    end_count=$(grep -Fxc "$ZSHRC_END_MARKER" "$zshrc_file" || true)

    if [[ "$start_count" == "1" && "$end_count" == "1" ]]; then
      in_block=0
      while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" == "$ZSHRC_START_MARKER" ]]; then
          if [[ "$in_block" == "1" ]]; then
            echo_error ".zshrc 中的 myzsh 区块标记顺序无效"
            return 1
          fi
          printf '%s\n' "$ZSHRC_START_MARKER"
          cat "$TEMP_ZSHRC"
          in_block=1
        elif [[ "$line" == "$ZSHRC_END_MARKER" ]]; then
          if [[ "$in_block" != "1" ]]; then
            echo_error ".zshrc 中的 myzsh 区块标记顺序无效"
            return 1
          fi
          in_block=0
          printf '%s\n' "$ZSHRC_END_MARKER"
        elif [[ "$in_block" == "0" ]]; then
          printf '%s\n' "$line"
        fi
      done <"$zshrc_file" >"$TEMP_ZSHRC_RESULT"
      if [[ "$in_block" != "0" ]]; then
        echo_error ".zshrc 中的 myzsh 区块没有结束标记"
        return 1
      fi
    elif [[ "$start_count" != "0" || "$end_count" != "0" ]]; then
      echo_error ".zshrc 中的 myzsh 标记缺失或重复，拒绝修改"
      return 1
    else
      source_count=$(grep -Ec '^[[:space:]]*(source|\.)[[:space:]]+.*oh-my-zsh\.sh' "$zshrc_file" || true)
      if (( source_count > 1 )); then
        echo_error ".zshrc 中发现多个 Oh My Zsh 加载语句，拒绝自动迁移"
        return 1
      fi

      found_source=0
      while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$found_source" == "0" ]] && is_ohmyzsh_source "$line"; then
          write_zshrc_block
          found_source=1
        else
          printf '%s\n' "$line"
        fi
      done <"$zshrc_file" >"$TEMP_ZSHRC_RESULT"

      if [[ "$found_source" == "0" ]]; then
        if [[ -s "$TEMP_ZSHRC_RESULT" ]]; then
          printf '\n' >>"$TEMP_ZSHRC_RESULT"
        fi
        write_zshrc_block >>"$TEMP_ZSHRC_RESULT"
      fi
    fi
  else
    write_zshrc_block >"$TEMP_ZSHRC_RESULT"
  fi

  if [[ -f "$zshrc_file" ]] && cmp -s "$zshrc_file" "$TEMP_ZSHRC_RESULT"; then
    echo_info ".zshrc 托管区块内容未变化"
  else
    if [[ -f "$zshrc_file" ]]; then
      if ! backup_timestamp=$(date +%Y%m%d%H%M%S); then
        echo_error "无法生成 .zshrc 备份文件名"
        return 1
      fi
      if ! cp "$zshrc_file" "$zshrc_file.bak.$backup_timestamp"; then
        echo_error "备份 .zshrc 失败"
        return 1
      fi
      echo_info "已备份旧的 .zshrc"
    fi
    # 已有文件原地覆盖以保留原权限；新文件使用 0600，因为其中可能包含代理等配置
    if [[ -f "$zshrc_file" ]]; then
      if ! cat "$TEMP_ZSHRC_RESULT" >"$zshrc_file"; then
        echo_error "写入 .zshrc 失败"
        return 1
      fi
    elif ! install -m 0600 "$TEMP_ZSHRC_RESULT" "$zshrc_file"; then
      echo_error "写入 .zshrc 失败"
      return 1
    fi
    echo_ok "已写入 .zshrc 托管区块"
  fi

  if ! rm -f "$TEMP_ZSHRC" "$TEMP_ZSHRC_RESULT"; then
    echo_error "无法清理 .zshrc 临时文件"
    return 1
  fi
  TEMP_ZSHRC=""
  TEMP_ZSHRC_RESULT=""

  configure_git_status
}

run_privileged() {
  if (( EUID == 0 )); then
    "$@"
  elif command_exists sudo; then
    sudo "$@"
  else
    echo_error "此操作需要管理员权限，且未检测到 sudo"
    return 1
  fi
}

install_zsh() {
  if [[ "$OS_TYPE" == "Darwin" ]]; then
    echo_error "macOS 未检测到 zsh；请检查系统安装或手动安装 zsh"
    return 1
  fi

  if [[ "$OS_TYPE" != "Linux" ]]; then
    echo_error "暂不支持自动安装 zsh 的系统: $OS_TYPE"
    return 1
  fi

  case " $OS_ID $OS_ID_LIKE " in
    *debian*|*ubuntu*)
      if ! command_exists apt-get; then
        echo_error "当前系统未检测到 apt-get"
        return 1
      fi
      echo_info "使用 apt-get 安装 zsh"
      if ! run_privileged apt-get update; then
        echo_error "apt-get update 失败"
        return 1
      fi
      if ! run_privileged env DEBIAN_FRONTEND=noninteractive apt-get -y install zsh; then
        echo_error "安装 zsh 失败"
        return 1
      fi
      ;;
    *rhel*|*fedora*|*centos*|*rocky*|*alma*)
      if command_exists dnf; then
        echo_info "使用 dnf 安装 zsh"
        if ! run_privileged dnf -y install zsh; then
          echo_error "安装 zsh 失败"
          return 1
        fi
      elif command_exists yum; then
        echo_info "使用 yum 安装 zsh"
        if ! run_privileged yum -y install zsh; then
          echo_error "安装 zsh 失败"
          return 1
        fi
      else
        echo_error "当前系统未检测到 dnf 或 yum"
        return 1
      fi
      ;;
    *)
      echo_error "暂不支持自动安装 zsh 的 Linux 发行版: ${OS_ID:-unknown}"
      return 1
      ;;
  esac

  if ! command_exists zsh; then
    echo_error "安装命令已完成，但仍未检测到 zsh"
    return 1
  fi
}

reinstall_git_repo() {
  local repo=$1
  local url=$2
  local depth=$3
  local keep_custom=${4:-0}
  local parent old_dir=""

  parent=$(dirname "$repo")
  if ! mkdir -p "$parent"; then
    echo_error "无法创建仓库目录: $parent"
    return 1
  fi
  TEMP_CLONE_DIR=$(mktemp -d "$parent/.myzsh-clone.XXXXXX")

  echo_info "正在克隆到临时目录: $url"
  if ! git clone --depth="$depth" "$url" "$TEMP_CLONE_DIR"; then
    echo_error "克隆失败: $url"
    return 1
  fi

  if [[ -e "$repo" || -L "$repo" ]]; then
    echo_info "检测到旧目录，将替换: $repo"
    if [[ "$keep_custom" == "1" ]]; then
      old_dir=$(mktemp -u "$parent/.myzsh-old.XXXXXX")
      if ! mv "$repo" "$old_dir"; then
        echo_error "无法移开旧目录: $repo"
        return 1
      fi
    elif ! rm -rf "$repo"; then
      echo_error "无法删除旧目录: $repo"
      return 1
    fi
  fi

  if ! mv "$TEMP_CLONE_DIR" "$repo"; then
    echo_error "无法将克隆结果移动到目标目录: $repo"
    if [[ -n "$old_dir" ]]; then
      mv "$old_dir" "$repo" || echo_error "无法恢复旧目录，请手动检查: $old_dir"
    fi
    return 1
  fi
  TEMP_CLONE_DIR=""

  if [[ -n "$old_dir" ]]; then
    if [[ -d "$old_dir/custom" ]]; then
      if ! { mkdir -p "$repo/custom" && cp -Rp "$old_dir/custom/." "$repo/custom/"; }; then
        echo_error "迁移自定义内容失败，旧目录保留在: $old_dir"
        return 1
      fi
    fi
    if ! rm -rf "$old_dir"; then
      echo_error "无法删除迁移后的旧目录: $old_dir"
      return 1
    fi
    echo_info "已保留原有的自定义内容 (custom/)"
  fi
  echo_ok "$repo 已重新安装"
}

set_default_shell() {
  local zsh_path target_user current_shell changed_shell
  zsh_path=$(command -v zsh)

  if (( EUID == 0 )) && [[ -n "${SUDO_USER:-}" ]]; then
    target_user=$SUDO_USER
  elif (( EUID == 0 )) && [[ -z "${SUDO_USER:-}" ]]; then
    target_user=root
  elif command_exists id; then
    target_user=$(id -un)
  else
    target_user=${USER:-}
  fi

  if [[ -z "$target_user" ]]; then
    echo_error "无法确定要修改 shell 的目标用户"
    return 1
  fi

  get_login_shell() {
    local user=$1 line
    if [[ "$OS_TYPE" == "Darwin" ]] && command_exists dscl; then
      line=$(dscl . -read "/Users/$user" UserShell 2>/dev/null) || return 1
      line=${line#UserShell:}
      printf '%s\n' "${line#"${line%%[![:space:]]*}"}"
      return 0
    fi

    if command_exists getent; then
      local passwd_entry
      passwd_entry=$(getent passwd "$user") || return 1
      printf '%s\n' "${passwd_entry##*:}"
      return 0
    fi

    while IFS=: read -r passwd_name _ _ _ _ _ passwd_shell; do
      if [[ "$passwd_name" == "$user" ]]; then
        printf '%s\n' "$passwd_shell"
        return 0
      fi
    done </etc/passwd
    return 1
  }

  if ! current_shell=$(get_login_shell "$target_user"); then
    echo_error "无法读取用户 $target_user 的当前登录 shell"
    return 1
  fi

  if [[ "$current_shell" == "$zsh_path" ]]; then
    echo_info "用户 $target_user 的默认 shell 已是 zsh"
    return 0
  fi

  if command_exists chsh; then
    if [[ -r /etc/shells ]] && ! grep -Fxq "$zsh_path" /etc/shells; then
      if command_exists tee; then
        echo_info "将 $zsh_path 添加到 /etc/shells"
        printf '%s\n' "$zsh_path" | run_privileged tee -a /etc/shells >/dev/null || true
      fi
    fi

    if run_privileged chsh -s "$zsh_path" "$target_user"; then
      if changed_shell=$(get_login_shell "$target_user") &&
         [[ "$changed_shell" == "$zsh_path" ]]; then
        echo_ok "用户 $target_user 的默认 shell 已更改为 zsh"
        return 0
      fi
    fi
  fi

  if [[ "$OS_TYPE" == "Linux" ]] && command_exists usermod &&
     run_privileged usermod -s "$zsh_path" "$target_user"; then
    if changed_shell=$(get_login_shell "$target_user") &&
       [[ "$changed_shell" == "$zsh_path" ]]; then
      echo_ok "用户 $target_user 的默认 shell 已更改为 zsh"
      return 0
    fi
  fi

  if [[ "$OS_TYPE" == "Darwin" ]] && command_exists dscl &&
     run_privileged dscl . -create "/Users/$target_user" UserShell "$zsh_path"; then
    if changed_shell=$(get_login_shell "$target_user") &&
       [[ "$changed_shell" == "$zsh_path" ]]; then
      echo_ok "用户 $target_user 的默认 shell 已更改为 zsh"
      return 0
    fi
  fi

  echo_error "更改用户 $target_user 的默认 shell 失败；请检查系统策略或手动执行 chsh -s \"$zsh_path\" \"$target_user\""
  return 1
}

if ! command_exists git; then
  echo_error "未检测到 git；macOS 请先运行 xcode-select --install"
  exit 1
fi

if ! command_exists zsh; then
  install_zsh
fi

echo_info "系统: $OS_TYPE${OS_ID:+ ($OS_ID)}"
echo_info "配置目录: $ZSH"
check_network_env

reinstall_git_repo "$ZSH" "$OHMYZSH_REPO" 1 1
reinstall_git_repo "$ZSH/custom/plugins/zsh-autosuggestions" "$PLUGIN_REPO_PREFIX/zsh-autosuggestions.git" 1
reinstall_git_repo "$ZSH/custom/plugins/zsh-syntax-highlighting" "$PLUGIN_REPO_PREFIX/zsh-syntax-highlighting.git" 1
reinstall_git_repo "$ZSH/custom/plugins/zsh-history-substring-search" "$PLUGIN_REPO_PREFIX/zsh-history-substring-search.git" 1

edit_zshrc
set_default_shell

echo_ok "安装流程完成"
if [[ -e "$zshrc_file" ]]; then
  echo_info "配置文件: $zshrc_file"
  echo_info "如需立即加载配置，请执行: source \"$zshrc_file\""
fi
