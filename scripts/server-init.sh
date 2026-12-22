#!/usr/bin/env bash
set -Eeuo pipefail

ALL_MODULES="base,shell,node,python,java,go,rust,docker"
SELECTED_MODULES="${SERVER_INIT_MODULES:-$ALL_MODULES}"
SKIP_MODULES="${SERVER_INIT_SKIP_MODULES:-}"
TARGET_USER_ARG="${SERVER_INIT_USER:-}"
REPLACE_ZSHRC="${SERVER_INIT_REPLACE_ZSHRC:-0}"
SKIP_CHSH="${SERVER_INIT_SKIP_CHSH:-0}"
JAVA_PACKAGE="${SERVER_INIT_JAVA_PACKAGE:-}"
GO_VERSION="${SERVER_INIT_GO_VERSION:-}"
PYTHON_VERSION="${SERVER_INIT_PYTHON_VERSION:-system}"
PKG_CACHE_READY=0
APT_RETRIES="${SERVER_INIT_APT_RETRIES:-3}"
APT_TIMEOUT="${SERVER_INIT_APT_TIMEOUT:-30}"
DNF_RETRIES="${SERVER_INIT_DNF_RETRIES:-3}"
DNF_TIMEOUT="${SERVER_INIT_DNF_TIMEOUT:-30}"
CURL_RETRIES="${SERVER_INIT_CURL_RETRIES:-5}"
CURL_TIMEOUT="${SERVER_INIT_CURL_TIMEOUT:-30}"
CLEANUP_PATHS=()

