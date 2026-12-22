#!/bin/bash
# =========================================================
# mm_common.sh
# Shared configuration, paths and helper functions
#
# Do not run directly — sourced by the other scripts.
#
# Setup model:
#   Source/runtime:  ~/Repositories/dev/mac-workstation  (git repo)
#   CLI entrypoint:  ~/.local/bin/mm
#
# GitHub is the canonical source. iCloud Drive is used only for encrypted
# backups.
# =========================================================

# ── Config ──────────────────────────────────────────────
# SCRIPTS_DIR points to the scripts directory inside the repo; REPO_ROOT is
# derived from it so there is a single source of truth for the repo location.
# All other scripts source this file and inherit these.

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPTS_DIR")"
LOG_DIR="$HOME/Library/Logs/mac_manager"
SCRIPT_STATUS_DIR="$LOG_DIR/status"
CONFIGS_DIR="$REPO_ROOT/configs"
BREWFILE="$REPO_ROOT/Brewfile"
LOCAL_GIT_HOOKS_DIR="$HOME/.config/git/hooks"
LOCAL_GIT_EXCLUDES="$HOME/.config/git/ignore.local"
LOCAL_GIT_IDENTITY_PREFIX="$HOME/.config/git/identity"
GIT_PROFILE_CONF="$HOME/.config/git/git-profile.conf"
WORKSPACE_ROOT="$HOME/Repositories"
WORKSPACE_SCOPES=(dev dossiers projects)
BIN_DIR="$HOME/.local/bin"
MM_PATH="$BIN_DIR/mm"
ICLOUD_DRIVE_ROOT="$HOME/Library/Mobile Documents/com~apple~CloudDocs"
ICLOUD_DOWNLOADS_DIR="$ICLOUD_DRIVE_ROOT/Downloads"
ICLOUD_DOWNLOADS_LINK="$HOME/Downloads/iCloud Downloads"

# Interactive shells usually learn this through brew shellenv. launchd does
# not read shell profiles, so make the standard Homebrew locations available
# to every Mac Manager script as soon as this shared file is sourced.
# ensure_brew reuses this after a fresh Homebrew install.
load_brew_env() {
    local brew_bin
    for brew_bin in /opt/homebrew/bin/brew /usr/local/bin/brew; do
        if [[ -x "$brew_bin" ]]; then
            eval "$("$brew_bin" shellenv)"
            return 0
        fi
    done
    return 1
}
load_brew_env || true

LAUNCH_AGENT_LABEL="local.mac-manager.auto-maintenance"
LAUNCH_AGENT_PATH="$HOME/Library/LaunchAgents/${LAUNCH_AGENT_LABEL}.plist"
LEGACY_LAUNCH_AGENT_LABEL="local.mac.auto-maintenance"
LEGACY_LAUNCH_AGENT_PATH="$HOME/Library/LaunchAgents/${LEGACY_LAUNCH_AGENT_LABEL}.plist"
OLLAMA_SERVICE_LABEL="local.mac-manager.ollama"
OLLAMA_SERVICE_PATH="$HOME/Library/LaunchAgents/${OLLAMA_SERVICE_LABEL}.plist"
OLLAMA_HOMEBREW_SERVICE_LABEL="homebrew.mxcl.ollama"
OLLAMA_HOMEBREW_SERVICE_PATH="$HOME/Library/LaunchAgents/${OLLAMA_HOMEBREW_SERVICE_LABEL}.plist"
# Loopback only: the API has no authentication, so nothing beyond this Mac
# may reach it.
OLLAMA_HOST="127.0.0.1:11434"
OLLAMA_LOCAL_API="http://127.0.0.1:11434"
OLLAMA_PULL_MAX_ATTEMPTS=4
OLLAMA_PULL_RETRY_DELAY=10
LOG_RETENTION_DAYS=60
OLLAMA_LOG_MAX_BYTES=$((50 * 1024 * 1024))

OLLAMA_MODELS=(
  qwen3.6:27b
  devstral:24b
  qwen3-coder:30b
  gemma3:27b
  qwen2.5-coder:14b
)

# launchd: 0=Sunday ... 6=Saturday
AUTO_WEEKDAY=6
AUTO_HOUR=2
AUTO_MINUTE=0

