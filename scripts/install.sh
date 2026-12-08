#!/usr/bin/env bash
# install.sh — Package installer for hgryoo/dotfiles
# Supports Ubuntu (apt) and Rocky Linux 9 (dnf).
# Run after chezmoi apply — managed configs must already be in place.
#
# Usage:
#   bash install.sh              # base install only
#   bash install.sh --kb         # include knowledge base tools
#   bash install.sh --local-llm  # include local LLM tools
#   bash install.sh --all        # everything
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
OPT_KB=false
OPT_LLM=false
OPT_GCLOUD_ONLY=false

usage() {
  cat <<EOF
Usage: bash install.sh [OPTIONS]

Options:
  --kb         Install knowledge base tools (obsidian-cli, qmd, gws, gcloud)
  --local-llm  Install local LLM tools (ollama, llama.cpp, vLLM, gemma4)
  --gcloud     Install ONLY Google Cloud CLI (no base, no kb bundle)
  --all        Install everything (base + kb + local-llm)
  -h, --help   Show this help message

Without options, only the base environment is installed.
EOF
  exit 0
}

for arg in "$@"; do
  case "$arg" in
    --kb)         OPT_KB=true ;;
    --local-llm)  OPT_LLM=true ;;
    --gcloud)     OPT_GCLOUD_ONLY=true ;;
    --all)        OPT_KB=true; OPT_LLM=true ;;
    -h|--help)    usage ;;
    *) echo "Unknown option: $arg"; exit 1 ;;
  esac
done

install_gcloud() {
  if command -v gcloud &>/dev/null; then
    echo ">>> gcloud already installed ($(gcloud --version | head -n1)), skipping."
    return
  fi
  if [ -x "$HOME/google-cloud-sdk/bin/gcloud" ]; then
    echo ">>> gcloud found at ~/google-cloud-sdk (not on PATH) — skipping install."
    echo ">>> Run 'source ~/google-cloud-sdk/path.bash.inc' or restart your shell."
    return
  fi
  echo ">>> Installing Google Cloud CLI..."
  curl https://sdk.cloud.google.com | bash -s -- --disable-prompts --install-dir="$HOME"
  echo ">>> gcloud installed. Run 'source ~/.bashrc' or restart your shell to use it."
}

if $OPT_GCLOUD_ONLY; then
  install_gcloud
  exit 0
fi

# ---------------------------------------------------------------------------
# OS detection
# ---------------------------------------------------------------------------
detect_os() {
  if [ -f /etc/os-release ]; then
    . /etc/os-release
    OS_ID="${ID}"
  else
    echo "ERROR: /etc/os-release not found — cannot detect OS." >&2
    exit 1
  fi
}

# ---------------------------------------------------------------------------
# Ubuntu: base packages
# ---------------------------------------------------------------------------
install_base_ubuntu() {
  echo ">>> [Ubuntu] Updating package index..."
  sudo apt-get update -y
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y \
    curl wget git build-essential ccache \
    libssl-dev zlib1g-dev libbz2-dev libreadline-dev libsqlite3-dev \
    libncursesw5-dev xz-utils tk-dev libxml2-dev libxmlsec1-dev \
    libffi-dev liblzma-dev \
    software-properties-common apt-transport-https ca-certificates \
    jq htop unzip zip

  # CUBRID engine build requirements (docs/install_build_requirements.md):
  # C++17 compiler, CMake >= 3.21, JDK >= 8, ant, flex/bison, elf/systemtap
  # headers for the dtrace probes, libtool/autoconf for the 3rdparty tree.
  echo ">>> [Ubuntu] Installing CUBRID build requirements..."
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y \
    cmake ninja-build pkg-config gettext \
    default-jdk ant \
    flex libncurses-dev \
    libtool libtool-bin autoconf automake \
    libelf-dev systemtap-sdt-dev elfutils \
    rpm gdb cgdb
}

# ---------------------------------------------------------------------------
# Rocky Linux 9: base packages
# ---------------------------------------------------------------------------
install_base_rocky() {
  echo ">>> [Rocky] Updating package index..."
  sudo dnf update -y
  # Enable EPEL and CRB (needed for many dev packages)
  sudo dnf install -y epel-release
  sudo dnf config-manager --set-enabled crb 2>/dev/null || true
  sudo dnf install -y \
    curl wget git ccache \
    openssl-devel zlib-devel bzip2-devel readline-devel sqlite-devel \
    ncurses-devel xz-devel libffi-devel \
    ca-certificates unzip zip \
    jq htop

  # CUBRID engine build requirements (docs/install_build_requirements.md)
  echo ">>> [Rocky] Installing CUBRID build requirements..."
  sudo dnf install -y \
    gcc gcc-c++ make cmake ninja-build pkgconf-pkg-config gettext \
    java-devel ant \
    flex ncurses-devel \
    libtool libtool-ltdl autoconf automake \
    elfutils-libelf-devel systemtap-sdt-devel \
    rpm-build gdb
}

# ---------------------------------------------------------------------------
# Claude settings.json — seed-only (never overwrite existing)
# Source: dot_claude/settings.json (chezmoi ignores .claude/** on purpose;
# this function plants the defaults on first install so plugins/marketplaces
# are auto-wired, but preserves any local customizations — hooks, model, etc.)
# ---------------------------------------------------------------------------
# Accounts share everything but a handful of keys. `cl` runs against
# ~/.claude and `clc` against ~/.claude-cubrid, and for a long time only the
# first was seeded — the second was whatever had been set up by hand, which is
# how one ended up on snip and the other still on rtk after snip replaced it.
# Seed both from one base plus a per-account overlay, so a change to a hook or
# a plugin lands in every account by construction.
#
#   dot_claude/settings.json        the shared base
#   dot_claude/accounts/<n>.json    what differs: model, permissions, effort
#
# Seed-only, as before: Claude Code writes to settings.json at runtime (it
# records plugin state there), so an existing file is never overwritten
# without being asked.
CLAUDE_ACCOUNTS=(
  "main|$HOME/.claude"
  "cubrid|$HOME/.claude-cubrid"
)

install_claude_settings() {
  local repo_root base
  repo_root="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
  base="$repo_root/dot_claude/settings.json"

  if [ ! -f "$base" ]; then
    echo "WARNING: $base not found — skipping Claude settings seed." >&2
    return
  fi

  local entry account dst overlay
  for entry in "${CLAUDE_ACCOUNTS[@]}"; do
    IFS='|' read -r account dst <<<"$entry"
    overlay="$repo_root/dot_claude/accounts/$account.json"
    [ -f "$overlay" ] || { echo "WARNING: no overlay for $account, skipping." >&2; continue; }

    if [ -f "$dst/settings.json" ]; then
      if ! [ -t 0 ]; then
        echo ">>> $dst/settings.json exists; non-interactive, keeping it."
        continue
      fi
      local reply
      read -r -p ">>> $dst/settings.json exists. Overwrite? [y/N] " reply
      case "${reply,,}" in
        y|yes) cp "$dst/settings.json" "$dst/settings.json.bak.$(date +%Y%m%d%H%M%S)" ;;
        *) echo ">>> Keeping $dst/settings.json."; continue ;;
      esac
    fi

    mkdir -p "$dst"
    python3 - "$base" "$overlay" "$dst/settings.json" <<'PYMERGE'
import json, sys
base, overlay, out = (json.load(open(sys.argv[1])), json.load(open(sys.argv[2])), sys.argv[3])
base.update(overlay)
open(out, "w").write(json.dumps(base, indent=2) + "\n")
PYMERGE
    echo ">>> Seeded $dst/settings.json ($account)."
  done
}

