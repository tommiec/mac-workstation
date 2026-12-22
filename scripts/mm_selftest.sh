#!/bin/bash
# =========================================================
# mm_selftest.sh
# Negative tests for the managed git identity hooks and core backup/restore
# safeguards.
#
# 'mm doctor' checks that this machine is configured correctly. This checks the
# opposite: that the hooks actually REFUSE the states the policy forbids. A
# green doctor plus a green selftest is the full picture; doctor alone only
# proves the happy path.
#
# Runs entirely in a temporary directory and never touches a real repository.
# Uses temporary Git configuration and example.com identities, with hooks
# from this checkout. No installed profile or workstation setup is required.
#
# Policy: ~/Repositories/GIT.md
# =========================================================

set -o pipefail
set -u

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPTS_DIR/mm_common.sh"
# mm_backup.sh only runs main when executed directly, so sourcing it gives this
# test access to its option parser without mounting the vault.
source "$SCRIPTS_DIR/mm_backup.sh"

PASS_COUNT=0
FAIL_COUNT=0
ZERO_SHA="0000000000000000000000000000000000000000"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mm-selftest.XXXXXX")" || exit 1
cleanup_work() { rm -rf "$WORK_DIR"; }
trap 'cleanup_work' EXIT

# Isolate HOME and Git configuration: nothing installed is read and nothing
# outside the sandbox is written. The two forges get different addresses and
# their identity files come from the real installer code, so the routing test
# proves that each remote resolves its own identity.
export HOME="$WORK_DIR/home"
export XDG_CONFIG_HOME="$HOME/.config"
export GIT_CONFIG_GLOBAL="$HOME/.gitconfig"
export GIT_CONFIG_NOSYSTEM=1
mkdir -p "$XDG_CONFIG_HOME/git"
GIT_PROFILE_CONF="$XDG_CONFIG_HOME/git/git-profile.conf"
LOCAL_GIT_IDENTITY_PREFIX="$XDG_CONFIG_HOME/git/identity"
cat > "$GIT_PROFILE_CONF" <<'EOF'
[user]
    name = Self Test
    email = first@example.com
[forge "first"]
    url = https://first.example.com/**
[forge "second"]
    url = https://second.example.com/**
    email = second@example.com
EOF
install_managed_git_identity >/dev/null || exit 1
git config --global commit.gpgsign false
git config --global core.hooksPath /dev/null

# Test repository hooks, independently of the installed copies.
LOCAL_GIT_HOOKS_DIR="$CONFIGS_DIR/hooks"

echo "── 🧪 mm selftest ──"
echo
echo "Sandbox: $WORK_DIR"
echo

# ── Helpers ─────────────────────────────────────────────

expect_logic() {
    local want="$1" desc="$2" got=1
    shift 2

    if "$@"; then
        got=0
    else
        got=1
    fi

    if [[ "$got" -eq "$want" ]]; then
        printf '✅ %-46s (logic exit %s)\n' "$desc" "$got"
        PASS_COUNT=$((PASS_COUNT + 1))
    else
        printf '❌ %-46s expected exit %s, got %s\n' "$desc" "$want" "$got"
        FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
}

expect_backup_selection() {
    local expected="$1"
    shift
    parse_backup_options "$@"
    [[ "$DO_SSH,$DO_GPG,$DO_GIT_PROFILE" == "$expected" ]]
}

expect_backup_rejects_unknown_option() {
    parse_backup_options --bogus >/dev/null 2>&1
}

expect_gpgsign_state() {
    local value="$1"
    local config="$WORK_DIR/gpgsign-$value.conf"

    if [[ "$value" != "unset" ]]; then
        git config --file "$config" commit.gpgsign "$value"
    else
        : > "$config"
    fi

    GIT_CONFIG_GLOBAL="$config" git_commit_signing_enabled
}

# Neither iCloud consumer may fabricate the CloudDocs root on a signed-out Mac.
expect_no_fake_icloud_root() (
    ICLOUD_DRIVE_ROOT="$WORK_DIR/signed-out/CloudDocs"
    ICLOUD_DOWNLOADS_DIR="$ICLOUD_DRIVE_ROOT/Downloads"
    ICLOUD_DOWNLOADS_LINK="$WORK_DIR/signed-out/iCloud Downloads"
    VAULT_PATH="$ICLOUD_DRIVE_ROOT/Secure Vault/Secrets.sparsebundle"

    setup_icloud_downloads_link >/dev/null
    ! ensure_vault >/dev/null 2>&1 && [[ ! -e "$ICLOUD_DRIVE_ROOT" ]]
)

