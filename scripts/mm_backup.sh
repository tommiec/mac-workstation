#!/bin/bash
# =========================================================
# mm_backup.sh
# Back up SSH, GPG and the git profile into the encrypted iCloud vault.
#
# Usage:
#   mm backup                         # every section
#   mm backup --ssh                   # SSH only
#   mm backup --gpg                   # GPG only
#   mm backup --git-profile           # git profile only
#
# The vault is created on first use and mounted once. Every section is
# verified by checksum after writing; a failing section does not stop the
# others, but fails the run. Counterpart: mm_restore.sh.
# =========================================================

set -o pipefail
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/mm_common.sh"

GPG_ARCHIVES_KEPT=10
SSH_FILTERS=(--exclude 'agent/' --exclude '*.sock' --exclude 'control-*' --exclude '.DS_Store')
GPG_FILTERS=(--exclude 'S.*' --exclude '*.lock')

DO_SSH=0
DO_GPG=0
DO_GIT_PROFILE=0
# GPG export and unpublished archive of the running backup. Both live inside
# the mounted vault, so even a hard kill leaves nothing unencrypted behind; the
# EXIT trap removes them after Ctrl-C or kill.
GPG_TMP=""
GPG_PARTIAL=""

usage() {
    cat <<'EOF'
Usage: mm backup [--ssh] [--gpg] [--git-profile]

  (no flags)     Back up SSH, GPG and the git profile in one vault session.
  --ssh          Back up SSH material only.
  --gpg          Back up GPG material only.
  --git-profile  Back up the git commit identity only.
  -h, --help     Show this help.
EOF
}

parse_backup_options() {
    DO_SSH=0
    DO_GPG=0
    DO_GIT_PROFILE=0

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --ssh) DO_SSH=1 ;;
            --gpg) DO_GPG=1 ;;
            --git-profile) DO_GIT_PROFILE=1 ;;
            -h|--help) usage; return 2 ;;
            *) echo "Unknown option: $1"; echo; usage; return 1 ;;
        esac
        shift
    done

    if [[ "$DO_SSH" -eq 0 && "$DO_GPG" -eq 0 && "$DO_GIT_PROFILE" -eq 0 ]]; then
        DO_SSH=1
        DO_GPG=1
        DO_GIT_PROFILE=1
    fi
}

# Usage: write_manifest <dir> [key=value ...]
write_manifest() {
    local dir="$1"
    shift
    {
        echo "created_at=$(date '+%Y-%m-%d %H:%M:%S %z')"
        echo "vault=$VAULT_PATH"
        printf '%s\n' "$@"
    } > "$dir/manifest.txt"
}

count_files() {
    find "$1" -type f 2>/dev/null | wc -l | tr -d ' '
}

# Each section takes the mounted vault as $1 and owns one folder in it.

backup_ssh() {
    local src="$HOME/.ssh" dst="$1/ssh-backup"

    echo
    echo "── 🔐 SSH ────────────────────────────────────────"

    if [[ ! -d "$src" ]]; then
        log_error "SSH backup failed: $src not found"
        return 1
    fi

    # pem-archive/ is manual storage: created here, never synced or restored.
    mkdir -p "$dst" "$1/pem-archive" || return 1
    if ! rsync -a --delete "${SSH_FILTERS[@]}" "$src/" "$dst/.ssh/"; then
        log_error "SSH backup failed while copying"
        return 1
    fi
    if ! chmod 700 "$dst/.ssh" || ! verify_backup "$src" "$dst/.ssh" "${SSH_FILTERS[@]}"; then
        log_error "SSH backup verification failed"
        return 1
    fi
    if ! write_manifest "$dst" "source=$src" "excluded=agent/, *.sock, control-*, .DS_Store"; then
        log_error "SSH backup failed while writing the manifest"
        return 1
    fi
    log_ok "SSH backed up and verified ($(count_files "$dst/.ssh") files)"
}

