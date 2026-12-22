#!/bin/bash
# =========================================================
# mm_install.sh
# Bootstrap setup script — installs apps and configures Mac Manager automation
#
# Usage (once on a new Mac):
#   bash ~/Repositories/dev/mac-workstation/scripts/mm_install.sh
#
# What this script does:
#   1. Creates a command wrapper:
#        ~/.local/bin/mm
#   2. Installs Homebrew if needed
#   3. Installs all apps and CLI tools from the Brewfile (brew bundle)
#   4. Starts Ollama for this Mac only and installs the managed models
#   5. Registers mm_auto.sh as a weekly launchd agent
#        (every Saturday at 02:00)
#
# After installation:
#   mm auto
#   mm maintain
#   mm backup
#   mm install
#   mm doctor
# =========================================================

set -o pipefail
set -u

SKIP_MODELS=0
case "$*" in
    "") ;;
    --skip-models) SKIP_MODELS=1 ;;
    -h|--help) echo "Usage: mm install [--skip-models]"; exit 0 ;;
    *) echo "Usage: mm install [--skip-models]" >&2; exit 1 ;;
esac

REPO_ROOT="$HOME/Repositories/dev/mac-workstation"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_DIR="$HOME/.local/bin"
MM_PATH="$BIN_DIR/mm"
ZSHRC_PATH="$HOME/.zshrc"

echo "── 🚀 Installation started ──"

if [[ "$SCRIPT_DIR" != "$REPO_ROOT/scripts" || ! -d "$REPO_ROOT/.git" ]]; then
    echo "❌ Run this installer from the canonical Git checkout:"
    echo "   $REPO_ROOT/scripts/mm_install.sh"
    exit 1
fi