# The managed app and CLI tool list lives in the repo-root Brewfile
# ($BREWFILE) and is installed by mm_install.sh via 'brew bundle'.

# ── Logging ─────────────────────────────────────────────

STEP_OK=0
STEP_WARN=0
STEP_FAILED=0
STEP_ERRORS=0
SUMMARY=()

log_ok() {
    echo "   ✅ $*"
    SUMMARY+=("✅ $*")
    (( STEP_OK++ )) || true
}

log_warn() {
    echo "   ⚠️  $*"
    SUMMARY+=("⚠️  $*")
    (( STEP_WARN++ )) || true
}

log_info() {
    echo "   ℹ️  $*"
}

log_error() {
    echo "   ❌ $*"
    SUMMARY+=("❌ $*")
    STEP_ERRORS=$((STEP_ERRORS + 1))
    STEP_FAILED=1
}

# Git stores boolean configuration as text. Query through --type=bool so an
# explicit "false" is never mistaken for an enabled setting.
git_commit_signing_enabled() {
    [[ "$(git config --global --type=bool --get commit.gpgsign 2>/dev/null)" == "true" ]]
}

record_script_result() {
    local script_name="$1"
    local exit_code="$2"
    local log_file="${3:-}"
    local status="success"
    local status_file="$SCRIPT_STATUS_DIR/$script_name.status"
    local tmp_file="$status_file.tmp"

    if [[ "$exit_code" -ne 0 ]]; then
        status="failed"
    fi

    mkdir -p "$SCRIPT_STATUS_DIR" 2>/dev/null || return 0
    if ! {
        echo "script=$script_name"
        echo "status=$status"
        echo "exit_code=$exit_code"
        echo "finished_at=$(date '+%Y-%m-%d %H:%M:%S %z')"
        echo "log_file=$log_file"
    } > "$tmp_file" 2>/dev/null; then
        return 0
    fi
    mv "$tmp_file" "$status_file" 2>/dev/null || true
}

# Runs a command and logs the result based on its exit code.
# Usage: run_step "description" command [args...]
run_step() {
    local msg="$1"; shift
    if "$@"; then
        log_ok "$msg"
    else
        log_error "$msg failed"
    fi
}

summary_print() {
    echo ""
    echo "── 📊 Summary ───────────────────────────────────"
    if [[ "${#SUMMARY[@]}" -eq 0 ]]; then
        echo "   (no steps recorded)"
    else
        printf '%s\n' "${SUMMARY[@]}"
    fi
    echo ""
    echo "   Result: $STEP_OK OK / $STEP_WARN warning(s) / $STEP_ERRORS failed"
}

notify_user() {
    local title="$1"
    local message="$2"
    /usr/bin/osascript \
        -e "display notification \"${message//\"/\\\"}\" with title \"${title//\"/\\\"}\""
}

# Counts the lines that softwareupdate marks as available updates ('* Label').
# grep -c prints 0 (and exits 1) when nothing matches; || true absorbs that.
count_macos_updates() {
    grep -cE '^[[:space:]]*\*' <<< "${1:-}" || true
}

# ── Keychain helpers ────────────────────────────────────
# Usage after sourcing this file:
#   keychain_get "ANTHROPIC_API_KEY"
#   keychain_set "ANTHROPIC_API_KEY"
#
# In ~/.zshrc, load a key without storing it as plain text:
#   export ANTHROPIC_API_KEY="$(security find-generic-password -a "$USER" -s ANTHROPIC_API_KEY -w 2>/dev/null)"

keychain_get() {
    security find-generic-password -a "$USER" -s "$1" -w 2>/dev/null
}

keychain_set() {
    local service="${1:-}"
    local secret=""

    if [[ "$#" -ne 1 || -z "$service" ]]; then
        echo "Usage: keychain_set SERVICE_NAME" >&2
        return 2
    fi

    printf "Secret for %s: " "$service" >&2
    IFS= read -r -s secret
    printf "\n" >&2

    # -U updates an existing entry if present
    security add-generic-password -U -a "$USER" -s "$service" -w "$secret"
}

# ── Git global configuration ────────────────────────────
# Installs configs/git-ignore-global as ~/.config/git/ignore and sets
# core.excludesFile so all repos on this machine inherit the exclude rules.
# Additional ignore rules and managed hooks are stored in this repository and
# installed into ~/.config/git.