cleanup() {
  if [[ ${#CLEANUP_PATHS[@]} -gt 0 ]]; then
    rm -rf "${CLEANUP_PATHS[@]}"
  fi
}
trap cleanup EXIT

register_cleanup() {
  CLEANUP_PATHS+=("$1")
}

log() {
  printf '\033[1;34m[server-init]\033[0m %s\n' "$*"
}

warn() {
  printf '\033[1;33m[server-init:warn]\033[0m %s\n' "$*" >&2
}

die() {
  printf '\033[1;31m[server-init:error]\033[0m %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'USAGE'
Usage:
  bash scripts/server-init.sh [options]

Options:
  --only a,b,c        Only run selected modules.
  --skip a,b,c        Skip selected modules.
  --user USER         Configure this target user.
  --replace-zshrc     Replace target user's .zshrc after backup.
  --no-chsh           Do not change the target user's default shell.
  -h, --help          Show this help.

Modules:
  base,shell,node,python,java,go,rust,docker
USAGE
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --only)
        [[ $# -ge 2 ]] || die "--only requires a comma-separated module list"
        SELECTED_MODULES="$2"
        shift 2
        ;;
      --skip)
        [[ $# -ge 2 ]] || die "--skip requires a comma-separated module list"
        SKIP_MODULES="$2"
        shift 2
        ;;
      --user)
        [[ $# -ge 2 ]] || die "--user requires a username"
        TARGET_USER_ARG="$2"
        shift 2
        ;;
      --replace-zshrc)
        REPLACE_ZSHRC=1
        shift
        ;;
      --no-chsh)
        SKIP_CHSH=1
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "Unknown option: $1"
        ;;
    esac
  done
}

require_root_or_sudo() {
  if [[ $EUID -ne 0 ]] && ! command -v sudo >/dev/null 2>&1; then
    die "sudo is required when not running as root"
  fi
}

as_root() {
  if [[ $EUID -eq 0 ]]; then
    "$@"
  else
    sudo "$@"
  fi
}

as_root_env() {
  if [[ $EUID -eq 0 ]]; then
    env "$@"
  else
    sudo env "$@"
  fi
}

module_enabled() {
  local module="$1"
  [[ ",$SELECTED_MODULES," == *",$module,"* ]] && [[ ",$SKIP_MODULES," != *",$module,"* ]]
}

validate_modules() {
  local module list
  list="${SELECTED_MODULES},${SKIP_MODULES}"
  IFS=',' read -ra modules <<< "$list"
  for module in "${modules[@]}"; do
    [[ -z "$module" ]] && continue
    [[ ",$ALL_MODULES," == *",$module,"* ]] || die "Unknown module: $module"
  done
}

detect_target_user() {
  if [[ -n "$TARGET_USER_ARG" ]]; then
    TARGET_USER="$TARGET_USER_ARG"
  elif [[ -n "${SUDO_USER:-}" && "${SUDO_USER:-}" != "root" ]]; then
    TARGET_USER="$SUDO_USER"
  else
    TARGET_USER="$(id -un)"
  fi

  getent passwd "$TARGET_USER" >/dev/null || die "User does not exist: $TARGET_USER"
  TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
  TARGET_GROUP="$(id -gn "$TARGET_USER")"
  [[ -n "$TARGET_HOME" && -d "$TARGET_HOME" ]] || die "Home directory not found for $TARGET_USER"
}

curl_fetch() {
  curl --retry "$CURL_RETRIES" --retry-delay 2 --retry-all-errors --connect-timeout "$CURL_TIMEOUT" "$@"
}

run_as_user() {
  local command="$1"
  local wrapped
  wrapped="cd \"\$HOME\" || exit 1
curl_fetch() {
  curl --retry '$CURL_RETRIES' --retry-delay 2 --retry-all-errors --connect-timeout '$CURL_TIMEOUT' \"\$@\"
}
$command"
  if [[ "$TARGET_USER" == "$(id -un)" ]]; then
    (cd / && HOME="$TARGET_HOME" bash -lc "$wrapped")
  elif [[ $EUID -eq 0 ]]; then
    (cd / && env HOME="$TARGET_HOME" USER="$TARGET_USER" LOGNAME="$TARGET_USER" runuser -u "$TARGET_USER" -- bash -lc "$wrapped")
  else
    (cd / && sudo -H -u "$TARGET_USER" env HOME="$TARGET_HOME" USER="$TARGET_USER" LOGNAME="$TARGET_USER" bash -lc "$wrapped")
  fi
}

detect_distro() {
  [[ -r /etc/os-release ]] || die "/etc/os-release not found"
  # shellcheck disable=SC1091
  . /etc/os-release
  DISTRO_ID="${ID:-}"
  DISTRO_CODENAME="${VERSION_CODENAME:-}"
  DISTRO_PRETTY="${PRETTY_NAME:-unknown}"

  if [[ -z "$DISTRO_CODENAME" ]] && command -v lsb_release >/dev/null 2>&1; then
    DISTRO_CODENAME="$(lsb_release -cs)"
  fi

  case "$DISTRO_ID" in
    ubuntu|debian)
      PKG_MANAGER="apt"
      [[ -n "$DISTRO_CODENAME" ]] || die "Could not detect distro codename"
      ;;
    fedora)
      PKG_MANAGER="dnf"
      ;;
    *)
      die "Only Debian/Ubuntu/Fedora are supported for now. Detected: $DISTRO_PRETTY. TODO: add more distro support."
      ;;
  esac
}

apt_update_once() {
  if [[ "$PKG_CACHE_READY" -eq 0 ]]; then
    log "Updating apt package index"
    as_root_env DEBIAN_FRONTEND=noninteractive apt-get \
      -o "Acquire::Retries=$APT_RETRIES" \
      -o "Acquire::http::Timeout=$APT_TIMEOUT" \
      -o "Acquire::https::Timeout=$APT_TIMEOUT" \
      update
    PKG_CACHE_READY=1
  fi
}

apt_install() {
  apt_update_once
  log "Installing apt packages: $*"
  as_root_env DEBIAN_FRONTEND=noninteractive apt-get \
    -o "Acquire::Retries=$APT_RETRIES" \
    -o "Acquire::http::Timeout=$APT_TIMEOUT" \
    -o "Acquire::https::Timeout=$APT_TIMEOUT" \
    install -y "$@"
}

dnf_makecache_once() {
  if [[ "$PKG_CACHE_READY" -eq 0 ]]; then
    log "Refreshing dnf metadata"
    as_root dnf \
      --setopt="retries=$DNF_RETRIES" \
      --setopt="timeout=$DNF_TIMEOUT" \
      -y makecache
    PKG_CACHE_READY=1
  fi
}

dnf_install() {
  dnf_makecache_once
  log "Installing dnf packages: $*"
  as_root dnf \
    --setopt="retries=$DNF_RETRIES" \
    --setopt="timeout=$DNF_TIMEOUT" \
    --setopt="install_weak_deps=False" \
    -y install "$@"
}

pkg_install() {
  case "$PKG_MANAGER" in
    apt) apt_install "$@" ;;
    dnf) dnf_install "$@" ;;
    *) die "Unsupported package manager: ${PKG_MANAGER:-unknown}" ;;
  esac
}