expect_icloud_downloads_link() (
    ICLOUD_DRIVE_ROOT="$WORK_DIR/icloud-ready/CloudDocs"
    ICLOUD_DOWNLOADS_DIR="$ICLOUD_DRIVE_ROOT/Downloads"
    ICLOUD_DOWNLOADS_LINK="$WORK_DIR/icloud-ready/local/iCloud Downloads"

    mkdir -p "$ICLOUD_DRIVE_ROOT" "$(dirname "$ICLOUD_DOWNLOADS_LINK")"
    setup_icloud_downloads_link >/dev/null \
        && [[ -d "$ICLOUD_DOWNLOADS_DIR" ]] \
        && [[ -L "$ICLOUD_DOWNLOADS_LINK" ]] \
        && [[ "$(readlink "$ICLOUD_DOWNLOADS_LINK")" == "$ICLOUD_DOWNLOADS_DIR" ]]
)

expect_vault_lock() (
    LOG_DIR="$WORK_DIR/lock"
    (lock_vault && ! (lock_vault) 2>/dev/null) && lock_vault
)

expect_ssh_roundtrip() (
    source "$SCRIPTS_DIR/mm_restore.sh"
    VAULT_MOUNT_POINT="$WORK_DIR/ssh vault"
    local dst="$VAULT_MOUNT_POINT/ssh-backup"
    mkdir -p "$SSH_TARGET" || return 1
    printf '%s\n' '-----BEGIN OPENSSH PRIVATE KEY-----' 'fixture' \
        '-----END OPENSSH PRIVATE KEY-----' > "$SSH_TARGET/custom"
    cp "$SSH_TARGET/custom" "$SSH_TARGET/second"
    run_section backup_ssh "$dst" || return 1
    mv "$SSH_TARGET/custom" "$WORK_DIR/original" || return 1
    rm "$SSH_TARGET/second"
    if run_section backup_ssh "$dst"; then return 1; fi
    echo fresh > "$SSH_TARGET/known_hosts"
    head -2 "$WORK_DIR/original" > "$SSH_TARGET/custom"
    sed 's/fixture//' "$WORK_DIR/original" > "$SSH_TARGET/no-content"
    sed 's/END OPENSSH/END RSA/' "$WORK_DIR/original" > "$SSH_TARGET/mixed-types"
    if run_section backup_ssh "$dst"; then return 1; fi
    [[ "${SUMMARY[*]}" == *"no intact private key left"* ]] || return 1
    DRY_RUN=0
    restore_ssh || return 1
    cmp "$WORK_DIR/original" "$SSH_TARGET/custom" || return 1
    echo new > "$SSH_TARGET/config"
    rm "$SSH_TARGET/second"
    run_section backup_ssh "$dst" || return 1
    [[ "${SUMMARY[*]}" == *"since the last backup: second "* ]] || return 1
    cmp "$WORK_DIR/original" "$dst.previous/.ssh/custom" || return 1
    mv "$dst" "$WORK_DIR/interrupted" && [[ "$(backup_source "$dst")" == "$dst.previous" ]]
) > /dev/null

# A killed run leaves work behind; published backups must stay.
expect_stale_work_removed() (
    local vault="$WORK_DIR/stale vault"
    mkdir -p "$vault/ssh-backup" "$vault/ssh-backup.previous" "$vault/ssh-backup.tmp.x" \
        "$vault/gpg-backup/archives" "$vault/gpg-backup/latest.tmp.x" || return 1
    touch "$vault/gpg-backup/archives/.partial.x" "$vault/gpg-backup/archives/gpg-backup-1.tar.gz"
    remove_stale_work "$vault" || return 1
    [[ -z "$(find "$vault" -name '*.tmp.*' -o -name '.partial.*')" ]] \
        && [[ -d "$vault/ssh-backup" && -d "$vault/ssh-backup.previous" ]] \
        && [[ -f "$vault/gpg-backup/archives/gpg-backup-1.tar.gz" ]]
)