install_managed_git_config() {
    local excludes_src="$CONFIGS_DIR/ignore.local"
    local hooks_src="$CONFIGS_DIR/hooks"
    local hooks_dst="$LOCAL_GIT_HOOKS_DIR"

    [[ -f "$excludes_src" ]] || return 1
    [[ -d "$hooks_src" ]] || return 1

    mkdir -p "$(dirname "$LOCAL_GIT_EXCLUDES")" "$hooks_dst" || return 1
    cp "$excludes_src" "$LOCAL_GIT_EXCLUDES" || return 1

    while IFS= read -r hook_file; do
        cp "$hook_file" "$hooks_dst/$(basename "$hook_file")" || return 1
        chmod u+x "$hooks_dst/$(basename "$hook_file")" || return 1
    done < <(find "$hooks_src" -maxdepth 1 -type f -print)
}

# Installs the per-forge identity files and the conditional includes that pick
# between them, from $GIT_PROFILE_CONF. Identity is deliberately never set
# globally: it follows the remote, and setup_git_global's user.useConfigOnly
# makes git fail loudly when a repo's remote matches no rule instead of
# committing under an address guessed from the hostname.
# Policy: ~/Repositories/GIT.md
#
# The name, email and forge URLs are personal data and internal network
# topology, so they live in that one machine-local file — kept in the encrypted
# vault by mm backup, never in this public repository. This repo
# holds the mechanism; the vault holds the values.
#
# The file is in git-config format, so git itself parses it and no hand-written
# parser is needed:
#
#   [user]                        <- default identity for every forge
#       name  = ...
#       email = ...
#   [forge "github"]
#       url   = https://github.com/**
#       url   = git@github.com:**
#       email = ...               <- optional, overrides [user] for this forge
#
# Re-running first removes exactly the includeIf values and identity files it
# wrote before, then writes them again; nothing else in ~/.gitconfig is touched.

git_profile_get() {
    git config --file "$GIT_PROFILE_CONF" --get "$1" 2>/dev/null
}

# Prints user.<name|email> for a forge, falling back to the profile's [user].
git_profile_identity() {
    local value
    value="$(git_profile_get "forge.$1.$2")"
    printf '%s\n' "${value:-$(git_profile_get "user.$2")}"
}

# Prints every forge section in the profile, from any of its keys, so a forge
# that lost its url is caught by validation instead of silently dropped.
git_profile_forges() {
    git config --file "$GIT_PROFILE_CONF" --name-only --get-regexp '^forge\.' 2>/dev/null \
        | sed -e 's/^forge\.//' -e 's/\.[^.]*$//' | sort -u
}