write_user_file() {
  local path="$1"
  local dir tmp
  dir="$(dirname "$path")"
  tmp="$(mktemp)"
  register_cleanup "$tmp"
  cat > "$tmp"
  if ! as_root test -d "$dir"; then
    as_root install -d -m 0755 -o "$TARGET_USER" -g "$TARGET_GROUP" "$dir"
  fi
  as_root install -m 0644 -o "$TARGET_USER" -g "$TARGET_GROUP" "$tmp" "$path"
  rm -f "$tmp"
}

backup_user_file() {
  local path="$1"
  as_root test -f "$path" -o -L "$path" || return 0
  local backup
  backup="${path}.server-init.bak.$(date +%Y%m%d%H%M%S)"
  log "Backing up $path to $backup"
  as_root cp -a "$path" "$backup"
  as_root chown "$TARGET_USER:$TARGET_GROUP" "$backup" || true
}

append_user_file_once() {
  local path="$1"
  local marker="$2"
  local tmp
  if as_root test -f "$path" && as_root grep -qF "$marker" "$path"; then
    return 0
  fi

  tmp="$(mktemp)"
  register_cleanup "$tmp"
  if as_root test -f "$path"; then
    as_root cat "$path" > "$tmp"
  fi
  cat >> "$tmp"
  backup_user_file "$path"
  as_root install -m 0644 -o "$TARGET_USER" -g "$TARGET_GROUP" "$tmp" "$path"
  rm -f "$tmp"
}

install_base() {
  case "$PKG_MANAGER" in
    apt)
      pkg_install \
        ca-certificates \
        curl \
        git \
        gnupg \
        jq \
        lsb-release \
        unzip \
        wget \
        build-essential \
        pkg-config \
        apt-transport-https
      ;;
    dnf)
      pkg_install \
        ca-certificates \
        curl \
        git \
        gnupg2 \
        jq \
        unzip \
        wget \
        gcc \
        gcc-c++ \
        make \
        pkgconf-pkg-config \
        dnf-plugins-core \
        tar \
        gzip \
        xz \
        shadow-utils \
        util-linux-user
      ;;
  esac
}

git_sync_for_user() {
  local repo="$1"
  local dest="$2"
  run_as_user "
    set -e
    if [[ -d '$dest/.git' ]]; then
      git -C '$dest' pull --ff-only
    else
      rm -rf '$dest'
      git clone --depth=1 '$repo' '$dest'
    fi
  "
}