expect_profile_guard() (
    local dst="$WORK_DIR/profile-backup"
    run_section backup_git_profile "$dst" || return 1
    GIT_PROFILE_CONF="$WORK_DIR/empty-profile"
    : > "$GIT_PROFILE_CONF"
    ! run_section backup_git_profile "$dst" 2>/dev/null && [[ -s "$dst/git-profile.conf" ]]
) > /dev/null

expect_gpg_roundtrip() (
    source "$SCRIPTS_DIR/mm_restore.sh"
    VAULT_MOUNT_POINT="$WORK_DIR/gpg vault"
    local dst="$VAULT_MOUNT_POINT/gpg-backup/latest"
    local GNUPGHOME="$WORK_DIR/keyring" secret=yes
    # Stub only the agent and the exports. Exercise real copying, tar and restore.
    gpgconf() { return 0; }
    gpg() {
        case "$1" in
            --list-secret-keys) if [[ "$secret" == yes ]]; then echo "sec fixture"; fi ;;
            *) echo fixture ;;
        esac
    }
    mkdir -p "$GNUPGHOME" || return 1
    echo fixture > "$GNUPGHOME/gpg.conf"
    run_section backup_gpg "$dst" || return 1
    secret=no
    if run_section backup_gpg "$dst"; then return 1; fi
    # A second run within the same second also fails, on the archive name.
    [[ "${SUMMARY[*]}" == *"secret keys are gone"* ]] || return 1
    [[ -s "$dst/portable/secret-keys.asc" ]] || return 1
    GPG_TARGET="$WORK_DIR/restored-keyring"
    DRY_RUN=0
    FULL_GNUPG=1
    FROM_ARCHIVE=1
    restore_gpg && cmp "$GNUPGHOME/gpg.conf" "$GPG_TARGET/gpg.conf"
) > /dev/null

expect_failed_step() (
    STEP_FAILED=0
    run_step "expected failure" false >/dev/null
    [[ "$STEP_FAILED" -eq 1 && "$STEP_ERRORS" -eq 1 && "$STEP_WARN" -eq 0 ]]
)

expect_failed_eject() (
    VAULT_MOUNT_POINT="$WORK_DIR/mounted-vault"
    mkdir -p "$VAULT_MOUNT_POINT"
    VAULT_MOUNTED_BY_SCRIPT=1
    diskutil() { return 1; }
    ! vault_eject >/dev/null 2>&1
)

expect_successful_eject() (
    VAULT_MOUNT_POINT="$WORK_DIR/mounted-vault"
    mkdir -p "$VAULT_MOUNT_POINT"
    VAULT_MOUNTED_BY_SCRIPT=1
    diskutil() { return 0; }
    vault_eject >/dev/null && [[ "$VAULT_MOUNTED_BY_SCRIPT" -eq 0 ]]
)

expect_file_backup_verification() (
    mkdir -p "$WORK_DIR/checksum-file"
    printf 'current\n' > "$WORK_DIR/checksum-file/source"
    cp "$WORK_DIR/checksum-file/source" "$WORK_DIR/checksum-file/backup"
    verify_backup "$WORK_DIR/checksum-file/source" "$WORK_DIR/checksum-file/backup" \
        && printf 'stale\n' > "$WORK_DIR/checksum-file/backup" \
        && ! verify_backup "$WORK_DIR/checksum-file/source" "$WORK_DIR/checksum-file/backup" >/dev/null 2>&1
)

expect_tree_backup_verification() (
    mkdir -p "$WORK_DIR/checksum-tree/source" "$WORK_DIR/checksum-tree/backup"
    printf 'current\n' > "$WORK_DIR/checksum-tree/source/file"
    rsync -a "$WORK_DIR/checksum-tree/source/" "$WORK_DIR/checksum-tree/backup/"
    chmod 700 "$WORK_DIR/checksum-tree/backup"
    touch -t 202001010000 "$WORK_DIR/checksum-tree/backup"
    printf 'Finder metadata\n' > "$WORK_DIR/checksum-tree/backup/.DS_Store"
    verify_backup "$WORK_DIR/checksum-tree/source" "$WORK_DIR/checksum-tree/backup" \
        && printf 'changed\n' > "$WORK_DIR/checksum-tree/backup/file" \
        && ! verify_backup "$WORK_DIR/checksum-tree/source" "$WORK_DIR/checksum-tree/backup" >/dev/null 2>&1 \
        && cp "$WORK_DIR/checksum-tree/source/file" "$WORK_DIR/checksum-tree/backup/file" \
        && printf 'unexpected\n' > "$WORK_DIR/checksum-tree/backup/extra" \
        && ! verify_backup "$WORK_DIR/checksum-tree/source" "$WORK_DIR/checksum-tree/backup" >/dev/null 2>&1
)

