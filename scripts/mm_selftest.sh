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

# Isolate Git configuration; no installed profile, credentials or hooks needed.
export XDG_CONFIG_HOME="$WORK_DIR/config"
export GIT_CONFIG_GLOBAL="$WORK_DIR/gitconfig"
export GIT_CONFIG_NOSYSTEM=1
mkdir -p "$XDG_CONFIG_HOME/git"
GIT_PROFILE_CONF="$XDG_CONFIG_HOME/git/profile"
LOCAL_GIT_IDENTITY_PREFIX="$XDG_CONFIG_HOME/git/identity"
git config --file "$GIT_PROFILE_CONF" user.name "Self Test"
git config --file "$GIT_PROFILE_CONF" user.email "test@example.com"
for forge in first second; do
    git config --file "$GIT_PROFILE_CONF" "forge.$forge.url" "https://$forge.example.com/**"
    git config --file "$LOCAL_GIT_IDENTITY_PREFIX-$forge" user.name "Self Test"
    git config --file "$LOCAL_GIT_IDENTITY_PREFIX-$forge" user.email "test@example.com"
    git config --global "includeIf.hasconfig:remote.*.url:https://$forge.example.com/**.path" "$LOCAL_GIT_IDENTITY_PREFIX-$forge"
done
git config --global commit.gpgsign false
git config --global core.hooksPath /dev/null

# Test repository hooks, independently of the installed copies.
LOCAL_GIT_HOOKS_DIR="$CONFIGS_DIR/hooks"

echo "── 🧪 mm selftest ──"
echo
echo "Sandbox: $WORK_DIR"
echo

# ── Helpers ─────────────────────────────────────────────

# Turns a forge url pattern from the profile into a usable clone URL.
concrete_url() {
    local pattern="$1"
    printf '%s\n' "${pattern%\*\*}example/selftest.git"
}

first_url_for_forge() {
    git config --file "$GIT_PROFILE_CONF" --get-all "forge.$1.url" 2>/dev/null | head -n 1
}

identity_for_forge() {
    git config --file "${LOCAL_GIT_IDENTITY_PREFIX}-$1" --get "user.$2" 2>/dev/null
}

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