install_managed_git_identity() {
    local forge forges url managed_rules key value

    # A fresh Mac has no profile yet: 'mm restore' needs rsync, gpg and the mm
    # command, so the installer necessarily runs before any profile can exist.
    # Defer instead of failing — failing here would deadlock the bootstrap — and
    # never invent an identity: not from the .example file, and never a global
    # name or email. The safety keys in setup_git_global already guarantee that a
    # machine in this state refuses to commit rather than guessing an address.
    if [[ ! -f "$GIT_PROFILE_CONF" ]]; then
        log_warn "Git identity deferred: restore git-profile.conf with 'mm restore --git-profile --apply'"
        log_info "Until then git refuses every commit — fail-closed by design, see ~/Repositories/GIT.md"
        return 0
    fi

    chmod 600 "$GIT_PROFILE_CONF" 2>/dev/null || true

    # Validate before changing anything: an unreadable, empty or incomplete
    # profile is a broken restore, not an instruction to drop every forge, and
    # must leave the working configuration intact.
    if ! git config --file "$GIT_PROFILE_CONF" --list >/dev/null 2>&1; then
        echo "Git profile cannot be read: $GIT_PROFILE_CONF" >&2
        return 1
    fi
    forges="$(git_profile_forges)"
    if [[ -z "$forges" ]]; then
        echo "Git profile declares no forge: $GIT_PROFILE_CONF" >&2
        return 1
    fi
    while IFS= read -r forge; do
        if [[ -z "$(git config --file "$GIT_PROFILE_CONF" --get-all "forge.$forge.url" | grep .)" \
            || -z "$(git_profile_identity "$forge" name)" \
            || -z "$(git_profile_identity "$forge" email)" ]]; then
            echo "Git profile has no url or identity for forge '$forge'" >&2
            return 1
        fi
    done <<< "$forges"

    # Remove exactly what this function wrote before, so a forge or URL dropped
    # from the profile stops routing. Other values, even under the same
    # includeIf condition, are not ours and stay.
    managed_rules="$(git config --global --get-regexp '^includeif\..*\.path$' 2>/dev/null)"
    # The ~ is literal: git stores the value exactly as written below.
    # shellcheck disable=SC2088
    while read -r key value; do
        [[ "$value" == "~/.config/git/identity-"* ]] || continue
        git config --global --fixed-value --unset-all "$key" "$value" || return 1
        rm -f "${LOCAL_GIT_IDENTITY_PREFIX}-${value#"~/.config/git/identity-"}" || return 1
    done <<< "$managed_rules"

    while IFS= read -r forge; do
        [[ -n "$forge" ]] || continue
        printf '[user]\n    name = %s\n    email = %s\n' \
            "$(git_profile_identity "$forge" name)" "$(git_profile_identity "$forge" email)" \
            > "${LOCAL_GIT_IDENTITY_PREFIX}-$forge" || return 1
        chmod 600 "${LOCAL_GIT_IDENTITY_PREFIX}-$forge" || return 1

        # --add: the condition may also carry values that are not ours.
        while IFS= read -r url; do
            [[ -n "$url" ]] || continue
            git config --global --add "includeIf.hasconfig:remote.*.url:${url}.path" \
                "~/.config/git/identity-$forge" || return 1
        done < <(git config --file "$GIT_PROFILE_CONF" --get-all "forge.$forge.url" 2>/dev/null)
    done <<< "$forges"
}

# Verifies that a written backup still matches its source. Files use SHA-256;
# directories compare paths, symlinks and per-file checksums while ignoring
# directory metadata and Finder's .DS_Store noise. Extra arguments are rsync
# filters shared with the copy step.
verify_backup() {
    local source="$1" backup="$2" differences source_hash backup_hash
    shift 2

    if [[ -f "$source" && -f "$backup" ]]; then
        source_hash="$(shasum -a 256 "$source" | awk '{print $1}')" || return 1
        backup_hash="$(shasum -a 256 "$backup" | awk '{print $1}')" || return 1
        [[ "$source_hash" == "$backup_hash" ]]
        return
    fi

    [[ -d "$source" && -d "$backup" ]] || return 1
    if ! differences="$(rsync -rcln --delete --itemize-changes --exclude '.DS_Store' \
        "$@" "$source/" "$backup/" 2>&1)"; then
        printf '%s\n' "$differences" >&2
        return 1
    fi
    if [[ -n "$differences" ]]; then
        printf '%s\n' "$differences" >&2
        return 1
    fi
}

# Prints one tab-separated "<repo-path> <identity-or-error> <config-origin>"
# line per repository under the managed workspace scopes. The origin is included
# so a caller can tell a compliant identity from one that merely resolves: a
# per-repo override also produces a perfectly valid-looking identity.
#
# Deliberately without a depth limit: several repos are plain clones nested
# inside another repo's working tree, which both -maxdepth and
# 'git submodule foreach' would miss.
git_workspace_identities() {
    local scope repo git_dir
    local -a roots=()

    for scope in "${WORKSPACE_SCOPES[@]}"; do
        [[ -d "$WORKSPACE_ROOT/$scope" ]] && roots+=("$WORKSPACE_ROOT/$scope")
    done
    [[ "${#roots[@]}" -gt 0 ]] || return 0

    while IFS= read -r git_dir; do
        repo="$(dirname "$git_dir")"
        printf '%s\t%s\t%s\n' "${repo#"$WORKSPACE_ROOT"/}" \
            "$(git -C "$repo" var GIT_AUTHOR_IDENT 2>&1 | head -n 1)" \
            "$(git -C "$repo" config --show-origin --get user.email 2>/dev/null \
                | sed -e 's/^file://' -e 's/	.*$//')"
    done < <(find "${roots[@]}" -name .git -print 2>/dev/null | sort)
}