# Report the Bash hook each account resolves to. The two accounts running
# different proxies went unnoticed because each worked on its own.
check_claude_accounts() {
  local entry account dst cmd
  for entry in "${CLAUDE_ACCOUNTS[@]}"; do
    IFS='|' read -r account dst <<<"$entry"
    if [ ! -f "$dst/settings.json" ]; then
      printf 'claude/%-7s: no settings.json\n' "$account"; continue
    fi
    cmd=$(python3 -c '
import json, sys
try:
    j = json.load(open(sys.argv[1]))
    for e in (j.get("hooks") or {}).get("PreToolUse", []):
        for h in e.get("hooks", []):
            print(h.get("command", "")); raise SystemExit
    print("(none)")
except Exception as exc:
    print(f"(unreadable: {exc})")
' "$dst/settings.json")
    printf 'claude/%-7s: %s\n' "$account" "$cmd"
  done
}

# ---------------------------------------------------------------------------
# Karpathy skills → ~/.claude/CLAUDE.md
# Source: dot_claude/karpathy-skills.md (deployed by chezmoi to ~/.claude/)
# ---------------------------------------------------------------------------
install_karpathy_skills() {
  local repo_root
  repo_root="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
  local src="$repo_root/dot_claude/karpathy-skills.md"
  local dst="$HOME/.claude/CLAUDE.md"
  local marker="# Andrej Karpathy Skills"

  if grep -qF "$marker" "$dst" 2>/dev/null; then
    echo ">>> Karpathy skills already in $dst, skipping."
    return
  fi

  if [ ! -f "$src" ]; then
    echo "WARNING: $src not found — skipping Karpathy skills." >&2
    return
  fi

  mkdir -p "$HOME/.claude"
  echo "" >> "$dst"
  cat "$src" >> "$dst"
  echo ">>> Karpathy skills appended to $dst."
}

# ---------------------------------------------------------------------------
# Scaffold skills + tools → ~/.claude/skills/ and ~/.local/bin/
# The general-purpose Claude Code skills (dev-*, doc-*, kb-*, common, academic-*)
# and the standalone CLI tools live in the hgryoo/scaffold repo, cloned by
# scripts/setup_data_repos.sh. Its install.sh symlinks each skill into
# ~/.claude/skills/ and each tool into ~/.local/bin/ — idempotent, so re-running
# just refreshes the links. We run it here so a plain `install.sh` on a machine
# that already has /data cloned wires the skills without a manual step.
#
# NOTE: the CUBRID-specific skills are a SEPARATE scaffold (cubrid_cv/scaffold)
# and are intentionally NOT installed here — install those with
# `bash /data/cubrid_cv/scaffold/install.sh`.
# ---------------------------------------------------------------------------
install_scaffold_skills() {
  local candidates=(
    "${DATA_ROOT:-/data}/hgryoo/scaffold"
    "/data/hgryoo/scaffold"
    "$HOME/scaffold"
  )
  local scaffold=""
  local c
  for c in "${candidates[@]}"; do
    if [ -f "$c/install.sh" ]; then scaffold="$c"; break; fi
  done
  if [ -z "$scaffold" ]; then
    echo ">>> hgryoo/scaffold not found (looked in: ${candidates[*]})."
    echo ">>> Skills install skipped — clone it with 'bash bootstrap.sh --data', then re-run install.sh."
    return
  fi
  echo ">>> Installing scaffold skills + tools from $scaffold ..."
  bash "$scaffold/install.sh" || echo "WARNING: scaffold install.sh reported an error (continuing)."
}

# ---------------------------------------------------------------------------
# presentation-workspace → Claude skills + ~/bin/pw
# The talk-authoring system (doc-presentation-workspace) lives in its own repo
# rather than in the scaffold: it carries slide templates, a tone spec and a
# notes-panel server, so it versions on its own cadence. Its install.sh symlinks
# skills/* into every Claude config dir and bin/pw into ~/bin, so `pw` works from
# any repo. Idempotent.
# ---------------------------------------------------------------------------
install_presentation_workspace() {
  local candidates=(
    "${DATA_ROOT:-/data}/hgryoo/presentation-workspace"
    "/data/hgryoo/presentation-workspace"
    "$HOME/presentation-workspace"
  )
  local repo=""
  local c
  for c in "${candidates[@]}"; do
    if [ -f "$c/install.sh" ]; then repo="$c"; break; fi
  done
  if [ -z "$repo" ]; then
    echo ">>> hgryoo/presentation-workspace not found (looked in: ${candidates[*]})."
    echo ">>> Skipped — clone it with 'bash bootstrap.sh --data', then re-run install.sh."
    return
  fi
  echo ">>> Installing presentation-workspace (skill + ~/bin/pw) from $repo ..."
  bash "$repo/install.sh" || echo "WARNING: presentation-workspace install.sh reported an error (continuing)."
}

# ---------------------------------------------------------------------------
# Keep every Claude account's skill set identical
# There are three — cl (~/.claude), clc (~/.claude-cubrid), clt
# (~/.cubrid-cubrid1) — and most installers write only to ~/.claude, so they
# drift apart and a skill becomes uncallable from two of the three. Run last,
# after every installer above has had its turn.
# ---------------------------------------------------------------------------
sync_claude_skills() {
  local s="$SCRIPT_DIR/sync_claude_skills.sh"
  if [ ! -f "$s" ]; then
    echo ">>> sync_claude_skills.sh not found, skipping."
    return
  fi
  echo ">>> Syncing skills across Claude accounts..."
  bash "$s" || echo "WARNING: sync_claude_skills.sh reported an error (continuing)."
}

# ---------------------------------------------------------------------------
# archify rules line → every Claude account's CLAUDE.md
# The archify skill (hgryoo/scaffold) offers a one-page Explainer on complex
# answers unless a `[archify explainer: <mode>]` line is in context. Pin it to
# on-demand, so pages are made only when asked. An account is a directory
# holding settings.json, as in sync_claude_skills.sh; a missing CLAUDE.md is
# created. A line that already names a mode is left alone: changing the mode
# later is the user's call, and the skill rewrites that one line.
# ---------------------------------------------------------------------------
ARCHIFY_RULE="[archify explainer: on-demand]"

install_archify_rules() {
  local acct dst
  for acct in "$HOME"/.claude "$HOME"/.claude-* "$HOME"/.cubrid-*; do
    [ -d "$acct" ] && [ -f "$acct/settings.json" ] || continue
    dst="$acct/CLAUDE.md"
    if grep -qF "[archify explainer:" "$dst" 2>/dev/null; then
      echo ">>> archify rule already in $dst, skipping."
      continue
    fi
    if [ -s "$dst" ]; then
      # End an unterminated last line first, then leave one blank line.
      [ -z "$(tail -c1 "$dst")" ] || echo "" >> "$dst"
      echo "" >> "$dst"
    fi
    echo "$ARCHIFY_RULE" >> "$dst"
    echo ">>> archify rule added to $dst."
  done
}

# ---------------------------------------------------------------------------
# Claude Code + oh-my-claudecode
# ---------------------------------------------------------------------------
install_claude_code() {
  if command -v claude &>/dev/null; then
    echo ">>> Claude Code already installed ($(claude --version | head -n1)), skipping."
  else
    echo ">>> Installing Claude Code..."
    curl -fsSL https://claude.ai/install.sh | bash
    export PATH="$HOME/.local/bin:$PATH"
  fi

  # oh-my-claudecode is auto-installed by Claude Code on first run via
  # extraKnownMarketplaces + enabledPlugins in ~/.claude/settings.json.
  # Install the omc CLI separately so `omc update` is available outside sessions.
  if command -v omc &>/dev/null; then
    echo ">>> omc already installed, skipping."
  elif command -v npm &>/dev/null; then
    echo ">>> Installing oh-my-claudecode CLI (omc)..."
    npm install -g oh-my-claude-sisyphus || echo "WARNING: omc CLI install failed — it will be auto-installed by Claude Code on first run."
  else
    echo ">>> npm not found — omc CLI will be auto-installed by Claude Code on first run."
  fi
}

# ---------------------------------------------------------------------------
# herdr — the runtime the Claude launchers live on
# https://herdr.dev · https://github.com/herdrdev/herdr
#
# Replaces tmux for cl / clc / clt / vcl / vclc / vclt (see dot_bash_aliases):
# a background server owns the panes, so detaching or dropping an SSH
# connection no longer stops the agent, and one sidebar rolls up every
# workspace's agent state (working / blocked / idle) instead of cl-tabs
# gathering scattered tmux sessions after the fact.
#
# The Claude integration is per config directory: it writes a SessionStart
# hook into $CLAUDE_CONFIG_DIR/hooks/ and registers it in that account's
# settings.json, so it has to be installed once per account. It is additive —
# hooks already in settings.json are kept — and it runs after
# install_claude_settings has seeded those directories.
#
# The herdr skill (how an agent drives panes, tabs and other agents) goes into
# the same accounts as skills/herdr/SKILL.md. It is regenerated from
# `herdr --skill` on every run, not copied from this repo, so it always matches
# the installed binary. This runs after sync_claude_skills, so it writes each
# account itself.
# ---------------------------------------------------------------------------
HERDR_CLAUDE_DIRS=(
  "$HOME/.claude"
  "$HOME/.claude-cubrid"
  "$HOME/.cubrid-cubrid1"
)

install_herdr() {
  if command -v herdr &>/dev/null; then
    echo ">>> herdr already installed ($(herdr --version 2>/dev/null | head -n1)), skipping binary."
  else
    echo ">>> Installing herdr..."
    curl -fsSL https://herdr.dev/install.sh | sh
    export PATH="$HOME/.local/bin:$PATH"
  fi

  if ! command -v herdr &>/dev/null; then
    echo "!!! herdr not on PATH after install — cl / clc / clt cannot start." >&2
    return
  fi

  local dir
  for dir in "${HERDR_CLAUDE_DIRS[@]}"; do
    [ -d "$dir" ] || continue
    CLAUDE_CONFIG_DIR="$dir" herdr integration install claude \
      || echo "WARNING: herdr claude integration failed for $dir" >&2
    mkdir -p "$dir/skills/herdr" \
      && herdr --skill > "$dir/skills/herdr/SKILL.md" \
      || echo "WARNING: herdr skill install failed for $dir" >&2
  done
}

# ---------------------------------------------------------------------------
# Teams bot: Teams CLI + devtunnel + Hermes
# The three tools the tool-teams-bot skill (hgryoo/scaffold) wires together:
# Hermes answers, the Teams CLI registers the bot, and a named devtunnel gives
# Hermes' local gateway (port 3978) the public HTTPS endpoint Teams posts to.
# Only the binaries here — logins, the tunnel and the bot are per-machine and
# interactive, so the skill does those.
# ---------------------------------------------------------------------------
install_teams_cli() {
  if command -v teams &>/dev/null; then
    echo ">>> Teams CLI already installed ($(teams --version 2>/dev/null | head -n1)), skipping."
    return
  fi
  if ! command -v npm &>/dev/null; then
    echo "WARNING: npm not found, cannot install the Teams CLI." >&2
    return
  fi
  # Not in NPM_GLOBALS: its `npm ls -g <pkg>` check never matches a dist-tag
  # spec, so the loop would reinstall it on every run. @preview is the line
  # the skill was verified on; @latest is still 3.0.x.
  echo ">>> Installing Teams CLI..."
  npm install -g @microsoft/teams.cli@preview || echo "!!! Teams CLI install failed — install by hand." >&2
}

install_devtunnel() {
  if command -v devtunnel &>/dev/null || [ -x "$HOME/bin/devtunnel" ]; then
    echo ">>> devtunnel already installed, skipping."
    return
  fi
  # The official installer (aka.ms/DevTunnelCliInstall) downloads this same
  # binary into ~/bin, but it also appends a PATH line to ~/.zshrc or
  # ~/.bashrc (chezmoi-managed) and installs libsecret with apt only.
  local arch
  case "$(uname -m)" in
    x86_64)        arch=x64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) echo "!!! devtunnel: unsupported architecture $(uname -m)" >&2; return ;;
  esac
  echo ">>> Installing devtunnel..."
  mkdir -p "$HOME/bin"
  curl -fsSL -o "$HOME/bin/devtunnel" "https://tunnelsassetsprod.blob.core.windows.net/cli/linux-$arch-devtunnel" \
    || { echo "!!! devtunnel download failed." >&2; rm -f "$HOME/bin/devtunnel"; return; }
  chmod +x "$HOME/bin/devtunnel"
  case "$OS_ID" in
    ubuntu) sudo DEBIAN_FRONTEND=noninteractive apt-get install -y libsecret-1-0 ;;
    rocky)  sudo dnf install -y libsecret ;;
  esac
}

