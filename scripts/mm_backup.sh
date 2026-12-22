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
# Only unpublished data lives here, always inside the encrypted vault.
STAGE=""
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

# Stage on the same volume. Keep the last complete directory until the
# next successful rotation, including after an interrupted rename.
publish_backup() {
    local dst="$1" previous="$1.previous"
    if [[ -d "$dst" ]]; then
        rm -rf "$previous" || return 1
        mv "$dst" "$previous" || return 1
    fi
    if ! mv "$STAGE" "$dst"; then
        if [[ -d "$previous" ]]; then
            mv "$previous" "$dst" || return 1
        fi
        return 1
    fi
    STAGE=""
}

run_section() {
    local writer="$1" dst="$2" errors="$STEP_ERRORS"
    if mkdir -p "$(dirname "$dst")" \
        && STAGE="$(mktemp -d "$dst.tmp.XXXXXX")" \
        && "$writer" "$STAGE" "$(backup_source "$dst")" \
        && publish_backup "$dst"; then
        return 0
    fi
    [[ "$errors" != "$STEP_ERRORS" ]] || log_error "Backup failed: $dst"
    if [[ -n "$STAGE" ]]; then
        rm -rf "$STAGE" || log_error "Could not remove temporary backup: $STAGE"
        STAGE=""
    fi
    return 1
}

# Prints the private key files below <dir>, relative to it. A key needs content
# and an end marker of the same type, so a truncated or empty one counts as
# missing. Structure only: no passphrase is needed.
ssh_private_keys() (
    cd "$1" && LC_ALL=C find . -type f -exec awk '
        FNR == 1 {
            key = /^-----BEGIN ((OPENSSH|RSA|EC|DSA|ENCRYPTED) )?PRIVATE KEY-----/
            end = $0; sub(/BEGIN/, "END", end); content = 0
            next
        }
        key && $0 == end { if (content) print FILENAME; key = 0 }
        key && NF { content = 1 }
    ' {} +
)

# Leftovers of a run that was killed hard. Only call this while holding the
# vault lock: it guarantees that no other run is still using them.
remove_stale_work() {
    local vault="${1:?}"
    rm -rf "$vault"/ssh-backup.tmp.* "$vault"/gpg-backup/latest.tmp.* \
        "$vault"/git-profile.tmp.* "$vault"/gpg-backup/archives/.partial.* \
        "$vault"/.gpg-tmp.* "$vault"/.gpg-restore.*
}

backup_ssh() {
    local src="$HOME/.ssh" dst="$1" old="$2/.ssh" keys old_keys missing

    echo
    echo "── 🔐 SSH ────────────────────────────────────────"

    if [[ ! -d "$src" ]]; then
        log_error "SSH backup failed: $src not found"
        return 1
    fi

    # pem-archive/ is manual storage: created here, never synced or restored.
    mkdir -p "$VAULT_MOUNT_POINT/pem-archive" || return 1
    if ! rsync -a --delete "${SSH_FILTERS[@]}" "$src/" "$dst/.ssh/"; then
        log_error "SSH backup failed while copying"
        return 1
    fi
    if ! chmod 700 "$dst/.ssh" || ! verify_backup "$src" "$dst/.ssh" "${SSH_FILTERS[@]}"; then
        log_error "SSH backup verification failed"
        return 1
    fi
    if [[ "$(count_files "$dst/.ssh")" -eq 0 ]]; then
        log_error "SSH backup refused: nothing to back up in $src; restore first with 'mm restore --ssh --apply'"
        return 1
    fi
    if [[ -d "$old" ]]; then
        old_keys="$(ssh_private_keys "$old")" || return 1
        keys="$(ssh_private_keys "$dst/.ssh")" || return 1
        if [[ -n "$old_keys" && -z "$keys" ]]; then
            log_error "SSH backup refused: no intact private key left; restore first with 'mm restore --ssh --apply'"
            log_info "Removed them on purpose? Delete ssh-backup and ssh-backup.previous from the vault"
            return 1
        fi
        missing="$(grep -vxF -e "$keys" <<< "$old_keys" | sed 's|^\./||' | paste -sd ' ' -)"
        if [[ -n "$missing" ]]; then
            log_warn "SSH key(s) gone or damaged since the last backup: $missing — only ssh-backup.previous still has them, until the next backup"
        fi
    fi
    if ! write_manifest "$dst" "source=$src" "excluded=agent/, *.sock, control-*, .DS_Store"; then
        log_error "SSH backup failed while writing the manifest"
        return 1
    fi
}