setup_git_global() {
    local git_config_dir="$HOME/.config/git"
    local src="$CONFIGS_DIR/git-ignore-global"
    local dst="$git_config_dir/ignore"

    if [[ ! -f "$src" ]]; then
        echo "configs/git-ignore-global not found" >&2
        return 1
    fi

    mkdir -p "$git_config_dir"
    install_managed_git_config || return 1

    cp "$src" "$dst" || return 1
    if [[ -f "$LOCAL_GIT_EXCLUDES" ]]; then
        {
            echo ""
            echo "# Local-only additions"
            cat "$LOCAL_GIT_EXCLUDES"
        } >> "$dst" || return 1
    fi
    git config --global core.excludesFile "$dst" || return 1

    mkdir -p "$LOCAL_GIT_HOOKS_DIR" || return 1
    git config --global core.hooksPath "$LOCAL_GIT_HOOKS_DIR" || return 1

    # Installed unconditionally, because the safety property must hold from the
    # first minute of a fresh machine: with useConfigOnly and no matching
    # identity rule, git refuses to commit instead of inventing an address from
    # the hostname. Only the identity itself depends on a restored profile.
    git config --global user.useConfigOnly true || return 1
    git config --global credential.helper osxkeychain || return 1

    install_managed_git_identity || return 1
}

# ── Homebrew ────────────────────────────────────────────

# Lists Brewfile entries that are not installed at all, as "formula NAME" or
# "cask NAME". Deliberately not 'brew bundle check': that reports outdated
# packages as needing action too, while 'mm install' runs --no-upgrade and
# only ever installs what is missing. Upgrades belong to mm maintain/auto.
list_missing_brewfile_packages() {
    [[ -f "$BREWFILE" ]] || return 0

    local installed_formulae installed_casks kind name
    installed_formulae="$(brew list --formula 2>/dev/null)"
    installed_casks="$(brew list --cask 2>/dev/null)"

    while read -r kind name; do
        # brew list prints short names, so drop any tap prefix first.
        name="${name##*/}"
        case "$kind" in
            brew) grep -Fxq "$name" <<< "$installed_formulae" || echo "formula $name" ;;
            cask) grep -Fxq "$name" <<< "$installed_casks" || echo "cask $name" ;;
        esac
    done < <(sed -nE 's/^[[:space:]]*(brew|cask)[[:space:]]+"([^"]+)".*/\1 \2/p' "$BREWFILE")
}

# Lists installed formulas/casks that are not declared in the Brewfile
# (dry-run of 'brew bundle cleanup'). Empty output means nothing unmanaged.
# Only the package sections are kept: the dry-run also prints cache-cleanup
# lines and a --force hint, which are not drift.
list_unmanaged_packages() {
    [[ -f "$BREWFILE" ]] || return 0
    brew bundle cleanup --file "$BREWFILE" 2>/dev/null \
        | awk '/^Would uninstall (formulae|casks):/ { grab=1; print; next }
               /^(Would|Run) / { grab=0 }
               grab && NF' || true
}