install_hermes() {
  if command -v hermes &>/dev/null || [ -x "$HOME/.local/bin/hermes" ]; then
    echo ">>> Hermes already installed, skipping ('hermes update' moves it forward)."
    return
  fi
  # --non-interactive skips the setup wizard and the gateway service install:
  # the model key and the Teams credentials are per-machine. The installer
  # also appends a guarded ~/.local/bin PATH line to whichever of ~/.bashrc,
  # ~/.profile, ~/.bash_profile lacks one.
  echo ">>> Installing Hermes Agent..."
  curl -fsSL https://hermes-agent.nousresearch.com/install.sh | bash -s -- --non-interactive \
    || echo "!!! Hermes install failed — see ~/.hermes/logs/install.log." >&2
  export PATH="$HOME/.local/bin:$PATH"
}
# ---------------------------------------------------------------------------
# uv (Python package/project manager — replaces pyenv)
# ---------------------------------------------------------------------------
install_uv() {
  if command -v uv &>/dev/null; then
    echo ">>> uv already installed ($(uv --version)), skipping."
    return
  fi
  echo ">>> Installing uv..."
  curl --proto '=https' --tlsv1.2 -LsSf https://astral.sh/uv/install.sh | sh
}

# ---------------------------------------------------------------------------
# Rust (rustup)
# ---------------------------------------------------------------------------
install_rust() {
  if ! command -v rustup &>/dev/null; then
    echo ">>> Installing Rust via rustup..."
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --no-modify-path
  else
    echo ">>> Rust already installed ($(rustc --version)), updating..."
    rustup update
  fi
  # --no-modify-path leaves this shell without cargo, and .bashrc's
  # `. ~/.cargo/env` only helps the *next* shell. install_lazydiff runs two
  # steps later and calls cargo, so put it on PATH here.
  # shellcheck disable=SC1091
  [ -f "$HOME/.cargo/env" ] && . "$HOME/.cargo/env"
  export PATH="$HOME/.cargo/bin:$PATH"
}

# ---------------------------------------------------------------------------
# oh-my-bash
# ---------------------------------------------------------------------------
install_ohmybash() {
  if [ -d "$HOME/.oh-my-bash" ]; then
    echo ">>> oh-my-bash already installed, skipping."
    return
  fi
  echo ">>> Installing oh-my-bash..."
  # The installer always replaces ~/.bashrc with its own template — it has no
  # --keep-bashrc — and moves the old one to ~/.bashrc.omb-backup-<stamp>.
  # That silently discards the chezmoi-managed .bashrc, taking with it the
  # secrets export, the nvm block and the PATH entries; the only sign is that
  # things stop being set. Ours already sources $OSH/oh-my-bash.sh, so there is
  # nothing in the template we need. Put ours back.
  local before after
  before=$(ls -1d "$HOME"/.bashrc.omb-backup-* 2>/dev/null | wc -l)
  bash -c "$(curl -fsSL https://raw.githubusercontent.com/ohmybash/oh-my-bash/master/tools/install.sh)" \
    --unattended
  after=$(ls -1d "$HOME"/.bashrc.omb-backup-* 2>/dev/null | wc -l)
  if [ "$after" -gt "$before" ]; then
    local backup
    backup=$(ls -1dt "$HOME"/.bashrc.omb-backup-* 2>/dev/null | head -n1)
    if [ -f "$backup" ] && grep -q 'oh-my-bash.sh' "$backup"; then
      mv -f "$backup" "$HOME/.bashrc"
      echo ">>> Restored the managed ~/.bashrc that oh-my-bash replaced."
    else
      echo "!!! oh-my-bash replaced ~/.bashrc and the backup does not look like" >&2
      echo "    the managed one. Check $backup, then run 'chezmoi apply ~/.bashrc'." >&2
    fi
  fi
}

# ---------------------------------------------------------------------------
# Set default shell to bash
# ---------------------------------------------------------------------------
set_default_shell_bash() {
  local current_shell
  current_shell="$(getent passwd "$(whoami)" | cut -d: -f7)"
  if [ "$current_shell" = "/bin/bash" ] || [ "$current_shell" = "/usr/bin/bash" ]; then
    echo ">>> Default shell is already bash, skipping."
    return
  fi
  echo ">>> Changing default shell to bash..."
  chsh -s "$(command -v bash)"
  echo ">>> Default shell changed to bash. Log out and back in to take effect."
}