backup_gpg() {
    local src="${GNUPGHOME:-$HOME/.gnupg}" status=0

    echo
    echo "── 🔏 GPG ────────────────────────────────────────"

    if [[ ! -d "$src" ]]; then
        log_error "GPG backup failed: $src not found"
        return 1
    fi
    if ! command -v gpg >/dev/null 2>&1; then
        log_error "GPG backup failed: gpg not installed"
        return 1
    fi

    # Leftovers of a run that was killed hard; they never left the vault.
    rm -rf "$1"/.gpg-tmp.* "$1"/gpg-backup/archives/.partial.* || return 1
    GPG_TMP="$(mktemp -d "$1/.gpg-tmp.XXXXXX")" || return 1
    chmod 700 "$GPG_TMP"
    write_gpg_backup "$src" "$GPG_TMP" "$1/gpg-backup" || status=1
    if ! rm -rf "$GPG_TMP"; then
        log_error "Could not remove the temporary GPG export: $GPG_TMP"
        return 1
    fi
    GPG_TMP=""
    return "$status"
}

# Builds the snapshot in <tmp>, then writes it to <dst>/latest plus a
# timestamped archive. Three checks, each with its own purpose: the snapshot
# matches the source, latest matches the snapshot, and the archive extracts to
# the snapshot. The archive is written under a temporary name and only renamed
# once verified, so a failed run never counts as a restore point; only then are
# archives beyond GPG_ARCHIVES_KEPT pruned.
write_gpg_backup() {
    local src="$1" tmp="$2" dst="$3"
    local archive secret_count

    archive="$dst/archives/gpg-backup-$(date '+%Y-%m-%d_%H-%M-%S').tar.gz"
    mkdir -p "$tmp/portable" "$tmp/full-gnupg/.gnupg" "$dst/latest" "$dst/archives" || return 1

    # A running agent can hold keyring files open while they are copied.
    gpgconf --kill all >/dev/null 2>&1 || true

    if ! gpg --list-secret-keys --keyid-format LONG > "$tmp/portable/secret-keys-list.txt" \
        || ! gpg --export --armor > "$tmp/portable/public-keys.asc" \
        || ! gpg --export-ownertrust > "$tmp/portable/ownertrust.txt"; then
        log_error "GPG backup failed while exporting"
        return 1
    fi
    secret_count="$(grep -c '^sec ' "$tmp/portable/secret-keys-list.txt" || true)"
    if [[ "$secret_count" -gt 0 ]]; then
        if ! gpg --export-secret-keys --armor > "$tmp/portable/secret-keys.asc"; then
            log_error "GPG backup failed while exporting secret keys"
            return 1
        fi
    else
        : > "$tmp/portable/secret-keys.asc"
    fi

    if ! rsync -rltpgo --delete "${GPG_FILTERS[@]}" "$src/" "$tmp/full-gnupg/.gnupg/" \
        || ! verify_backup "$src" "$tmp/full-gnupg/.gnupg" "${GPG_FILTERS[@]}"; then
        log_error "GPG backup failed: snapshot does not match $src"
        return 1
    fi
    if ! write_manifest "$tmp" "source=$src" "secret_key_count=$secret_count" \
        "portable_exports=public-keys.asc, secret-keys.asc, ownertrust.txt, secret-keys-list.txt" \
        "full_copy=full-gnupg/.gnupg" "excluded=S.*, *.lock"; then
        log_error "GPG backup failed while writing the manifest"
        return 1
    fi

    if ! rsync -a --delete "$tmp/" "$dst/latest/" || ! verify_backup "$tmp" "$dst/latest"; then
        log_error "GPG backup failed: latest does not match the snapshot"
        return 1
    fi

    if [[ -e "$archive" ]]; then
        log_error "GPG backup failed: $archive already exists"
        return 1
    fi
    mkdir "$tmp/.verify" || return 1
    GPG_PARTIAL="$(mktemp "$dst/archives/.partial.XXXXXX")" || return 1
    if ! tar -czf "$GPG_PARTIAL" -C "$tmp" portable full-gnupg manifest.txt \
        || ! tar -xzf "$GPG_PARTIAL" -C "$tmp/.verify" \
        || ! verify_backup "$tmp" "$tmp/.verify" --exclude '.verify/' \
        || ! mv "$GPG_PARTIAL" "$archive"; then
        log_error "GPG backup failed: archive does not match the snapshot"
        return 1
    fi
    GPG_PARTIAL=""

    if ! find "$dst/archives" -maxdepth 1 -name 'gpg-backup-*.tar.gz' | sort -r \
        | tail -n "+$((GPG_ARCHIVES_KEPT + 1))" \
        | while IFS= read -r old; do rm -f "$old" || exit 1; done; then
        log_error "GPG backup written, but removing old archives failed"
        return 1
    fi

    log_ok "GPG backed up and verified ($secret_count secret key(s); last $GPG_ARCHIVES_KEPT archives kept)"
}