# Lists apps in /Applications that no installed Homebrew cask accounts for,
# labelled "(App Store)" or "(manual install)". Matching is best-effort:
# app bundles in the Caskroom, .app names in cask metadata, and normalized
# cask tokens (malwarebytes ↔ Malwarebytes.app). Empty output means every
# app is explained.
list_unmanaged_apps() {
    local caskroom known tokens app name norm
    caskroom="$(brew --prefix 2>/dev/null)/Caskroom"
    [[ -d "$caskroom" ]] || return 0

    known="$( { find "$caskroom" -maxdepth 3 -name '*.app' 2>/dev/null;
        grep -rhoE '"[^"]*\.app"' "$caskroom"/*/.metadata 2>/dev/null | tr -d '"'; } \
        | sed 's|.*/||' | sort -u)"
    tokens="$(brew list --cask 2>/dev/null | tr '[:upper:]' '[:lower:]' | sed 's/-app$//' | tr -d -- '-')"

    for app in /Applications/*.app; do
        [[ -e "$app" ]] || continue
        name="$(basename "$app")"
        [[ "$name" == "Safari.app" ]] && continue
        grep -Fxq "$name" <<< "$known" && continue
        norm="$(printf '%s' "${name%.app}" | tr '[:upper:]' '[:lower:]' | tr -d ' .-')"
        grep -Fxq "$norm" <<< "$tokens" && continue
        if [[ -d "$app/Contents/_MASReceipt" ]]; then
            echo "$name (App Store)"
        else
            echo "$name (manual install)"
        fi
    done
}

ensure_brew() {
    if ! command -v brew &>/dev/null; then
        echo "Installing Homebrew..."
        /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)" \
            || return 1
        # Homebrew's installer updates future login shells, but it cannot
        # update this already-running process.
        load_brew_env || return 1
    fi
    command -v brew &>/dev/null
}

# ~/Downloads stays local for AirDrop and browsers; this only adds a shortcut
# into iCloud Drive. Skipped until iCloud Drive exists, so the CloudDocs root is
# never fabricated, and an existing entry is never replaced.
setup_icloud_downloads_link() {
    local downloads_dir

    if [[ ! -d "$ICLOUD_DRIVE_ROOT" ]]; then
        log_info "iCloud Drive not set up yet; Downloads shortcut skipped"
        return 0
    fi
    downloads_dir="$(dirname "$ICLOUD_DOWNLOADS_LINK")"
    if [[ ! -d "$downloads_dir" ]]; then
        log_warn "Local Downloads folder missing; shortcut skipped"
        return 0
    fi
    [[ -e "$ICLOUD_DOWNLOADS_LINK" || -L "$ICLOUD_DOWNLOADS_LINK" ]] && return 0

    if mkdir -p "$ICLOUD_DOWNLOADS_DIR" && ln -s "$ICLOUD_DOWNLOADS_DIR" "$ICLOUD_DOWNLOADS_LINK"; then
        log_ok "iCloud Downloads shortcut created"
    else
        log_warn "Could not create iCloud Downloads shortcut"
    fi
}

# ── Encrypted vault (iCloud sparsebundle) ───────────────
# Used by mm_backup.sh and mm_restore.sh:
#   ensure_vault    → create the sparsebundle on first use (backup only;
#                     restore refuses to run without an existing vault)
#   vault_mount     → sets VAULT_MOUNT_POINT; VAULT_MOUNTED_BY_SCRIPT=1 when
#                     this process attached it
#   vault_eject     → call from the EXIT trap; only ejects what we mounted

VAULT_PATH="$ICLOUD_DRIVE_ROOT/Secure Vault/Secrets.sparsebundle"
VAULT_NAME="Secrets"
VAULT_SIZE="2g"
VAULT_MOUNT_POINT=""
VAULT_MOUNTED_BY_SCRIPT=0

ensure_vault() {
    if [[ ! -d "$ICLOUD_DRIVE_ROOT" ]]; then
        echo "❌ iCloud Drive is not available at: $ICLOUD_DRIVE_ROOT"
        echo "   Sign in to iCloud Drive and let it initialise before running a backup."
        return 1
    fi

    mkdir -p "$(dirname "$VAULT_PATH")" || return 1
    if [[ ! -e "$VAULT_PATH" ]]; then
        echo "Creating encrypted sparsebundle..."
        echo "Choose a strong password and store it in your password manager."
        echo
        diskutil image create blank \
            --encrypt \
            --size "$VAULT_SIZE" \
            --volumeName "$VAULT_NAME" \
            --fs APFS \
            "$VAULT_PATH" || return 1
        echo
    fi
}

vault_mount() {
    local attach_out=""

    echo "Mounting vault..."
    attach_out="$(diskutil image attach --mountOptions nobrowse "$VAULT_PATH")" || return 1

    # Take the mount point from the attach output instead of assuming
    # /Volumes/$VAULT_NAME: macOS mounts at "$VAULT_NAME 1" on a name clash.
    VAULT_MOUNT_POINT="$(sed -n 's|.*\(/Volumes/.*\)$|\1|p' <<< "$attach_out" | tail -n 1)"
    if [[ -z "$VAULT_MOUNT_POINT" || ! -d "$VAULT_MOUNT_POINT" ]]; then
        VAULT_MOUNT_POINT=""
        return 1
    fi
    VAULT_MOUNTED_BY_SCRIPT=1
}

# EXIT-trap helper: preserve the run result unless ejecting fails.
finish_vault_run() {
    local script="$1" status="$2"
    vault_eject || status=1
    record_script_result "$script" "$status"
    exit "$status"
}

vault_eject() {
    if [[ "$VAULT_MOUNTED_BY_SCRIPT" -eq 1 && -n "$VAULT_MOUNT_POINT" && -d "$VAULT_MOUNT_POINT" ]]; then
        if ! diskutil eject "$VAULT_MOUNT_POINT"; then
            echo "❌ Could not eject vault: $VAULT_MOUNT_POINT — close files and eject it manually" >&2
            return 1
        fi
        VAULT_MOUNTED_BY_SCRIPT=0
    fi
    return 0
}

# ── LaunchAgent ─────────────────────────────────────────

write_auto_launch_agent() {
    mkdir -p "$(dirname "$LAUNCH_AGENT_PATH")"

    cat > "$LAUNCH_AGENT_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LAUNCH_AGENT_LABEL</string>

    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>$SCRIPTS_DIR/mm_auto.sh</string>
    </array>

    <key>StartCalendarInterval</key>
    <dict>
        <key>Weekday</key>
        <integer>$AUTO_WEEKDAY</integer>
        <key>Hour</key>
        <integer>$AUTO_HOUR</integer>
        <key>Minute</key>
        <integer>$AUTO_MINUTE</integer>
    </dict>

    <key>StandardOutPath</key>
    <string>$LOG_DIR/launchd_auto.out</string>
    <key>StandardErrorPath</key>
    <string>$LOG_DIR/launchd_auto.err</string>
</dict>
</plist>
EOF
}

load_auto_launch_agent() {
    /bin/launchctl bootout "gui/$(id -u)/$LAUNCH_AGENT_LABEL" >/dev/null 2>&1 || true
    /bin/launchctl bootout "gui/$(id -u)/$LEGACY_LAUNCH_AGENT_LABEL" >/dev/null 2>&1 || true
    rm -f "$LEGACY_LAUNCH_AGENT_PATH" 2>/dev/null || true

    /bin/launchctl bootstrap "gui/$(id -u)" "$LAUNCH_AGENT_PATH" || return 1

    if /bin/launchctl print "gui/$(id -u)/$LAUNCH_AGENT_LABEL" >/dev/null 2>&1; then
        return 0
    else
        return 1
    fi
}

# ── Ollama LaunchAgent ──────────────────────────────────

write_ollama_launch_agent() {
    local ollama_bin=""
    local destination="${1:-$OLLAMA_SERVICE_PATH}"

    command -v brew >/dev/null 2>&1 || return 1
    command -v ollama >/dev/null 2>&1 || return 1
    ollama_bin="$(brew --prefix 2>/dev/null)/opt/ollama/bin/ollama"
    [[ -x "$ollama_bin" ]] || return 1

    mkdir -p "$(dirname "$destination")"
    cat > "$destination" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$OLLAMA_SERVICE_LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$ollama_bin</string>
        <string>serve</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>OLLAMA_HOST</key>
        <string>$OLLAMA_HOST</string>
        <key>OLLAMA_FLASH_ATTENTION</key>
        <string>1</string>
        <key>OLLAMA_KV_CACHE_TYPE</key>
        <string>q8_0</string>
        <key>OLLAMA_MAX_LOADED_MODELS</key>
        <string>1</string>
        <key>OLLAMA_NUM_PARALLEL</key>
        <string>1</string>
    </dict>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ThrottleInterval</key>
    <integer>10</integer>
    <key>StandardOutPath</key>
    <string>$LOG_DIR/ollama.out</string>
    <key>StandardErrorPath</key>
    <string>$LOG_DIR/ollama.err</string>
</dict>
</plist>
EOF

    plutil -lint "$destination" >/dev/null
}

disable_ollama_homebrew_service() {
    if /bin/launchctl print "gui/$(id -u)/$OLLAMA_HOMEBREW_SERVICE_LABEL" >/dev/null 2>&1 \
        || [[ -e "$OLLAMA_HOMEBREW_SERVICE_PATH" ]]; then
        brew services stop ollama >/dev/null 2>&1 || true
        /bin/launchctl bootout "gui/$(id -u)/$OLLAMA_HOMEBREW_SERVICE_LABEL" >/dev/null 2>&1 || true
        rm -f "$OLLAMA_HOMEBREW_SERVICE_PATH" 2>/dev/null || true
    fi
}

load_ollama_launch_agent() {
    # Homebrew supplies the binary; Mac Manager exclusively owns the service.
    mkdir -p "$LOG_DIR"
    disable_ollama_homebrew_service

    /bin/launchctl bootout "gui/$(id -u)/$OLLAMA_SERVICE_LABEL" >/dev/null 2>&1 || true
    /bin/launchctl enable "gui/$(id -u)/$OLLAMA_SERVICE_LABEL" || return 1
    /bin/launchctl bootstrap "gui/$(id -u)" "$OLLAMA_SERVICE_PATH" || return 1
    /bin/launchctl print "gui/$(id -u)/$OLLAMA_SERVICE_LABEL" >/dev/null 2>&1
}

configure_ollama_service() {
    local candidate=""

    candidate="$(mktemp "${TMPDIR:-/tmp}/mm-ollama-plist.XXXXXX")" || return 1
    if ! write_ollama_launch_agent "$candidate"; then
        rm -f "$candidate"
        return 1
    fi

    disable_ollama_homebrew_service

    if [[ -f "$OLLAMA_SERVICE_PATH" ]] \
        && cmp -s "$candidate" "$OLLAMA_SERVICE_PATH" \
        && /bin/launchctl print "gui/$(id -u)/$OLLAMA_SERVICE_LABEL" >/dev/null 2>&1; then
        rm -f "$candidate"
        return 0
    fi

    # write_ollama_launch_agent only created the temp file's directory, so make
    # sure ~/Library/LaunchAgents exists before copying into it.
    if ! mkdir -p "$(dirname "$OLLAMA_SERVICE_PATH")" \
        || ! cp "$candidate" "$OLLAMA_SERVICE_PATH"; then
        rm -f "$candidate"
        return 1
    fi
    rm -f "$candidate"
    load_ollama_launch_agent
}

restart_ollama_service() {
    /bin/launchctl kickstart -k "gui/$(id -u)/$OLLAMA_SERVICE_LABEL"
}

ollama_cli_version() {
    local version_output=""
    local client_version=""

    version_output="$(ollama --version 2>&1 || true)"
    client_version="$(sed -nE 's/.*client version is ([^[:space:]]+).*/\1/p' <<< "$version_output" | tail -n 1)"
    if [[ -n "$client_version" ]]; then
        printf '%s\n' "$client_version"
    else
        sed -nE 's/.*ollama version is ([^[:space:]]+).*/\1/p' <<< "$version_output" | tail -n 1
    fi
}

