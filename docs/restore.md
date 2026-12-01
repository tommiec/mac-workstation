# Restore on a new Mac

The encrypted iCloud vault contains SSH, GPG and Git identity backups. Restore
them in this order.

## 1. Download the vault

Wait until iCloud Drive has fully downloaded `Secure Vault`. A placeholder
sparsebundle cannot be mounted. Check for remaining placeholders with:

```bash
find ~/Library/Mobile\ Documents/com~apple~CloudDocs/Secure\ Vault -name '*.icloud'
```

## 2. Install Mac Manager

```bash
mkdir -p ~/Repositories/dev
git clone https://github.com/tommiec/mac-workstation.git ~/Repositories/dev/mac-workstation
bash ~/Repositories/dev/mac-workstation/scripts/mm_install.sh
```

A missing Git profile warning is expected: the profile is restored in step 4.
Until then, Git deliberately refuses commits.

For an urgent SSH-only restore, skip the full install:

```bash
bash ~/Repositories/dev/mac-workstation/scripts/mm_restore.sh --ssh
bash ~/Repositories/dev/mac-workstation/scripts/mm_restore.sh --ssh --apply
```

## 3. Preview

```bash
mm restore
```

The default is a dry run. It mounts the vault and lists changes without writing
to `~/.ssh`, `~/.gnupg` or `~/.config/git`.

Use `--ssh`, `--gpg` or `--git-profile` to select one section.

## 4. Apply

```bash
mm restore --apply
```

macOS requests the vault password; the script never receives or logs it.

- An existing `~/.ssh` is moved to `~/.ssh.pre-restore-<timestamp>` before the
  restored copy is written and permissions are hardened.
- GPG defaults to importing portable keys and ownertrust into the existing
  keyring. Existing ownertrust is exported first.
- `mm restore --gpg --full-gnupg --apply` instead replaces `~/.gnupg`, moving
  the previous directory aside.
- The Git profile is restored to `~/.config/git/git-profile.conf`, and the
  per-forge identity files and `includeIf` rules are regenerated from it.
- Nothing is deleted, and `pem-archive/` is never restored automatically.

Forge credentials are not backed up, so the first push may require
authentication again.

### If the last GPG backup failed

`gpg-backup/latest` is updated in place, so an interrupted or failed backup can
leave it with files from two runs. Archives are only kept once verified, so
restore GPG from the newest archive instead. Mount the vault (double-click it,
or `diskutil image attach`), then run this as one block. It stops at the first
error, extracts inside the vault so the secret key is never written
unencrypted, and removes only the folder it created itself:

```bash
bash -euo pipefail <<'EOF'
V=/Volumes/Secrets   # "Secrets 1" if macOS renamed the volume
test -d "$V/gpg-backup/archives"
A="$(ls -1 "$V"/gpg-backup/archives/gpg-backup-*.tar.gz | tail -n 1)"
W="$(mktemp -d "$V/gpg-restore.XXXXXX")"
trap 'rm -rf "$W"' EXIT
tar -xzf "$A" -C "$W"
gpg --import "$W/portable/public-keys.asc" "$W/portable/secret-keys.asc"
gpg --import-ownertrust "$W/portable/ownertrust.txt"
echo "Restored GPG from $A"
EOF
diskutil eject /Volumes/Secrets
```

Archives written before December 2026 could stay under their final name after a
failed verification. If extraction fails, use the next older archive: replace
`tail -n 1` with `tail -n 2 | head -n 1`.

## 5. Optional: commit signing

Enable commit signing only when the restored GPG key should be used for it:

```bash
git config --global user.signingkey <key-id>
git config --global commit.gpgsign true
```

## 6. Optional: load an SSH key

```bash
ssh-add ~/.ssh/<key-for-that-endpoint>
```

Add `--apple-use-keychain` only if you intentionally want macOS Keychain to
remember that key's passphrase. Keep one key per purpose and use explicit
`Host` blocks with `IdentitiesOnly yes` rather than a catch-all `Host *` key.

## 7. Verify

```bash
git -C ~/Repositories/dev/mac-workstation fetch
git -C ~/Repositories/dev/mac-workstation var GIT_AUTHOR_IDENT
gpg --list-secret-keys --keyid-format LONG
mm doctor
mm selftest
```

`fetch` proves network access; `git var` proves commit identity. `mm doctor`
checks the complete installed state and `mm selftest` exercises its safeguards.

An absent vault aborts the restore instead of creating an empty one.