write_zsh_managed_files() {
  write_user_file "$TARGET_HOME/.server-init.zsh" <<'ZSHRC'
# Managed by ServerInit. Keep personal shell customizations in ~/.zshrc after the source line.
export ZSH="${ZSH:-$HOME/.oh-my-zsh}"
ZSH_THEME="powerlevel10k/powerlevel10k"
plugins=(git z sudo zsh-completions fzf-tab zsh-autosuggestions zsh-syntax-highlighting)

if [[ -d "${ZSH_CUSTOM:-$ZSH/custom}/plugins/zsh-completions/src" ]]; then
  fpath=("${ZSH_CUSTOM:-$ZSH/custom}/plugins/zsh-completions/src" $fpath)
fi

[[ -f "$HOME/.cargo/env" ]] && source "$HOME/.cargo/env"

export NVM_DIR="$HOME/.nvm"
[[ -s "$NVM_DIR/nvm.sh" ]] && source "$NVM_DIR/nvm.sh"

export PATH="$HOME/.local/bin:/usr/local/go/bin:$HOME/go/bin:$PATH"

if [[ -s "$ZSH/oh-my-zsh.sh" ]]; then
  source "$ZSH/oh-my-zsh.sh"
fi

if [[ -s "$NVM_DIR/bash_completion" ]]; then
  autoload -Uz bashcompinit && bashcompinit
  source "$NVM_DIR/bash_completion"
fi

if command -v uv >/dev/null 2>&1; then
  eval "$(uv generate-shell-completion zsh)"
fi

if command -v pnpm >/dev/null 2>&1; then
  eval "$(pnpm completion zsh 2>/dev/null || true)"
fi

[[ -f "$HOME/.p10k.zsh" ]] && source "$HOME/.p10k.zsh"
ZSHRC

  if ! as_root test -f "$TARGET_HOME/.p10k.zsh" || [[ "$REPLACE_ZSHRC" == "1" ]]; then
    backup_user_file "$TARGET_HOME/.p10k.zsh"
    write_user_file "$TARGET_HOME/.p10k.zsh" <<'P10K'
# Managed by ServerInit. Run `p10k configure` later if you want a fully customized prompt.
typeset -g POWERLEVEL9K_DISABLE_CONFIGURATION_WIZARD=true
typeset -g POWERLEVEL9K_INSTANT_PROMPT=quiet
typeset -g POWERLEVEL9K_LEFT_PROMPT_ELEMENTS=(dir vcs)
typeset -g POWERLEVEL9K_RIGHT_PROMPT_ELEMENTS=(status command_execution_time background_jobs time)
typeset -g POWERLEVEL9K_MODE=nerdfont-complete
typeset -g POWERLEVEL9K_PROMPT_ADD_NEWLINE=true
typeset -g POWERLEVEL9K_SHORTEN_STRATEGY=truncate_to_unique
typeset -g POWERLEVEL9K_SHORTEN_DIR_LENGTH=2
typeset -g POWERLEVEL9K_VCS_CLEAN_FOREGROUND=2
typeset -g POWERLEVEL9K_VCS_MODIFIED_FOREGROUND=3
typeset -g POWERLEVEL9K_COMMAND_EXECUTION_TIME_THRESHOLD=3
P10K
  fi
}

configure_zshrc() {
  local zshrc="$TARGET_HOME/.zshrc"
  local marker="# >>> SERVER-INIT >>>"

  if ! as_root test -f "$zshrc" || [[ "$REPLACE_ZSHRC" == "1" ]]; then
    backup_user_file "$zshrc"
    write_user_file "$zshrc" <<'ZSHRC'
# ~/.zshrc managed by ServerInit.
# >>> SERVER-INIT >>>
[[ -f "$HOME/.server-init.zsh" ]] && source "$HOME/.server-init.zsh"
# <<< SERVER-INIT <<<

# Put personal aliases and shell customizations below this line.
ZSHRC
    return
  fi

  append_user_file_once "$zshrc" "$marker" <<'ZSHRC'

# >>> SERVER-INIT >>>
[[ -f "$HOME/.server-init.zsh" ]] && source "$HOME/.server-init.zsh"
# <<< SERVER-INIT <<<
ZSHRC
}