# ---------------------------------------------------------------------------
# Neovim
# ---------------------------------------------------------------------------
install_neovim() {
  # dot_config/nvim needs 0.12 — it uses vim.lsp.config/enable and pins
  # nvim-treesitter to `main`, whose README states master does not support
  # 0.12. So an older nvim does not count as installed: hgryoo-desktop sat on
  # the apt 0.9.5 for months because this used to return right here.
  local NVIM_MIN="0.12"
  if command -v nvim &>/dev/null; then
    local cur
    cur=$(nvim --version | head -n1 | sed 's/^NVIM v//')
    if [ "$(printf '%s\n' "$NVIM_MIN" "$cur" | sort -V | head -n1)" = "$NVIM_MIN" ]; then
      echo ">>> Neovim already installed (v$cur), skipping."
      return
    fi
    # The official tarball lands in ~/.local, which precedes /usr/bin on PATH,
    # so the distro package can stay where it is.
    echo ">>> Neovim v$cur is older than $NVIM_MIN — installing the official build to ~/.local."
    install_neovim_tarball
    return
  fi
  echo ">>> Installing Neovim..."
  case "$OS_ID" in
    ubuntu)
      # The distro package is the first choice — on a current Ubuntu it is new
      # enough, and it needs no third-party repository. The PPA exists for the
      # older LTSs that shipped 0.6/0.7, and it does not publish for a release
      # until some time after it appears: on 26.04 (resolute) it 404s, and an
      # add-apt-repository that fails leaves a broken source behind that makes
      # every later `apt-get update` fail.
      local want=12 have
      have=$(apt-cache policy neovim 2>/dev/null | awk '/Candidate:/{print $2}')
      if [ -n "$have" ] && [ "$have" != "(none)" ] \
         && [ "$(printf '%s\n' "0.$want" "${have#*:}" | sort -V | head -n1)" = "0.$want" ]; then
        echo ">>> Using the distro package (neovim $have)."
        sudo apt-get install -y neovim && return
      fi

      # Only reach for the PPA when it actually publishes for this release.
      local codename
      codename=$(. /etc/os-release && echo "$VERSION_CODENAME")
      if curl -fsI "https://ppa.launchpadcontent.net/neovim-ppa/stable/ubuntu/dists/$codename/Release" >/dev/null 2>&1; then
        echo ">>> Distro package too old — adding the neovim PPA."
        sudo add-apt-repository ppa:neovim-ppa/stable -y
        sudo apt-get update -y
        sudo apt-get install -y neovim && return
      fi
      echo ">>> No PPA for $codename — installing the official release to ~/.local."
      install_neovim_tarball
      ;;
    rocky)
      sudo dnf install -y neovim || install_neovim_tarball
      ;;
  esac
}

# Official static build, unpacked into ~/.local — no repository, no sudo.
install_neovim_tarball() {
  local tmp url
  url="https://github.com/neovim/neovim/releases/latest/download/nvim-linux-x86_64.tar.gz"
  tmp="$(mktemp -d)"
  if curl -fsSL "$url" | tar xz -C "$tmp" --strip-components=1; then
    mkdir -p "$HOME/.local"
    cp -a "$tmp"/. "$HOME/.local/"
    export PATH="$HOME/.local/bin:$PATH"
    echo ">>> Neovim installed: $(nvim --version 2>/dev/null | head -n1)"
  else
    echo "!!! Neovim install failed — install it by hand." >&2
  fi
  rm -rf "$tmp"
}

# ---------------------------------------------------------------------------
# direnv
# ---------------------------------------------------------------------------
install_direnv() {
  if command -v direnv &>/dev/null; then
    echo ">>> direnv already installed ($(direnv --version)), skipping."
    return
  fi
  echo ">>> Installing direnv..."
  case "$OS_ID" in
    ubuntu) sudo apt-get install -y direnv ;;
    rocky)  sudo dnf install -y direnv ;;
  esac
}

# ---------------------------------------------------------------------------
# fzf
# ---------------------------------------------------------------------------
install_fzf() {
  if command -v fzf &>/dev/null; then
    echo ">>> fzf already installed, skipping."
    return
  fi
  echo ">>> Installing fzf..."
  case "$OS_ID" in
    ubuntu) sudo apt-get install -y fzf ;;
    rocky)  sudo dnf install -y fzf ;;
  esac
}

# ---------------------------------------------------------------------------
# just (command runner) — via pre-built binary
# ---------------------------------------------------------------------------
install_just() {
  if command -v just &>/dev/null; then
    echo ">>> just already installed ($(just --version)), skipping."
    return
  fi
  echo ">>> Installing just..."
  curl --proto '=https' --tlsv1.2 -sSf https://just.systems/install.sh \
    | bash -s -- --to "$HOME/.local/bin"
}

# ---------------------------------------------------------------------------
# CUBRID tools — moved out of dotfiles.
#
# CUBRID-related skills (cubrid-analyze-ci-failures, cubrid-create-testcases,
# cubrid-build, cubrid-code-style, cubrid-org-jira-fetch, cubrid-rnd-jira-fetch)
# and their helper scripts (cubindent, indent_all, setcubrid.sh, build_cubrid.sh)
# are now installed from the cubrid_cv repo:
#
#   bash /data/cubrid_cv/scaffold/install.sh --list
#   bash /data/cubrid_cv/scaffold/install.sh --skills=cubrid-build,cubrid-org-jira-fetch
#   bash /data/cubrid_cv/scaffold/install.sh --all
#
# That installer also handles cubrid-jira-fetcher (`uv tool install`).
# Submodules cubrid/tools/{cubrid-jira-fetcher,my-cubrid-skills} have been
# removed from this repo's .gitmodules; run `git submodule deinit` and
# `git rm` on the old paths if they are still on disk.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# markitdown (Microsoft — file-to-Markdown converter)
# ---------------------------------------------------------------------------
install_markitdown() {
  if command -v markitdown &>/dev/null; then
    echo ">>> markitdown already installed, skipping."
    return
  fi
  echo ">>> Installing markitdown..."
  uv tool install 'markitdown[all]'
}

# ---------------------------------------------------------------------------
# lazydiff (TUI diff viewer — Rust)
# ---------------------------------------------------------------------------
install_lazydiff() {
  if command -v lazydiff &>/dev/null; then
    echo ">>> lazydiff already installed, skipping."
    return
  fi
  if ! command -v cargo &>/dev/null; then
    echo "WARNING: cargo not found, cannot install lazydiff." >&2
    return
  fi
  echo ">>> Installing lazydiff..."
  cargo install lazydiff
}

# ---------------------------------------------------------------------------
# lazygit (TUI for git)
# ---------------------------------------------------------------------------
install_lazygit() {
  if command -v lazygit &>/dev/null; then
    echo ">>> lazygit already installed ($(lazygit --version | head -n1)), skipping."
    return
  fi
  echo ">>> Installing lazygit..."
  local version
  version=$(curl -s https://api.github.com/repos/jesseduffield/lazygit/releases/latest \
    | grep '"tag_name"' | sed -E 's/.*"v([^"]+)".*/\1/')
  local tmpdir
  tmpdir=$(mktemp -d)
  trap "rm -rf $tmpdir" RETURN
  curl -Lo "$tmpdir/lazygit.tar.gz" \
    "https://github.com/jesseduffield/lazygit/releases/latest/download/lazygit_${version}_Linux_x86_64.tar.gz"
  tar xf "$tmpdir/lazygit.tar.gz" -C "$tmpdir" lazygit
  sudo install "$tmpdir/lazygit" /usr/local/bin/lazygit
  echo "lazygit: $(lazygit --version | head -n1)"
}