ollama_server_version() {
    curl -fsS "$OLLAMA_LOCAL_API/api/version" 2>/dev/null \
        | sed -nE 's/.*"version":"([^"]+)".*/\1/p'
}

wait_for_ollama() {
    local attempt=0

    while [[ "$attempt" -lt 30 ]]; do
        if curl -fsS "$OLLAMA_LOCAL_API/api/version" >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
        attempt=$((attempt + 1))
    done
    return 1
}

pull_ollama_model_with_retry() {
    local model="$1"
    local attempt=1
    local delay="$OLLAMA_PULL_RETRY_DELAY"

    while [[ "$attempt" -le "$OLLAMA_PULL_MAX_ATTEMPTS" ]]; do
        echo "   Pulling model: $model (attempt $attempt/$OLLAMA_PULL_MAX_ATTEMPTS)"

        # Ollama resumes partial blobs and verifies their SHA-256 digests before
        # it writes the model manifest. A successful 'show' then confirms that
        # the installed manifest is readable by the local server.
        if ollama pull "$model" && ollama show "$model" >/dev/null 2>&1; then
            echo "   ✅ $model downloaded and SHA-256 verified by Ollama"
            return 0
        fi

        if [[ "$attempt" -lt "$OLLAMA_PULL_MAX_ATTEMPTS" ]]; then
            echo "   ⚠️  $model pull failed; retrying in ${delay}s (partial download is retained)"
            sleep "$delay"
            delay=$((delay * 2))
        fi
        attempt=$((attempt + 1))
    done

    echo "   ❌ $model failed after $OLLAMA_PULL_MAX_ATTEMPTS attempts"
    return 1
}