install_shell() {
  case "$PKG_MANAGER" in
    apt) pkg_install zsh fzf git curl ca-certificates ;;
    dnf) pkg_install zsh fzf git curl ca-certificates shadow-utils ;;
  esac

  log "Installing Oh My Zsh for $TARGET_USER"
  # shellcheck disable=SC2016
  run_as_user '
    set -e
    export ZSH="$HOME/.oh-my-zsh"
    if [[ ! -s "$ZSH/oh-my-zsh.sh" ]]; then
      tmp_custom=""
      if [[ -d "$ZSH/custom" ]]; then
        tmp_custom="$(mktemp -d)"
        mv "$ZSH/custom" "$tmp_custom/custom"
      fi
      rm -rf "$ZSH"
      if install_script="$(curl_fetch -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh)"; then
        RUNZSH=no CHSH=no KEEP_ZSHRC=yes sh -c "$install_script" "" --unattended
      else
        git clone --depth=1 https://github.com/ohmyzsh/ohmyzsh.git "$ZSH"
      fi
      if [[ -n "$tmp_custom" && -d "$tmp_custom/custom" ]]; then
        mkdir -p "$ZSH/custom"
        cp -a "$tmp_custom/custom/." "$ZSH/custom/"
        rm -rf "$tmp_custom"
      fi
    fi
  '

  local custom="$TARGET_HOME/.oh-my-zsh/custom"
  git_sync_for_user "https://github.com/romkatv/powerlevel10k.git" "$custom/themes/powerlevel10k"
  git_sync_for_user "https://github.com/zsh-users/zsh-completions.git" "$custom/plugins/zsh-completions"
  git_sync_for_user "https://github.com/Aloxaf/fzf-tab.git" "$custom/plugins/fzf-tab"
  git_sync_for_user "https://github.com/zsh-users/zsh-autosuggestions.git" "$custom/plugins/zsh-autosuggestions"
  git_sync_for_user "https://github.com/zsh-users/zsh-syntax-highlighting.git" "$custom/plugins/zsh-syntax-highlighting"

  write_zsh_managed_files
  configure_zshrc

  if [[ "$SKIP_CHSH" != "1" ]]; then
    local zsh_path
    zsh_path="$(command -v zsh)"
    if ! grep -qxF "$zsh_path" /etc/shells; then
      echo "$zsh_path" | as_root tee -a /etc/shells >/dev/null
    fi
    log "Changing default shell for $TARGET_USER to $zsh_path"
    as_root usermod -s "$zsh_path" "$TARGET_USER"
  fi
}

install_node() {
  pkg_install ca-certificates curl git

  local nvm_url nvm_version=""
  if ! as_root test -s "$TARGET_HOME/.nvm/nvm.sh"; then
    nvm_url="$(curl_fetch -fsSLI -o /dev/null -w '%{url_effective}' https://github.com/nvm-sh/nvm/releases/latest)"
    nvm_version="${nvm_url##*/}"
    [[ "$nvm_version" == v* ]] || die "Could not resolve latest nvm version (got: $nvm_version)"
    log "Installing Node.js LTS with nvm $nvm_version for $TARGET_USER"
  else
    log "Installing Node.js LTS with existing nvm for $TARGET_USER"
  fi

  run_as_user "
    set -e
    export NVM_DIR=\"\$HOME/.nvm\"
    if [[ ! -s \"\$NVM_DIR/nvm.sh\" ]]; then
      if install_script=\"\$(curl_fetch -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/$nvm_version/install.sh)\"; then
        mkdir -p \"\$NVM_DIR\"
        PROFILE=/dev/null bash -c \"\$install_script\"
      else
        rm -rf \"\$NVM_DIR\"
        git clone --depth=1 --branch '$nvm_version' https://github.com/nvm-sh/nvm.git \"\$NVM_DIR\"
      fi
    fi
    source \"\$NVM_DIR/nvm.sh\"
    nvm install --lts
    nvm alias default 'lts/*'
    nvm use default
    if command -v corepack >/dev/null 2>&1; then
      corepack enable
      corepack prepare pnpm@latest --activate
    else
      npm install -g pnpm@latest
    fi
  "

  if ! module_enabled shell; then
    append_user_file_once "$TARGET_HOME/.bashrc" "# >>> SERVER-INIT-NVM >>>" <<'BASHRC'

# >>> SERVER-INIT-NVM >>>
export NVM_DIR="$HOME/.nvm"
[[ -s "$NVM_DIR/nvm.sh" ]] && source "$NVM_DIR/nvm.sh"
[[ -s "$NVM_DIR/bash_completion" ]] && source "$NVM_DIR/bash_completion"
# <<< SERVER-INIT-NVM <<<
BASHRC
  fi
}

install_python_uv() {
  case "$PKG_MANAGER" in
    apt) pkg_install python3 python3-pip python3-venv ;;
    dnf) pkg_install python3 python3-pip ;;
  esac

  log "Installing uv for $TARGET_USER"
  # shellcheck disable=SC2016
  run_as_user '
    set -e
    export PATH="$HOME/.local/bin:$PATH"
    if ! command -v uv >/dev/null 2>&1; then
      install_script="$(curl_fetch -LsSf https://astral.sh/uv/install.sh)"
      printf "%s\n" "$install_script" | sh
    else
      uv self update || true
    fi
  '

  if [[ "$PYTHON_VERSION" != "system" && -n "$PYTHON_VERSION" ]]; then
    log "Installing Python $PYTHON_VERSION with uv"
    run_as_user "
      set -e
      export PATH=\"\$HOME/.local/bin:\$PATH\"
      uv python install '$PYTHON_VERSION'
    "
  fi
}