backup_git_profile() {
    local dst="$1/git-profile"

    echo
    echo "── 🪪  Git profile ────────────────────────────────"

    if [[ ! -f "$GIT_PROFILE_CONF" ]]; then
        log_error "Git profile backup failed: $GIT_PROFILE_CONF not found"
        return 1
    fi

    mkdir -p "$dst" || return 1
    if ! cp "$GIT_PROFILE_CONF" "$dst/git-profile.conf" \
        || ! chmod 600 "$dst/git-profile.conf" \
        || ! verify_backup "$GIT_PROFILE_CONF" "$dst/git-profile.conf"; then
        log_error "Git profile backup failed"
        return 1
    fi
    if ! write_manifest "$dst" "source=$GIT_PROFILE_CONF" "restore=mm restore --git-profile --apply" \
        "note=forge credentials live in the Keychain and are deliberately not backed up"; then
        log_error "Git profile backup failed while writing the manifest"
        return 1
    fi
    log_ok "Git profile backed up and verified (forges: $(git_profile_forges | tr '\n' ' '))"
}

finish_backup() {
    local status="$1"

    if [[ -n "$GPG_TMP" ]] && ! rm -rf "$GPG_TMP"; then
        echo "❌ Could not remove the temporary GPG export: $GPG_TMP" >&2
        status=1
    fi
    if [[ -n "$GPG_PARTIAL" ]] && ! rm -f "$GPG_PARTIAL"; then
        echo "❌ Could not remove the unfinished archive: $GPG_PARTIAL" >&2
        status=1
    fi
    finish_vault_run "mm_backup.sh" "$status"
}

main() {
    local parse_status failed=0

    parse_backup_options "$@"
    parse_status=$?
    if [[ "$parse_status" -eq 2 ]]; then
        exit 0
    elif [[ "$parse_status" -ne 0 ]]; then
        exit "$parse_status"
    fi

    trap 'finish_backup "$?"' EXIT

    echo "── 🔐 Secrets backup ──"
    echo
    echo "Vault: $VAULT_PATH"

    if ! ensure_vault; then
        echo "❌ Could not create the encrypted vault"
        exit 1
    fi
    if ! vault_mount; then
        echo "❌ Could not mount the vault"
        exit 1
    fi

    if [[ "$DO_SSH" -eq 1 ]]; then
        backup_ssh "$VAULT_MOUNT_POINT" || failed=1
    fi
    if [[ "$DO_GPG" -eq 1 ]]; then
        backup_gpg "$VAULT_MOUNT_POINT" || failed=1
    fi
    if [[ "$DO_GIT_PROFILE" -eq 1 ]]; then
        backup_git_profile "$VAULT_MOUNT_POINT" || failed=1
    fi

    summary_print
    if [[ "$VAULT_MOUNTED_BY_SCRIPT" -eq 1 ]]; then
        echo "   The vault will now be ejected. Let iCloud Drive finish syncing it."
    fi
    exit "$failed"
}

# Only run when executed: mm_selftest.sh sources this file for the parser.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