commit_msg_accepts() {
    printf '%s\n' "$1" > "$WORK_DIR/commit-msg"
    "$CONFIGS_DIR/hooks/commit-msg" "$WORK_DIR/commit-msg" >/dev/null 2>&1
}

# ── Core backup/restore safeguards ──────────────────────

echo "── core backup/restore safeguards ──"
expect_logic 0 "gpgsign=true is enabled" expect_gpgsign_state true
expect_logic 1 "gpgsign=false is disabled" expect_gpgsign_state false
expect_logic 1 "unset gpgsign is disabled" expect_gpgsign_state unset
expect_logic 0 "backup: no flags selects all sections" expect_backup_selection "1,1,1"
expect_logic 0 "backup: --ssh selects SSH only" expect_backup_selection "1,0,0" --ssh
expect_logic 0 "backup: GPG and git flags compose" expect_backup_selection "0,1,1" --gpg --git-profile
expect_logic 1 "backup: unknown option is rejected" expect_backup_rejects_unknown_option
expect_logic 0 "icloud: never fabricates CloudDocs root" expect_no_fake_icloud_root
expect_logic 0 "icloud: creates Downloads shortcut" expect_icloud_downloads_link
expect_logic 0 "vault: exclusive lock and release" expect_vault_lock
expect_logic 0 "SSH: restore, rotation and key loss guard" expect_ssh_roundtrip
expect_logic 0 "vault: only leftovers are cleaned up" expect_stale_work_removed
expect_logic 0 "Git: reject empty profile" expect_profile_guard
expect_logic 0 "GPG: archive restore and key loss guard" expect_gpg_roundtrip
expect_logic 0 "failed step marks run failed" expect_failed_step
expect_logic 0 "failed eject is propagated" expect_failed_eject
expect_logic 0 "successful eject releases ownership" expect_successful_eject
expect_logic 0 "backup: file checksum detects drift" expect_file_backup_verification
expect_logic 0 "backup: tree checksums detect drift" expect_tree_backup_verification
expect_logic 0 "commit-msg: tool name in subject passes" commit_msg_accepts "Update Gemini cask"
expect_logic 0 "commit-msg: human co-author passes" commit_msg_accepts $'Fix\n\nCo-authored-by: Kai <kai@gmail.com>'
expect_logic 1 "commit-msg: assistant trailer is blocked" commit_msg_accepts $'Fix\n\nCo-authored-by: Claude <noreply@anthropic.com>'
echo

# Creates a repo with the given remote and one commit. Hooks are skipped and the
# identity is passed in the environment, so setup never depends on the very
# behaviour under test.
new_repo() {
    local name="$1" remote="${2:-}" ident_name="${3:-selftest}" ident_email="${4:-selftest@example.com}"
    local dir="$WORK_DIR/$name"

    mkdir -p "$dir"
    git -C "$dir" init -q
    [[ -n "$remote" ]] && git -C "$dir" remote add origin "$remote"
    GIT_AUTHOR_NAME="$ident_name" GIT_AUTHOR_EMAIL="$ident_email" \
    GIT_COMMITTER_NAME="$ident_name" GIT_COMMITTER_EMAIL="$ident_email" \
        git -C "$dir" commit -q --no-verify --allow-empty -m "selftest base"
    printf '%s\n' "$dir"
}

# expect <exit-code> <description> <repo> [stdin-for-pre-push]
expect() {
    local want="$1" desc="$2" repo="$3" push_line="${4:-}"
    local hook="pre-commit" got=0 output=""

    if [[ -n "$push_line" ]]; then
        hook="pre-push"
        output="$(cd "$repo" && printf '%s\n' "$push_line" | "$LOCAL_GIT_HOOKS_DIR/pre-push" 2>&1)"
        got=$?
    else
        output="$(cd "$repo" && "$LOCAL_GIT_HOOKS_DIR/pre-commit" 2>&1)"
        got=$?
    fi

    if [[ "$got" -eq "$want" ]]; then
        printf '✅ %-46s %s\n' "$desc" "($hook exit $got)"
        PASS_COUNT=$((PASS_COUNT + 1))
    else
        printf '❌ %-46s expected exit %s, got %s\n' "$desc" "$want" "$got"
        printf '%s\n' "$output" | sed 's/^/     /'
        FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
}