mkdir -p "$BIN_DIR"
chmod +x "$SCRIPT_DIR"/*.sh

# ── Create mm command wrapper ────────────────────────────

cat > "$MM_PATH" <<'EOF'
#!/bin/zsh

MM_SCRIPTS_DIR="$HOME/Repositories/dev/mac-workstation/scripts"

case "$1" in
  auto|maintain|backup|install|doctor|triage|restore|selftest)
    MM_CMD="$1"
    shift
    exec "$MM_SCRIPTS_DIR/mm_${MM_CMD}.sh" "$@"
    ;;
  help|"")
    echo "Usage:"
    echo "  mm auto      # automated maintenance"
    echo "  mm maintain  # run maintenance now (includes one secrets-backup prompt)"
    echo "  mm backup    # back up SSH, GPG and git profile in one vault session"
    echo "  mm install [--skip-models]  # run setup"
    echo "  mm doctor    # check setup health"
    echo "  mm selftest  # verify git hooks plus backup/restore safeguards"
    echo "  mm triage    # quick file/malware triage"
    echo "  mm restore   # restore SSH/GPG/git identity from the vault (dry run by default)"
    ;;
  *)
    echo "Unknown command: $1"
    echo "Usage: mm help"
    exit 1
    ;;
esac
EOF

chmod +x "$MM_PATH"

# ── Load shared functions and config ─────────────────────

source "$SCRIPT_DIR/mm_common.sh"
mkdir -p "$LOG_DIR"
RUN_LOG="$LOG_DIR/install_$(date '+%Y-%m-%d_%H-%M-%S').log"
exec > >(tee -a "$RUN_LOG") 2>&1
trap 'record_script_result "mm_install.sh" "$?" "$RUN_LOG"' EXIT

echo
echo "── 🍺 Homebrew ───────────────────────────────────"

if ensure_brew; then
    log_ok "Homebrew available"
else
    log_error "Homebrew installation failed"
    exit 1
fi

run_step "brew update" brew update

echo
echo "── ⚙️  Configuration ─────────────────────────────"

setup_mm_command_path() {
    # Literal line written to ~/.zshrc; expansion must happen in future shells.
    # shellcheck disable=SC2016
    local path_line='export PATH="$HOME/.local/bin:$PATH"'

    touch "$ZSHRC_PATH" || return 1
    if ! grep -Fqx "$path_line" "$ZSHRC_PATH"; then
        if [[ -s "$ZSHRC_PATH" ]]; then
            echo "" >> "$ZSHRC_PATH" || return 1
        fi
        {
            echo "# Mac Manager CLI"
            echo "$path_line"
        } >> "$ZSHRC_PATH" || return 1
    fi

    export PATH="$BIN_DIR:$PATH"
}

run_step "mm command PATH setup" setup_mm_command_path
run_step "git excludes, hooks and identity setup" setup_git_global
setup_icloud_downloads_link

# ── Install apps ─────────────────────
# The full app and CLI tool list is declarative in the Brewfile; brew bundle
# installs what is missing. --no-upgrade: upgrades belong to mm maintain/auto.

echo
echo "── 📦 Applications & CLI tools ───────────────────"

if [[ -f "$BREWFILE" ]]; then
    run_step "brew bundle install (Brewfile)" \
        brew bundle install --file "$BREWFILE" --no-upgrade
else
    log_error "Brewfile not found: $BREWFILE"
fi

echo
echo "── 🦙 Ollama ─────────────────────────────────────"

OLLAMA_READY=0
if configure_ollama_service && wait_for_ollama; then
    OLLAMA_READY=1
    log_ok "Ollama Mac Manager service running at $OLLAMA_HOST"
else
    log_error "Ollama Mac Manager service setup failed"
fi

if [[ "$SKIP_MODELS" -eq 1 ]]; then
    log_info "Ollama model downloads skipped"
elif [[ "$OLLAMA_READY" -eq 1 ]]; then
    MODEL_PRESENT=0
    MODEL_INSTALLED=0
    MODEL_FAILED=0
    MODEL_FAILED_NAMES=""

    for model in "${OLLAMA_MODELS[@]}"; do
        if ollama show "$model" >/dev/null 2>&1; then
            MODEL_PRESENT=$((MODEL_PRESENT + 1))
        else
            if pull_ollama_model_with_retry "$model"; then
                MODEL_INSTALLED=$((MODEL_INSTALLED + 1))
            else
                MODEL_FAILED=$((MODEL_FAILED + 1))
                MODEL_FAILED_NAMES="${MODEL_FAILED_NAMES:+$MODEL_FAILED_NAMES, }$model"
            fi
        fi
    done

    if [[ "$MODEL_FAILED" -eq 0 ]]; then
        log_ok "Ollama models: $MODEL_PRESENT already present, $MODEL_INSTALLED installed"
    else
        log_error "Ollama models: $MODEL_PRESENT already present, $MODEL_INSTALLED installed, $MODEL_FAILED failed ($MODEL_FAILED_NAMES)"
    fi
else
    log_error "Ollama model installation skipped because the service is unavailable"
fi

run_step "brew cleanup" brew cleanup

echo
echo "── 🕰  Automation ────────────────────────────────"

run_step "Write maintenance LaunchAgent" write_auto_launch_agent

if load_auto_launch_agent; then
    log_ok "Auto-maintenance scheduled for Saturday $(printf '%02d:%02d' "$AUTO_HOUR" "$AUTO_MINUTE")"
else
    log_error "Failed to load LaunchAgent"
fi

# ── Summary ──────────────────────────

summary_print

echo
echo "── 📁 Installation paths ─────────────────────────"
log_ok "Scripts: $SCRIPT_DIR"
log_ok "Command: $MM_PATH"

if ! echo "$PATH" | tr ':' '\n' | grep -Fxq "$BIN_DIR"; then
    echo ""
    log_warn "Make sure ~/.local/bin is in your PATH (for example in ~/.zshrc or ~/.bash_profile):"
    # shellcheck disable=SC2016
    echo '         export PATH="$HOME/.local/bin:$PATH"'
fi

exit "$STEP_FAILED"