# ---------------------------------------------------------------------------
# Code Review Graph (uv tool, binary install only)
# https://github.com/tirth8205/code-review-graph
# Per-project setup is intentional: run 'code-review-graph install --platform
# claude-code' inside each project where you want it active. We do NOT run it
# globally because it (a) clobbers existing user-scope hooks and (b) drops
# CLAUDE.md / .mcp.json into whatever directory it's invoked from.
# ---------------------------------------------------------------------------
install_code_review_graph() {
  if ! command -v uv &>/dev/null; then
    echo "WARNING: uv not found, cannot install code-review-graph." >&2
    return
  fi
  if command -v code-review-graph &>/dev/null; then
    echo ">>> code-review-graph already installed ($(code-review-graph --version 2>/dev/null | head -n1)), skipping."
    return
  fi
  echo ">>> Installing code-review-graph via uv tool..."
  uv tool install code-review-graph
  export PATH="$HOME/.local/bin:$PATH"
  echo ">>> Binary installed. Per-project setup: cd <project> && code-review-graph install --platform claude-code"
}

# ---------------------------------------------------------------------------
# Token Savior (uv tool, MCP server)
# https://github.com/Mibayy/token-savior
# Binary install only — MCP registration is handled by scripts/install_mcp.sh.
# ---------------------------------------------------------------------------
install_token_savior() {
  if ! command -v uv &>/dev/null; then
    echo "WARNING: uv not found, cannot install token-savior." >&2
    return
  fi
  if command -v token-savior &>/dev/null; then
    echo ">>> token-savior already installed, skipping."
    return
  fi
  echo ">>> Installing token-savior-recall[mcp] via uv tool..."
  uv tool install 'token-savior-recall[mcp]'
  export PATH="$HOME/.local/bin:$PATH"
  echo ">>> Token Savior installed. Register MCP via: bash scripts/install_mcp.sh"
}

# ---------------------------------------------------------------------------
# tmux + oh-my-tmux (gpakosz/.tmux)
# chezmoi deploys ~/.tmux.conf.local with user overrides.
# This step installs tmux itself and wires ~/.tmux.conf → ~/.tmux/.tmux.conf.
# ---------------------------------------------------------------------------
install_tmux() {
  # 1) tmux binary
  if command -v tmux &>/dev/null; then
    echo ">>> tmux already installed ($(tmux -V)), skipping package install."
  else
    echo ">>> Installing tmux..."
    case "$OS_ID" in
      ubuntu) sudo apt-get install -y tmux ;;
      rocky)  sudo dnf install -y tmux ;;
    esac
  fi

  # 2) oh-my-tmux repo
  if [ -d "$HOME/.tmux/.git" ]; then
    echo ">>> oh-my-tmux already cloned at ~/.tmux, pulling latest..."
    git -C "$HOME/.tmux" pull --ff-only || echo "WARNING: oh-my-tmux pull failed, continuing."
  else
    echo ">>> Cloning oh-my-tmux to ~/.tmux..."
    git clone --depth=1 https://github.com/gpakosz/.tmux.git "$HOME/.tmux"
  fi

  # 3) ~/.tmux.conf symlink → ~/.tmux/.tmux.conf (oh-my-tmux entrypoint)
  local target="$HOME/.tmux/.tmux.conf"
  local link="$HOME/.tmux.conf"
  if [ -L "$link" ] && [ "$(readlink -f "$link")" = "$(readlink -f "$target")" ]; then
    echo ">>> ~/.tmux.conf already points to oh-my-tmux, skipping."
  else
    [ -e "$link" ] && mv -v "$link" "$link.bak.$(date +%Y%m%d%H%M%S)"
    ln -sfn "$target" "$link"
    echo ">>> Linked $link → $target"
  fi

  # Note: ~/.tmux.conf.local is managed by chezmoi — do not touch it here.
}

# ---------------------------------------------------------------------------
# Alacritty (GPU-accelerated terminal emulator)
# Config is deployed by chezmoi to ~/.config/alacritty/alacritty.toml
#
# Built with cargo on both distros. Ubuntu's apt package is 0.13.x, and herdr's
# troubleshooting page names 0.15.0 as the first Alacritty whose kitty keyboard
# reporting stops sending Enter, Tab and Backspace twice.
#
# Korean input on X11 stays unreliable even at 0.17.0. Alacritty takes IME
# input over XIM and now and then writes the space that ends a Hangul word
# before that word's last syllable ("확실히 낫다" -> "확실 히낫다"), with
# ibus-hangul and fcitx5-hangul alike. A byte probe run straight in Alacritty,
# without herdr, caught it in that order, so herdr and Claude Code only pass
# it on. gnome-terminal, which takes IME input through GTK rather than XIM,
# types it correctly, so Korean-heavy work belongs there.
#
# The apt copy is removed so only one alacritty exists. cargo installs no
# desktop entry, so upstream's is copied from the crate source under the file
# ID the apt package used (Alacritty.desktop), which keeps a dock pin working.
# Rocky: Alacritty isn't in EPEL for Rocky 9, so cargo was already the path.
# ---------------------------------------------------------------------------
ALACRITTY_MIN_VERSION=0.15.0