backup_gpg() {
    local src="${GNUPGHOME:-$HOME/.gnupg}" tmp="$1" old="$2" dst="$VAULT_MOUNT_POINT/gpg-backup"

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

    local archive secret_count

    archive="$dst/archives/gpg-backup-$(date '+%Y-%m-%d_%H-%M-%S').tar.gz"
    mkdir -p "$tmp/portable" "$tmp/full-gnupg/.gnupg" "$dst/archives" || return 1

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

    if [[ ! -s "$tmp/portable/secret-keys.asc" && \
        ( "$secret_count" -gt 0 || -s "$old/portable/secret-keys.asc" ) ]]; then
        log_error "GPG backup refused: secret keys are gone; restore first with 'mm restore --gpg --apply'"
        return 1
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

    if [[ -e "$archive" ]]; then
        log_error "GPG backup failed: $archive already exists"
        return 1
    fi
    mkdir "$tmp/.verify" || return 1
    GPG_PARTIAL="$(mktemp "$dst/archives/.partial.XXXXXX")" || return 1
    if ! tar -czf "$GPG_PARTIAL" -C "$tmp" portable full-gnupg manifest.txt \
        || ! tar -xzf "$GPG_PARTIAL" -C "$tmp/.verify" \
        || ! verify_backup "$tmp" "$tmp/.verify" --exclude '/.verify/' \
        || ! rm -rf "$tmp/.verify" \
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
}

backup_git_profile() {
    local dst="$1"

    echo
    echo "── 🪪  Git profile ────────────────────────────────"

    if [[ ! -f "$GIT_PROFILE_CONF" ]]; then
        log_error "Git profile backup failed: $GIT_PROFILE_CONF not found"
        return 1
    fi

    if ! cp "$GIT_PROFILE_CONF" "$dst/git-profile.conf" \
        || ! chmod 600 "$dst/git-profile.conf" \
        || ! validate_git_profile "$dst/git-profile.conf" \
        || ! verify_backup "$GIT_PROFILE_CONF" "$dst/git-profile.conf"; then
        log_error "Git profile backup failed"
        return 1
    fi
    if ! write_manifest "$dst" "source=$GIT_PROFILE_CONF" "restore=mm restore --git-profile --apply" \
        "note=forge credentials live in the Keychain and are deliberately not backed up"; then
        log_error "Git profile backup failed while writing the manifest"
        return 1
    fi
}

finish_backup() {
    local status="$1"

    if [[ -n "$STAGE" ]] && ! rm -rf "$STAGE"; then
        echo "❌ Could not remove the temporary backup: $STAGE" >&2
        status=1
    fi
    if [[ -n "$GPG_PARTIAL" ]] && ! rm -f "$GPG_PARTIAL"; then
        echo "❌ Could not remove the unfinished archive: $GPG_PARTIAL" >&2
        status=1
    fi
    finish_vault_run "mm_backup.sh" "$status" "$RUN_LOG"
}

main() {
    local parse_status

    parse_backup_options "$@"
    parse_status=$?
    if [[ "$parse_status" -eq 2 ]]; then
        exit 0
    elif [[ "$parse_status" -ne 0 ]]; then
        exit "$parse_status"
    fi

    lock_vault || exit 1
    RUN_LOG="$LOG_DIR/backup_$(date '+%Y-%m-%d_%H-%M-%S').log"
    # tee must not inherit the vault lock on descriptor 9.
    exec > >(tee -a "$RUN_LOG" 9>&-) 2>&1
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
    if ! remove_stale_work "$VAULT_MOUNT_POINT"; then
        echo "❌ Could not remove leftovers of an earlier run from the vault"
        exit 1
    fi

    if [[ "$DO_SSH" -eq 1 ]]; then
        if run_section backup_ssh "$VAULT_MOUNT_POINT/ssh-backup"; then
            log_ok "SSH backed up and verified ($(count_files "$VAULT_MOUNT_POINT/ssh-backup/.ssh") files)"
        fi
    fi
    if [[ "$DO_GPG" -eq 1 ]]; then
        if run_section backup_gpg "$VAULT_MOUNT_POINT/gpg-backup/latest"; then
            log_ok "GPG snapshot and archive verified ($(sed -n 's/^secret_key_count=//p' "$VAULT_MOUNT_POINT/gpg-backup/latest/manifest.txt") secret key(s))"
        fi
    fi
    if [[ "$DO_GIT_PROFILE" -eq 1 ]]; then
        if run_section backup_git_profile "$VAULT_MOUNT_POINT/git-profile"; then
            log_ok "Git profile backed up and verified (forges: $(git_profile_forges | tr '\n' ' '))"
        fi
    fi

    summary_print
    if [[ "$VAULT_MOUNTED_BY_SCRIPT" -eq 1 ]]; then
        echo "   The vault will now be ejected. Let iCloud Drive finish syncing it."
    fi
    exit "$STEP_FAILED"
}

# Only run when executed: mm_selftest.sh sources this file for the parser.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