# ── Git hooks ───────────────────────────────────────────
# The hooks are forge-independent, so one forge is enough; the routing test
# below covers the difference between forges.

url="https://first.example.com/example/selftest.git"
exp_name="Self Test"
exp_email="first@example.com"

echo "── git hooks ──"

repo="$(new_repo "clean" "$url" "$exp_name" "$exp_email")"
expect 0 "clean repo commits" "$repo"

repo="$(new_repo "local" "$url" "$exp_name" "$exp_email")"
git -C "$repo" config user.email "override@example.com"
expect 1 "per-repo identity override" "$repo"

repo="$(new_repo "worktree" "$url" "$exp_name" "$exp_email")"
git -C "$repo" config extensions.worktreeConfig true
git -C "$repo" config --worktree user.email "override@example.com"
expect 1 "per-worktree identity override" "$repo"

# pre-push: a commit you made but attributed to somebody else.
repo="$(new_repo "badauthor" "$url" "$exp_name" "$exp_email")"
base="$(git -C "$repo" rev-parse HEAD)"
GIT_COMMITTER_NAME="$exp_name" GIT_COMMITTER_EMAIL="$exp_email" \
    git -C "$repo" commit -q --no-verify --allow-empty \
        --author="Someone Else <someone@example.com>" -m "selftest bad author"
head="$(git -C "$repo" rev-parse HEAD)"
expect 1 "outgoing commit, wrong author" "$repo" \
    "refs/heads/main $head refs/heads/main $base"

# pre-push: somebody else's commit that you merged must still push.
repo="$(new_repo "bot" "$url" "$exp_name" "$exp_email")"
base="$(git -C "$repo" rev-parse HEAD)"
GIT_AUTHOR_NAME="some[bot]" GIT_AUTHOR_EMAIL="some[bot]@users.noreply.example.com" \
GIT_COMMITTER_NAME="some[bot]" GIT_COMMITTER_EMAIL="some[bot]@users.noreply.example.com" \
    git -C "$repo" commit -q --no-verify --allow-empty -m "selftest bot commit"
head="$(git -C "$repo" rev-parse HEAD)"
expect 0 "merged foreign commit still pushes" "$repo" \
    "refs/heads/main $head refs/heads/main $base"

# pre-push: git's hostname fallback address, the signature of a machine that
# lost its identity configuration.
repo="$(new_repo "fallback" "$url" "$exp_name" "$exp_email")"
base="$(git -C "$repo" rev-parse HEAD)"
GIT_AUTHOR_NAME="someone" GIT_AUTHOR_EMAIL="someone@somehost.(none)" \
GIT_COMMITTER_NAME="someone" GIT_COMMITTER_EMAIL="someone@somehost.(none)" \
    git -C "$repo" commit -q --no-verify --allow-empty -m "selftest fallback"
head="$(git -C "$repo" rev-parse HEAD)"
expect 1 "hostname fallback address" "$repo" \
    "refs/heads/main $head refs/heads/main $base"

# pre-push: a brand new branch has no remote sha to diff against.
repo="$(new_repo "newbranch" "$url" "$exp_name" "$exp_email")"
GIT_COMMITTER_NAME="$exp_name" GIT_COMMITTER_EMAIL="$exp_email" \
    git -C "$repo" commit -q --no-verify --allow-empty \
        --author="Someone Else <someone@example.com>" -m "selftest new branch"
head="$(git -C "$repo" rev-parse HEAD)"
expect 1 "new branch, wrong author" "$repo" \
    "refs/heads/topic $head refs/heads/topic $ZERO_SHA"

# pre-push: deleting a branch pushes no commits at all.
repo="$(new_repo "delete" "$url" "$exp_name" "$exp_email")"
base="$(git -C "$repo" rev-parse HEAD)"
expect 0 "branch deletion" "$repo" \
    "(delete) $ZERO_SHA refs/heads/gone $base"

expect_identity_routing() {
    local first second
    first="$(new_repo "route-first" "https://first.example.com/example/x.git")"
    second="$(new_repo "route-second" "https://second.example.com/example/x.git")"
    [[ "$(git -C "$first" config user.email)" == "first@example.com" ]] \
        && [[ "$(git -C "$second" config user.email)" == "second@example.com" ]]
}
expect_logic 0 "each forge resolves its own identity" expect_identity_routing