expect_vault_handoff() {
    local mount="$WORK_DIR/mounted-vault"
    local previous_mount="$VAULT_MOUNT_POINT"
    local previous_mounted_by_script="$VAULT_MOUNTED_BY_SCRIPT"
    local result=1

    mkdir -p "$mount"
    MM_VAULT_MOUNT_POINT="$mount" vault_mount >/dev/null \
        && [[ "$VAULT_MOUNT_POINT" == "$mount" ]] \
        && [[ "$VAULT_MOUNTED_BY_SCRIPT" -eq 0 ]] && result=0

    VAULT_MOUNT_POINT="$previous_mount"
    VAULT_MOUNTED_BY_SCRIPT="$previous_mounted_by_script"
    return "$result"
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

expect_failed_step() (
    STEP_FAILED=0
    run_step "expected failure" false >/dev/null
    [[ "$STEP_FAILED" -eq 1 ]]
)

expect_failed_eject() (
    VAULT_MOUNT_POINT="$WORK_DIR/mounted-vault"
    VAULT_MOUNTED_BY_SCRIPT=1
    diskutil() { return 1; }
    ! vault_eject >/dev/null 2>&1
)

expect_successful_eject() (
    VAULT_MOUNT_POINT="$WORK_DIR/mounted-vault"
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
expect_logic 0 "backup: child reuses parent vault mount" expect_vault_handoff
expect_logic 0 "icloud: never fabricates CloudDocs root" expect_no_fake_icloud_root
expect_logic 0 "icloud: creates Downloads shortcut" expect_icloud_downloads_link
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

# ── Per-forge tests ─────────────────────────────────────

while IFS= read -r forge; do
    [[ -n "$forge" ]] || continue

    url_pattern="$(first_url_for_forge "$forge")"
    if [[ -z "$url_pattern" ]]; then
        printf '⚠️  %s\n' "forge '$forge' has no url in the profile; skipped"
        continue
    fi
    url="$(concrete_url "$url_pattern")"
    exp_name="$(identity_for_forge "$forge" name)"
    exp_email="$(identity_for_forge "$forge" email)"

    if [[ -z "$exp_email" ]]; then
        printf '❌ %s\n' "no identity file for forge '$forge'; run 'mm install'"
        FAIL_COUNT=$((FAIL_COUNT + 1))
        continue
    fi

    echo "── forge: $forge ──"

    repo="$(new_repo "$forge-clean" "$url" "$exp_name" "$exp_email")"
    expect 0 "$forge: clean repo commits" "$repo"

    repo="$(new_repo "$forge-local" "$url" "$exp_name" "$exp_email")"
    git -C "$repo" config user.email "override@example.com"
    expect 1 "$forge: per-repo identity override" "$repo"

    repo="$(new_repo "$forge-worktree" "$url" "$exp_name" "$exp_email")"
    git -C "$repo" config extensions.worktreeConfig true
    git -C "$repo" config --worktree user.email "override@example.com"
    expect 1 "$forge: per-worktree identity override" "$repo"

    # pre-push: a commit you made but attributed to somebody else.
    repo="$(new_repo "$forge-badauthor" "$url" "$exp_name" "$exp_email")"
    base="$(git -C "$repo" rev-parse HEAD)"
    GIT_COMMITTER_NAME="$exp_name" GIT_COMMITTER_EMAIL="$exp_email" \
        git -C "$repo" commit -q --no-verify --allow-empty \
            --author="Someone Else <someone@example.com>" -m "selftest bad author"
    head="$(git -C "$repo" rev-parse HEAD)"
    expect 1 "$forge: outgoing commit, wrong author" "$repo" \
        "refs/heads/main $head refs/heads/main $base"

    # pre-push: somebody else's commit that you merged must still push.
    repo="$(new_repo "$forge-bot" "$url" "$exp_name" "$exp_email")"
    base="$(git -C "$repo" rev-parse HEAD)"
    GIT_AUTHOR_NAME="some[bot]" GIT_AUTHOR_EMAIL="some[bot]@users.noreply.example.com" \
    GIT_COMMITTER_NAME="some[bot]" GIT_COMMITTER_EMAIL="some[bot]@users.noreply.example.com" \
        git -C "$repo" commit -q --no-verify --allow-empty -m "selftest bot commit"
    head="$(git -C "$repo" rev-parse HEAD)"
    expect 0 "$forge: merged foreign commit still pushes" "$repo" \
        "refs/heads/main $head refs/heads/main $base"

    # pre-push: git's hostname fallback address, the signature of a machine that
    # lost its identity configuration.
    repo="$(new_repo "$forge-fallback" "$url" "$exp_name" "$exp_email")"
    base="$(git -C "$repo" rev-parse HEAD)"
    GIT_AUTHOR_NAME="someone" GIT_AUTHOR_EMAIL="someone@somehost.(none)" \
    GIT_COMMITTER_NAME="someone" GIT_COMMITTER_EMAIL="someone@somehost.(none)" \
        git -C "$repo" commit -q --no-verify --allow-empty -m "selftest fallback"
    head="$(git -C "$repo" rev-parse HEAD)"
    expect 1 "$forge: hostname fallback address" "$repo" \
        "refs/heads/main $head refs/heads/main $base"

    # pre-push: a brand new branch has no remote sha to diff against.
    repo="$(new_repo "$forge-newbranch" "$url" "$exp_name" "$exp_email")"
    GIT_COMMITTER_NAME="$exp_name" GIT_COMMITTER_EMAIL="$exp_email" \
        git -C "$repo" commit -q --no-verify --allow-empty \
            --author="Someone Else <someone@example.com>" -m "selftest new branch"
    head="$(git -C "$repo" rev-parse HEAD)"
    expect 1 "$forge: new branch, wrong author" "$repo" \
        "refs/heads/topic $head refs/heads/topic $ZERO_SHA"

    # pre-push: deleting a branch pushes no commits at all.
    repo="$(new_repo "$forge-delete" "$url" "$exp_name" "$exp_email")"
    base="$(git -C "$repo" rev-parse HEAD)"
    expect 0 "$forge: branch deletion" "$repo" \
        "(delete) $ZERO_SHA refs/heads/gone $base"

    echo
done < <(git_profile_forges)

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
    echo "   ❌ The identity guard does not refuse everything it should."
    echo "      Re-run 'mm install', then this test again."
    echo
    exit 1
fi

echo "   ✅ The identity guard and core safeguards passed."
echo