install_alacritty() {
  local have
  have=$(alacritty --version 2>/dev/null | awk '{print $2}')
  if [ -n "$have" ] \
     && [ "$(printf '%s\n' "$ALACRITTY_MIN_VERSION" "$have" | sort -V | head -n1)" = "$ALACRITTY_MIN_VERSION" ]; then
    echo ">>> alacritty $have already installed (>= $ALACRITTY_MIN_VERSION), skipping."
    return
  fi
  if ! command -v cargo &>/dev/null; then
    echo "WARNING: cargo not found — skipping alacritty install." >&2
    return
  fi
  echo ">>> Installing alacritty with cargo${have:+ (replacing $have)}..."
  case "$OS_ID" in
    ubuntu)
      sudo DEBIAN_FRONTEND=noninteractive apt-get install -y \
        cmake g++ pkg-config libfontconfig1-dev libxcb-xfixes0-dev \
        libxkbcommon-dev python3
      ;;
    rocky)
      sudo dnf install -y cmake freetype-devel fontconfig-devel \
        libxcb-devel libxkbcommon-devel g++
      ;;
  esac
  cargo install alacritty --locked

  if [ "$OS_ID" = ubuntu ] && dpkg -s alacritty &>/dev/null; then
    sudo apt-get remove -y alacritty
  fi

  local bin="$HOME/.cargo/bin/alacritty" ver extra
  ver=$("$bin" --version | awk '{print $2}')
  extra=$(ls -d "${CARGO_HOME:-$HOME/.cargo}"/registry/src/*/alacritty-"$ver"/extra 2>/dev/null | head -n1)
  if [ -z "$extra" ]; then
    echo "WARNING: alacritty $ver crate source not found — no desktop entry installed." >&2
    return
  fi
  mkdir -p "$HOME/.local/share/applications" "$HOME/.local/share/icons/hicolor/scalable/apps"
  sed "s|^\(Try\)\?Exec=alacritty|\1Exec=$bin|" "$extra/linux/Alacritty.desktop" \
    > "$HOME/.local/share/applications/Alacritty.desktop"
  cp "$extra/logo/alacritty-term.svg" "$HOME/.local/share/icons/hicolor/scalable/apps/Alacritty.svg"
}

# ---------------------------------------------------------------------------
# Tailscale
# ---------------------------------------------------------------------------
install_tailscale() {
  if command -v tailscale &>/dev/null; then
    echo ">>> Tailscale already installed ($(tailscale --version | head -n1)), skipping install."
  else
    echo ">>> Installing Tailscale..."
    curl -fsSL https://tailscale.com/install.sh | sh
  fi

  # Joining is the part that matters on a fresh machine, and it is the part
  # that wants a browser. An auth key in secrets.env removes that round trip.
  if tailscale status &>/dev/null; then
    echo ">>> Tailscale already on the tailnet ($(tailscale status --self --peers=false 2>/dev/null | awk '{print $2}' | head -n1))."
    return
  fi
  local secrets="$SCRIPT_DIR/../secrets.env"
  # shellcheck disable=SC1090
  [ -f "$secrets" ] && . "$secrets"
  if [ -n "${TAILSCALE_AUTH_KEY:-}" ]; then
    echo ">>> Joining the tailnet with the key from secrets.env..."
    sudo tailscale up --auth-key="$TAILSCALE_AUTH_KEY" --ssh \
      || echo "!!! tailscale up failed — the key may be expired. Run 'sudo tailscale up' by hand." >&2
  else
    echo ">>> TAILSCALE_AUTH_KEY not set — run 'sudo tailscale up' to join."
  fi
}

# ---------------------------------------------------------------------------
# gh (GitHub CLI)
# ---------------------------------------------------------------------------
install_gh() {
  if command -v gh &>/dev/null; then
    echo ">>> gh already installed ($(gh --version | head -n1)), skipping."
    return
  fi
  echo ">>> Installing GitHub CLI..."
  case "$OS_ID" in
    ubuntu)
      curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
        | sudo dd of=/usr/share/keyrings/githubcli-archive-keyring.gpg
      echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
        | sudo tee /etc/apt/sources.list.d/github-cli.list >/dev/null
      sudo apt-get update -y && sudo apt-get install -y gh
      ;;
    rocky)
      sudo dnf install -y 'dnf-command(config-manager)' 2>/dev/null || true
      sudo dnf config-manager --add-repo https://cli.github.com/packages/rpm/gh-cli.repo
      sudo dnf install -y gh
      ;;
  esac
}

# ---------------------------------------------------------------------------
# Google Chrome
# The archify skill (hgryoo/scaffold) ends every diagram with a real-browser
# check, and finalize fails at that gate when no google-chrome or chromium is
# on PATH. Chrome's own package also registers Google's repo, so apt / dnf
# keep it current afterwards. Google ships Linux Chrome for x86_64 only.
# ---------------------------------------------------------------------------
chrome_bin() {
  local bin
  for bin in google-chrome google-chrome-stable chromium chromium-browser; do
    command -v "$bin" &>/dev/null && { echo "$bin"; return 0; }
  done
  return 1
}

install_chrome() {
  local bin
  if bin="$(chrome_bin)"; then
    echo ">>> $bin already installed ($("$bin" --version 2>/dev/null | head -n1)), skipping."
    return
  fi
  if [ "$(uname -m)" != x86_64 ]; then
    echo "WARNING: no Google Chrome build for $(uname -m); install chromium for archify." >&2
    return
  fi
  echo ">>> Installing Google Chrome..."
  case "$OS_ID" in
    ubuntu)
      local deb
      deb="$(mktemp --suffix=.deb)"
      chmod 644 "$deb"
      { curl -fsSL -o "$deb" https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb \
          && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y "$deb"; } \
        || echo "WARNING: Google Chrome install failed (continuing)." >&2
      rm -f "$deb"
      ;;
    rocky)
      sudo dnf install -y https://dl.google.com/linux/direct/google-chrome-stable_current_x86_64.rpm \
        || echo "WARNING: Google Chrome install failed (continuing)." >&2
      ;;
  esac
}

# ---------------------------------------------------------------------------
# nvm + Node.js
# The agent tooling (codex, gemini, openclaw, sisyphus) and the slide pipeline
# (marp-cli, mermaid-cli, slides-grab) all run on a user-owned Node, not the
# distro one. nvm keeps that Node out of /usr and lets the version move.
# obsidian-cli and qmd are deliberately left to install_kb.sh.
# ---------------------------------------------------------------------------
NVM_DIR_DEFAULT="$HOME/.nvm"
NODE_VERSION="${NODE_VERSION:-24}"

NPM_GLOBALS=(
  "@openai/codex"
  "@google/gemini-cli"
  "oh-my-claude-sisyphus"
  "openclaw"
  "@marp-team/marp-cli"
  "@mermaid-js/mermaid-cli"
  "slides-grab"
  # nvim-treesitter (main branch) shells out to this to build parsers.
  "tree-sitter-cli"
)

install_nvm() {
  export NVM_DIR="${NVM_DIR:-$NVM_DIR_DEFAULT}"

  if [ -s "$NVM_DIR/nvm.sh" ]; then
    echo ">>> nvm already installed at $NVM_DIR, skipping install."
  else
    echo ">>> Installing nvm..."
    curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.3/install.sh | bash
  fi

  # shellcheck disable=SC1091
  . "$NVM_DIR/nvm.sh"

  if nvm ls "$NODE_VERSION" &>/dev/null; then
    echo ">>> Node $NODE_VERSION already installed, skipping."
  else
    echo ">>> Installing Node $NODE_VERSION..."
    nvm install "$NODE_VERSION"
  fi
  nvm alias default "$NODE_VERSION" >/dev/null
  nvm use default >/dev/null
  echo ">>> Node: $(node --version)  npm: $(npm --version)"

  echo ">>> Installing global npm packages..."
  for pkg in "${NPM_GLOBALS[@]}"; do
    if npm ls -g --depth=0 "$pkg" &>/dev/null; then
      echo "    - $pkg already installed, skipping."
    else
      echo "    - $pkg"
      npm install -g "$pkg" || echo "    !!! $pkg failed — install by hand." >&2
    fi
  done
}

# ---------------------------------------------------------------------------
# snip (CLI token killer — replaces rtk)
# https://github.com/edouard-claude/snip
# `snip init` installs the Claude Code PreToolUse hook that rewrites shell
# commands through the filter pipeline. Documented in dot_claude/SNIP.md.
# ---------------------------------------------------------------------------
install_snip() {
  if command -v snip &>/dev/null; then
    echo ">>> snip already installed ($(snip --version 2>/dev/null | head -n1)), skipping."
    return
  fi
  echo ">>> Installing snip..."
  curl -fsSL https://raw.githubusercontent.com/edouard-claude/snip/master/install.sh | sh
  export PATH="$HOME/.local/bin:$PATH"
  # Same reason as install_rtk: `snip init` installs a Claude Code hook under
  # ~/.claude, which does not exist yet this early in the run.
  mkdir -p "$HOME/.claude"
  if command -v snip &>/dev/null; then
    snip init || echo "!!! snip init failed — run 'snip init' by hand." >&2
  else
    echo "!!! snip not on PATH after install — run 'snip init' by hand." >&2
  fi
}

# ---------------------------------------------------------------------------
# uv tools
# Standalone Python CLIs kept out of any project venv. markitdown,
# code-review-graph and token-savior have their own functions above because
# they carry extra setup; these are plain installs.
# ---------------------------------------------------------------------------
UV_TOOLS=(
  "git+https://github.com/vimkim/cubrid-jira-fetcher|cubrid-jira-fetch"
  "copyparty|copyparty"
  "openai-whisper|whisper"
)

install_uv_tools() {
  if ! command -v uv &>/dev/null; then
    echo "WARNING: uv not found, cannot install uv tools." >&2
    return
  fi
  for entry in "${UV_TOOLS[@]}"; do
    IFS='|' read -r spec bin <<<"$entry"
    if command -v "$bin" &>/dev/null; then
      echo ">>> $bin already installed, skipping."
      continue
    fi
    echo ">>> Installing $spec via uv tool..."
    uv tool install "$spec" || echo "!!! $spec failed — install by hand." >&2
  done
  export PATH="$HOME/.local/bin:$PATH"
}

# ---------------------------------------------------------------------------
# bison 3.0.5 (CUBRID)
# Ubuntu 24.04 ships bison 3.8, whose generated parsers do not build against
# CUBRID's grammar. docs/install_build_requirements.md pins 3.0.5, so build it
# from source into ~/bin and shadow the distro one via the ~/bin PATH entry
# that .bashrc already prepends. Also plants the `yacc` wrapper CUBRID expects.
# ---------------------------------------------------------------------------
BISON_VERSION="3.0.5"

install_bison_cubrid() {
  if [ -x "$HOME/bin/bison" ] && "$HOME/bin/bison" --version 2>/dev/null | head -n1 | grep -q "$BISON_VERSION"; then
    echo ">>> bison $BISON_VERSION already in ~/bin, skipping."
    return
  fi
  echo ">>> Building bison $BISON_VERSION from source (CUBRID needs it, not the distro 3.8)..."
  local tmp
  tmp="$(mktemp -d)"
  (
    cd "$tmp"
    curl -fsSL "https://ftp.gnu.org/gnu/bison/bison-$BISON_VERSION.tar.gz" | tar xz
    cd "bison-$BISON_VERSION"
    ./configure --prefix="$HOME" >/dev/null
    make -j"$(nproc)" >/dev/null
    make install >/dev/null
  ) || { echo "!!! bison build failed — build it by hand." >&2; rm -rf "$tmp"; return; }
  rm -rf "$tmp"

  # CUBRID's build invokes `yacc`; GNU bison provides it via -y.
  cat > "$HOME/bin/yacc" <<'YACC'
#! /bin/sh
exec "$HOME/bin/bison" -y "$@"
YACC
  chmod +x "$HOME/bin/yacc"
  echo ">>> bison installed: $("$HOME/bin/bison" --version | head -n1)"
}

# ---------------------------------------------------------------------------
# ~/bin — links to installed packages
# The extensionless script names (`cl-tabs`, not `cl-tabs.sh`) are not made
# here: run_onchange_after_bin-aliases.sh.tmpl makes them on `chezmoi apply`,
# the only step a machine that just pulls the dotfiles runs. This keeps only
# the links that point at something a package above installed.
# ---------------------------------------------------------------------------
install_local_bin() {
  [ -d "$HOME/bin" ] || { echo ">>> ~/bin missing (run chezmoi apply first), skipping."; return; }

  # Ubuntu ships fd-find as `fdfind` — the binary name `fd` belongs to another
  # package. Every tool that looks for a fast finder, nvim's picker included,
  # looks for `fd`.
  if ! command -v fd >/dev/null 2>&1 && command -v fdfind >/dev/null 2>&1; then
    ln -sfn "$(command -v fdfind)" "$HOME/bin/fd" && echo ">>> ~/bin/fd -> fdfind"
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Korean — fonts, input method, and the CJK language preference
#
# Noto Sans CJK is one family with per-language variants, and with nothing to
# choose between them fontconfig picks by order, not by language: on a fresh
# 26.04 `fc-match -s :lang=ko` answers "Noto Sans CJK JP". Korean then renders
# in Japanese glyph forms for every shared Han character. The fix is a
# fontconfig preference, not another font.
# ---------------------------------------------------------------------------
install_korean() {
  echo ">>> Korean: fonts, ibus-hangul, locale"
  case "$OS_ID" in
    ubuntu)
      local pkgs=(fonts-noto-cjk fonts-noto-cjk-extra ibus-hangul language-pack-ko)
      # fonts-nanum is worth having for documents; it is not in every release.
      LC_ALL=C apt-cache policy fonts-nanum 2>/dev/null | grep -q "Candidate: [0-9]" \
        && pkgs+=(fonts-nanum)
      sudo DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkgs[@]}"
      sudo locale-gen ko_KR.UTF-8 >/dev/null
      ;;
    rocky)
      sudo dnf install -y google-noto-sans-cjk-fonts ibus-hangul langpacks-ko
      ;;
  esac

  # Prefer the KR variant for Korean text. Without this the JP variant wins and
  # 漢字 shared with Japanese are drawn in Japanese forms.
  mkdir -p "$HOME/.config/fontconfig/conf.d"
  cat > "$HOME/.config/fontconfig/conf.d/60-ko-prefer-cjk-kr.conf" <<'XML'
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
<!-- Written by dotfiles/scripts/install.sh (install_korean).
     Noto Sans CJK ships one family per language; fontconfig otherwise picks
     the first it finds, which is the JP variant. -->
<fontconfig>
  <match target="pattern">
    <test name="lang" compare="contains"><string>ko</string></test>
    <test name="family"><string>sans-serif</string></test>
    <edit name="family" mode="prepend" binding="strong"><string>Noto Sans CJK KR</string></edit>
  </match>
  <match target="pattern">
    <test name="lang" compare="contains"><string>ko</string></test>
    <test name="family"><string>serif</string></test>
    <edit name="family" mode="prepend" binding="strong"><string>Noto Serif CJK KR</string></edit>
  </match>
  <match target="pattern">
    <test name="lang" compare="contains"><string>ko</string></test>
    <test name="family"><string>monospace</string></test>
    <edit name="family" mode="prepend" binding="strong"><string>Noto Sans Mono CJK KR</string></edit>
  </match>
</fontconfig>
XML
  fc-cache -f >/dev/null 2>&1 || true
  echo ">>> Korean fallback now: $(fc-match -s :lang=ko 2>/dev/null | head -n1)"

  # ibus-hangul is installed above; wiring it into the running desktop needs a
  # session bus, which a provisioning run over ssh does not have. Only do it
  # when there is one, and say so when there is not.
  if [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ] && command -v gsettings &>/dev/null; then
    gsettings set org.gnome.desktop.input-sources sources \
      "[('xkb', 'us'), ('ibus', 'hangul')]" 2>/dev/null \
      && echo ">>> Input sources set to us + hangul."
  else
    echo ">>> No desktop session here — add Korean (Hangul) in Settings ▸ Keyboard,"
    echo "    or run: gsettings set org.gnome.desktop.input-sources sources \"[('xkb', 'us'), ('ibus', 'hangul')]\""
  fi
}

# ---------------------------------------------------------------------------
# Terminal font — Maple Mono NF for Latin, Jetendard for Hangul, Medium
#
# Maple Mono NF (https://github.com/subframe7536/maple-font) has no Hangul.
# Jetendard (https://github.com/kuskhan/jetendard) is JetBrains Mono Nerd Font
# Mono with Pretendard Hangul fitted into exactly two cells; both have a 0.6 em
# advance and the same ascent and descent, so its Hangul lines up with Maple's
# grid. gnome-terminal and Alacritty each take one family, so a fontconfig rule
# puts Jetendard right after Maple Mono NF. Both fonts are OFL 1.1.
# ---------------------------------------------------------------------------
MAPLE_MONO_VERSION=7.9
JETENDARD_VERSION=0.1.0

# install_font_zip DIR VERSION URL MEMBERS — MEMBERS is an unzip pattern.
install_font_zip() {
  local dir=$1 version=$2 url=$3 members=$4 tmp
  if [ "$(cat "$dir/VERSION" 2>/dev/null)" = "$version" ]; then
    echo ">>> $(basename "$dir") $version already installed, skipping."
    return
  fi
  echo ">>> Installing $(basename "$dir") $version..."
  tmp=$(mktemp -d)
  curl -fsSL -o "$tmp/font.zip" "$url"
  unzip -q -j "$tmp/font.zip" "$members" -d "$tmp/fonts"
  rm -rf "$dir"
  mkdir -p "$dir"
  install -m 0644 "$tmp"/fonts/*.ttf "$dir/"
  echo "$version" > "$dir/VERSION"
  rm -rf "$tmp"
}

install_terminal_fonts() {
  local fonts="$HOME/.local/share/fonts"
  install_font_zip "$fonts/maple-mono-nf" "$MAPLE_MONO_VERSION" \
    "https://github.com/subframe7536/maple-font/releases/download/v$MAPLE_MONO_VERSION/MapleMono-NF.zip" \
    '*.ttf'
  # The Jetendard zip also carries __MACOSX/ resource forks; take only ttf/.
  install_font_zip "$fonts/jetendard" "$JETENDARD_VERSION" \
    "https://github.com/kuskhan/jetendard/releases/download/v$JETENDARD_VERSION/Jetendard-TTF.zip" \
    'ttf/*.ttf'

  # binding="strong" ranks Jetendard above fonts that only match lang=ko, which
  # Jetendard does not claim (it has no Hanja). Hanja then goes to the KR
  # variant of Noto CJK: the desktop locale is often en_US, so the lang=ko rule
  # from install_korean does not reach the terminal.
  mkdir -p "$HOME/.config/fontconfig/conf.d"
  cat > "$HOME/.config/fontconfig/conf.d/61-maple-mono-jetendard.conf" <<'XML'
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
<!-- Written by dotfiles/scripts/install.sh (install_terminal_fonts).
     Maple Mono NF has no Hangul; draw it with Jetendard, whose Hangul is
     exactly two Maple cells wide, before any other fallback. Jetendard has no
     Hanja; take it from the KR variant of Noto CJK, not the JP one. -->
<fontconfig>
  <match target="pattern">
    <test name="family"><string>Maple Mono NF</string></test>
    <edit name="family" mode="append" binding="strong"><string>Jetendard</string><string>Noto Sans Mono CJK KR</string></edit>
  </match>
</fontconfig>
XML
  fc-cache -f >/dev/null 2>&1 || true
  echo ">>> Hangul in Maple Mono NF now: $(fc-match 'Maple Mono NF:medium:charset=ac00' family style 2>/dev/null)"

  # Alacritty names the font in its managed config; gnome-terminal keeps it in
  # dconf, which needs the desktop's session bus.
  command -v gnome-terminal &>/dev/null || return 0
  if [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ] && command -v gsettings &>/dev/null; then
    local profile key
    profile=$(gsettings get org.gnome.Terminal.ProfilesList default | tr -d "'")
    key="org.gnome.Terminal.Legacy.Profile:/org/gnome/terminal/legacy/profiles:/:$profile/"
    gsettings set "$key" use-system-font false
    gsettings set "$key" font 'Maple Mono NF Medium 12'
    echo ">>> gnome-terminal default profile font: Maple Mono NF Medium 12"
  else
    echo ">>> No desktop session here — set gnome-terminal's font to"
    echo "    'Maple Mono NF Medium 12' in Preferences ▸ Profile ▸ Text."
  fi
}

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
print_summary() {
  echo
  echo "============================================================"
  echo " Install summary"
  echo "============================================================"
  command -v gcc    &>/dev/null && echo "GCC    : $(gcc --version | head -n1)"   || echo "GCC    : not found"
  command -v cmake  &>/dev/null && echo "CMake  : $(cmake --version | head -n1)" || echo "CMake  : not found"
  command -v ninja  &>/dev/null && echo "Ninja  : $(ninja --version)"             || echo "Ninja  : not found"
  command -v bison  &>/dev/null && echo "Bison  : $(bison --version | head -n1)" || echo "Bison  : not found"
  command -v ccache &>/dev/null && echo "ccache : $(ccache --version | head -n1)" || echo "ccache : not found"
  command -v java   &>/dev/null && echo "Java   : $(java -version 2>&1 | head -n1)" || echo "Java   : not found"
  command -v uv     &>/dev/null && echo "uv     : $(uv --version)"                || echo "uv     : not found"
  command -v rustc  &>/dev/null && echo "Rust   : $(rustc --version)"             || echo "Rust   : not found"
  command -v nvim   &>/dev/null && echo "Neovim : $(nvim --version | head -n1)"  || echo "Neovim : not found"
  command -v direnv &>/dev/null && echo "direnv : $(direnv --version)"            || echo "direnv : not found"
  command -v fzf    &>/dev/null && echo "fzf    : $(fzf --version)"               || echo "fzf    : not found"
  command -v just   &>/dev/null && echo "just   : $(just --version)"              || echo "just   : not found"
  command -v markitdown &>/dev/null && echo "markitdown: $(markitdown --version 2>/dev/null | head -n1)" || echo "markitdown: not found"
  command -v lazydiff   &>/dev/null && echo "lazydiff  : installed"                                       || echo "lazydiff  : not found"
  command -v lazygit    &>/dev/null && echo "lazygit   : $(lazygit --version | head -n1)"                 || echo "lazygit   : not found"
  command -v tmux       &>/dev/null && echo "tmux      : $(tmux -V)"                                        || echo "tmux      : not found"
  command -v alacritty  &>/dev/null && echo "alacritty : $(alacritty --version | head -n1)"                || echo "alacritty : not found"
  chrome_bin            &>/dev/null && echo "chrome    : $("$(chrome_bin)" --version 2>/dev/null | head -n1)" || echo "chrome    : not found"
  command -v tailscale  &>/dev/null && echo "tailscale : $(tailscale --version | head -n1)"                || echo "tailscale : not found"
  command -v gh         &>/dev/null && echo "gh        : $(gh --version | head -n1)"                      || echo "gh        : not found"
  command -v snip       &>/dev/null && echo "snip      : $(snip --version 2>/dev/null | head -n1)"        || echo "snip      : not found"
  command -v node       &>/dev/null && echo "node      : $(node --version)"                               || echo "node      : not found"
  command -v codex      &>/dev/null && echo "codex     : $(codex --version 2>/dev/null | head -n1)"       || echo "codex     : not found"
  command -v gemini     &>/dev/null && echo "gemini    : $(gemini --version 2>/dev/null | head -n1)"      || echo "gemini    : not found"
  [ -x "$HOME/bin/bison" ] && echo "bison     : $("$HOME/bin/bison" --version | head -n1) (~/bin)" || echo "bison     : not in ~/bin"
  command -v ant        &>/dev/null && echo "ant       : $(ant -version 2>/dev/null | head -n1)"          || echo "ant       : not found"
  command -v fc-match   &>/dev/null && echo "korean    : $(fc-match -s :lang=ko 2>/dev/null | head -n1 | cut -d: -f2- | cut -c1-40)" || echo "korean    : fontconfig not found"
  [ -f "$HOME/.local/share/fonts/maple-mono-nf/VERSION" ] && echo "maple mono: $(cat "$HOME/.local/share/fonts/maple-mono-nf/VERSION")" || echo "maple mono: not found"
  [ -f "$HOME/.local/share/fonts/jetendard/VERSION" ] && echo "jetendard : $(cat "$HOME/.local/share/fonts/jetendard/VERSION")" || echo "jetendard : not found"
  command -v cubrid-jira-fetch &>/dev/null && echo "jira-fetch: installed"                                || echo "jira-fetch: not found"
  command -v claude &>/dev/null && echo "claude : $(claude --version | head -n1)" || echo "claude : not found"
  command -v herdr  &>/dev/null && echo "herdr  : $(herdr --version 2>/dev/null | head -n1)"       || echo "herdr  : not found"
  command -v teams  &>/dev/null && echo "teams  : $(teams --version 2>/dev/null | head -n1)"       || echo "teams  : not found"
  [ -x "$HOME/bin/devtunnel" ] || command -v devtunnel &>/dev/null && echo "devtunnel: installed"   || echo "devtunnel: not found"
  [ -x "$HOME/.local/bin/hermes" ] || command -v hermes &>/dev/null && echo "hermes : installed"   || echo "hermes : not found"
  check_claude_accounts
  command -v omc    &>/dev/null && echo "omc    : $(omc --version 2>/dev/null || echo 'installed')" || echo "omc    : not found"
  command -v code-review-graph &>/dev/null && echo "code-review-graph: $(code-review-graph --version 2>/dev/null | head -n1 || echo installed)" || echo "code-review-graph: not found"
  command -v token-savior      &>/dev/null && echo "token-savior     : $(token-savior --version 2>/dev/null | head -n1 || echo installed)"      || echo "token-savior     : not found"
  echo "============================================================"
  echo "Done! Run 'source ~/.bashrc' to reload your shell."
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
  detect_os
  echo ">>> Detected OS: $OS_ID"

  case "$OS_ID" in
    ubuntu)
      install_base_ubuntu
      ;;
    rocky)
      install_base_rocky
      ;;
    *)
      echo "ERROR: Unsupported OS '$OS_ID'. Supported: ubuntu, rocky." >&2
      exit 1
      ;;
  esac

  install_uv
  install_rust
  install_markitdown
  install_lazydiff
  install_lazygit
  install_ohmybash
  set_default_shell_bash
  install_neovim
  install_direnv
  install_fzf
  install_just
  install_nvm
  install_tmux
  install_alacritty
  install_tailscale
  install_gh
  install_chrome
  install_snip
  install_uv_tools
  install_bison_cubrid
  install_korean
  install_terminal_fonts
  install_local_bin
  install_claude_settings
  install_karpathy_skills
  install_scaffold_skills
  install_presentation_workspace
  sync_claude_skills
  install_archify_rules
  install_claude_code
  install_herdr
  install_teams_cli
  install_devtunnel
  install_hermes
  install_code_review_graph
  install_token_savior

  # Optional modules
  if $OPT_KB; then
    echo
    echo ">>> Installing knowledge base tools..."
    source "$SCRIPT_DIR/install_kb.sh"
  fi

  if $OPT_LLM; then
    echo
    echo ">>> Installing local LLM tools..."
    source "$SCRIPT_DIR/install_local_llm.sh"
  fi

  print_summary
}

main