# A forge dropped from the profile must stop routing after regeneration, or git
# keeps committing with its old address. Restores the two-forge setup after.
expect_dropped_forge_unrouted() (
    local full="$GIT_PROFILE_CONF" repo email stale_file
    repo="$(new_repo "dropped-second" "https://second.example.com/example/x.git")"
    GIT_PROFILE_CONF="$WORK_DIR/one-forge.conf"
    git config --file "$GIT_PROFILE_CONF" user.name "Self Test"
    git config --file "$GIT_PROFILE_CONF" user.email "first@example.com"
    git config --file "$GIT_PROFILE_CONF" forge.first.url "https://first.example.com/**"
    install_managed_git_identity >/dev/null
    email="$(git -C "$repo" config user.email)"
    stale_file="$([[ -e "$LOCAL_GIT_IDENTITY_PREFIX-second" ]] && echo yes)"
    GIT_PROFILE_CONF="$full"
    install_managed_git_identity >/dev/null
    [[ -z "$email" && -z "$stale_file" ]]
)
expect_logic 0 "a dropped forge no longer routes" expect_dropped_forge_unrouted

# A value that is not ours under the same includeIf condition must survive
# regeneration; only the identity value is ours.
expect_foreign_include_kept() (
    local key="includeIf.hasconfig:remote.*.url:https://first.example.com/**.path"
    git config --global --add "$key" "$WORK_DIR/manual.gitconfig"
    install_managed_git_identity >/dev/null
    git config --global --get-all "$key" | grep -Fxq "$WORK_DIR/manual.gitconfig" \
        && [[ "$(git config --global --get-all "$key" | wc -l | tr -d ' ')" -eq 2 ]] \
        && git config --global --fixed-value --unset "$key" "$WORK_DIR/manual.gitconfig"
)
expect_logic 0 "a foreign include on the same condition stays" expect_foreign_include_kept

# A broken profile must fail without tearing down the working setup.
# Usage: expect_broken_profile_harmless <profile content>
expect_broken_profile_harmless() (
    local before
    before="$(git config --global --get-regexp '^includeif' | sort)"
    GIT_PROFILE_CONF="$WORK_DIR/broken.conf"
    printf '%b' "$1" > "$GIT_PROFILE_CONF"
    ! install_managed_git_identity >/dev/null 2>&1 \
        && [[ "$(git config --global --get-regexp '^includeif' | sort)" == "$before" ]] \
        && [[ -f "$LOCAL_GIT_IDENTITY_PREFIX-first" ]]
)
expect_logic 0 "profile without email changes nothing" \
    expect_broken_profile_harmless '[forge "first"]\n    url = https://first.example.com/**\n'
expect_logic 0 "empty profile changes nothing" expect_broken_profile_harmless ''
expect_logic 0 "unreadable profile changes nothing" expect_broken_profile_harmless '[user\n  broken'
expect_logic 0 "profile without forges changes nothing" \
    expect_broken_profile_harmless '[user]\n    name = X\n    email = x@example.com\n'
expect_logic 0 "url-less forge beside a valid one changes nothing" \
    expect_broken_profile_harmless '[user]\n    name = X\n    email = x@example.com\n[forge "first"]\n    url = https://first.example.com/**\n[forge "second"]\n    email = second@example.com\n'
expect_logic 0 "forge without url changes nothing" \
    expect_broken_profile_harmless '[user]\n    name = X\n    email = x@example.com\n[forge "first"]\n    url =\n'
echo

# ── Forge-independent tests ─────────────────────────────

echo "── no matching forge ──"

repo="$(new_repo "unknown-forge" "https://unknown.example.com/example/x.git")"
expect 1 "remote matching no include rule" "$repo"

repo="$(new_repo "no-remote" "")"
expect 1 "repository without a remote" "$repo"

# ── Summary ─────────────────────────────────────────────

echo
echo "── 📊 Summary ───────────────────────────────────"
echo "   Passed: $PASS_COUNT"
echo "   Failed: $FAIL_COUNT"
echo

if [[ "$FAIL_COUNT" -gt 0 ]]; then
    echo "   ❌ One or more safeguards failed; see above."
    echo
    exit 1
fi

echo "   ✅ The identity guard and core safeguards passed."
echo