install_java() {
  if [[ -z "$JAVA_PACKAGE" ]]; then
    case "$PKG_MANAGER" in
      apt)
        apt_update_once
        if apt-cache show openjdk-21-jdk >/dev/null 2>&1; then
          JAVA_PACKAGE="openjdk-21-jdk"
        else
          warn "openjdk-21-jdk is not available in apt repositories; falling back to default-jdk"
          JAVA_PACKAGE="default-jdk"
        fi
        ;;
      dnf)
        dnf_makecache_once
        local candidate
        for candidate in java-21-openjdk-devel java-25-openjdk-devel java-latest-openjdk-devel; do
          if as_root dnf list "$candidate" >/dev/null 2>&1; then
            JAVA_PACKAGE="$candidate"
            break
          fi
        done
        [[ -n "$JAVA_PACKAGE" ]] || die "Could not find an available OpenJDK devel package in dnf repositories"
        ;;
    esac
  fi
  pkg_install "$JAVA_PACKAGE"
}

go_arch() {
  case "$(uname -m)" in
    x86_64) printf 'amd64' ;;
    aarch64) printf 'arm64' ;;
    armv6l|armv7l) printf 'armv6l' ;;
    *) die "Unsupported Go architecture: $(uname -m)" ;;
  esac
}

docker_apt_arch() {
  case "$(dpkg --print-architecture)" in
    amd64) printf 'amd64' ;;
    arm64) printf 'arm64' ;;
    armhf) printf 'armhf' ;;
    *) die "Unsupported Docker apt architecture: $(dpkg --print-architecture)" ;;
  esac
}

install_go() {
  pkg_install curl jq tar

  local arch metadata version filename sha tmp current go_bin
  arch="$(go_arch)"
  metadata="$(curl_fetch -fsSL 'https://go.dev/dl/?mode=json&include=all')"

  filename=""
  sha=""
  if [[ -n "$GO_VERSION" ]]; then
    version="$GO_VERSION"
    [[ "$version" == go* ]] || version="go$version"
    read -r filename sha < <(jq -r --arg version "$version" --arg arch "$arch" '
      .[] | select(.version == $version) | .files[]
      | select(.os == "linux" and .arch == $arch and .kind == "archive")
      | "\(.filename) \(.sha256)"
    ' <<< "$metadata" | head -n 1) || true
  else
    read -r filename sha < <(jq -r --arg arch "$arch" '
      .[] | select(.stable == true) | .files[]
      | select(.os == "linux" and .arch == $arch and .kind == "archive")
      | "\(.filename) \(.sha256)"
    ' <<< "$metadata" | head -n 1) || true
    version="${filename%%.linux-*}"
  fi

  [[ -n "${filename:-}" && -n "${sha:-}" ]] || die "Could not resolve Go archive for linux/$arch"

  go_bin=""
  if [[ -x /usr/local/go/bin/go ]]; then
    go_bin="/usr/local/go/bin/go"
  elif command -v go >/dev/null 2>&1; then
    go_bin="$(command -v go)"
  fi

  if [[ -n "$go_bin" ]]; then
    current="$("$go_bin" version | awk '{print $3}')"
    if [[ "$current" == "$version" ]]; then
      log "Go $version is already installed"
    else
      go_bin=""
    fi
  fi

  if [[ -z "$go_bin" ]]; then
    log "Installing Go $version"
    tmp="$(mktemp -d)"
    register_cleanup "$tmp"
    curl_fetch -fsSL "https://go.dev/dl/$filename" -o "$tmp/$filename"
    printf '%s  %s\n' "$sha" "$tmp/$filename" | sha256sum -c -
    as_root rm -rf /usr/local/go
    as_root tar -C /usr/local -xzf "$tmp/$filename"
    rm -rf "$tmp"
  fi

  tmp="$(mktemp)"
  register_cleanup "$tmp"
  cat > "$tmp" <<'GOPROFILE'
export PATH="/usr/local/go/bin:$HOME/go/bin:$PATH"
GOPROFILE
  as_root install -d -m 0755 /etc/profile.d
  as_root install -m 0644 "$tmp" /etc/profile.d/server-init-go.sh
  rm -f "$tmp"
}

install_rust() {
  case "$PKG_MANAGER" in
    apt) pkg_install curl build-essential ;;
    dnf) pkg_install curl gcc gcc-c++ make ;;
  esac

  log "Installing Rust stable toolchain for $TARGET_USER"
  # shellcheck disable=SC2016
  run_as_user '
    set -e
    if [[ ! -x "$HOME/.cargo/bin/rustup" ]]; then
      install_script="$(curl_fetch --proto "=https" --tlsv1.2 -sSf https://sh.rustup.rs)"
      printf "%s\n" "$install_script" | sh -s -- -y --profile default
    fi
    source "$HOME/.cargo/env"
    rustup default stable
    rustup update stable
  '
}

install_docker() {
  case "$PKG_MANAGER" in
    apt)
      pkg_install ca-certificates curl gnupg

      local keyring="/etc/apt/keyrings/docker.gpg"
      local repo="/etc/apt/sources.list.d/docker.list"
      local arch
      arch="$(docker_apt_arch)"

      log "Configuring Docker apt repository"
      as_root install -m 0755 -d /etc/apt/keyrings
      curl_fetch -fsSL "https://download.docker.com/linux/$DISTRO_ID/gpg" | as_root gpg --batch --yes --dearmor -o "$keyring"
      as_root chmod a+r "$keyring"
      echo "deb [arch=$arch signed-by=$keyring] https://download.docker.com/linux/$DISTRO_ID $DISTRO_CODENAME stable" | as_root tee "$repo" >/dev/null
      ;;
    dnf)
      pkg_install ca-certificates curl dnf-plugins-core shadow-utils

      local repo="/etc/yum.repos.d/docker-ce.repo"
      local tmp
      tmp="$(mktemp)"
      register_cleanup "$tmp"

      log "Configuring Docker dnf repository"
      curl_fetch -fsSL "https://download.docker.com/linux/fedora/docker-ce.repo" -o "$tmp"
      as_root install -d -m 0755 /etc/yum.repos.d
      as_root install -m 0644 "$tmp" "$repo"
      rm -f "$tmp"
      ;;
  esac

  PKG_CACHE_READY=0
  pkg_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

  if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    as_root systemctl enable --now docker
  else
    warn "systemd is not running; skipping enabling/starting docker service"
  fi

  log "Adding $TARGET_USER to docker group"
  as_root usermod -aG docker "$TARGET_USER"
}

main() {
  parse_args "$@"
  validate_modules
  require_root_or_sudo
  detect_target_user
  detect_distro

  log "Target user: $TARGET_USER ($TARGET_HOME)"
  log "Detected distro: $DISTRO_PRETTY ($PKG_MANAGER)"
  log "Selected modules: $SELECTED_MODULES"
  [[ -n "$SKIP_MODULES" ]] && log "Skipped modules: $SKIP_MODULES"

  module_enabled base && install_base
  module_enabled shell && install_shell
  module_enabled node && install_node
  module_enabled python && install_python_uv
  module_enabled java && install_java
  module_enabled go && install_go
  module_enabled rust && install_rust
  module_enabled docker && install_docker

  log "Done. Re-login to apply shell and docker group changes."
}

main "$@"
