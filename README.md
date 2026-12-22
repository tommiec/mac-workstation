# mac-workstation

Personal macOS setup for Homebrew tooling, weekly maintenance, diagnostics,
local AI and encrypted recovery backups.

> The `Brewfile` reflects my workstation. Fork the repository and review it
> before using the installer elsewhere. `mm` stands for **Mac Manager**.

## Install

```bash
mkdir -p ~/Repositories/dev
git clone https://github.com/tommiec/mac-workstation.git ~/Repositories/dev/mac-workstation
bash ~/Repositories/dev/mac-workstation/scripts/mm_install.sh
```

Install the Command Line Tools first with `xcode-select --install` if `git` is
not yet available.

`mm install` installs the `Brewfile`, creates `~/.local/bin/mm`, configures Git
hygiene, starts the managed Ollama service and registers weekly maintenance.
It also adds `~/.local/bin` to `PATH` through `~/.zshrc` when needed.

Update the checkout with:

```bash
git -C ~/Repositories/dev/mac-workstation pull --ff-only
```

Script changes are active immediately. Rerun `mm install` only after changing
installer-managed setup such as the `Brewfile`, LaunchAgents or `mm` wrapper.

## Commands

| Command | Purpose |
|---|---|
| `mm maintain` | Check Homebrew and macOS updates and offer a backup |
| `mm backup` | Back up SSH, GPG and Git identity in one vault session |
| `mm restore` | Preview a restore; add `--apply` to write changes |
| `mm doctor` | Audit the installed setup and report drift |
| `mm selftest` | Test Git guards and backup/restore safeguards in a sandbox |
| `mm triage <file>` | Inspect a suspicious file |
| `mm install` | Install or refresh managed setup |
| `mm auto` | Run the non-interactive weekly maintenance now |
| `mm help` | Show command help |

Automatic maintenance runs every Saturday at 02:00 through a user
LaunchAgent. Failures return a nonzero status; informational drift does not.

## Layout

```text
~/Repositories/dev/mac-workstation   source and runtime
~/.local/bin/mm                      CLI entrypoint
~/Library/Logs/mac_manager/          logs and run status
```

GitHub is the canonical source. iCloud Drive is used only for the encrypted
backup vault and an optional Downloads shortcut.

## Maintenance and diagnostics

`mm maintain` refreshes Homebrew, offers optional cask upgrades, checks for
macOS updates and offers `mm backup`. Formulae are upgraded by the weekly
`mm auto` run. macOS updates are opened in System Settings so authentication
never passes through the terminal.

`mm doctor` is read-only. It checks installation drift, Homebrew, Ollama, Git,
SSH hygiene and recent script results, and prints only deviations plus a
summary. `mm doctor --verbose` lists every check and the apps without a
recognised cask. `mm selftest` complements it by proving that safety checks
reject invalid states.

## Ollama

`mm install` manages Ollama through
`~/Library/LaunchAgents/local.mac-manager.ollama.plist` and installs the models
declared in `scripts/mm_common.sh`. Use `mm install --skip-models` to defer the
downloads. The Ollama API has no authentication, so it listens on
`127.0.0.1:11434` only: other devices on the network cannot reach it.
`mm doctor` fails if it is reachable beyond this Mac.

`mm auto` restarts the service after an Ollama upgrade when the running server
and installed CLI differ.

## Git identity and hooks

`mm install` configures shared excludes, managed hooks and
`user.useConfigOnly=true`. Commit identity is selected per forge from:

```text
~/.config/git/git-profile.conf
```

The real profile is machine-local because it contains personal data and forge
URLs. `configs/git-profile.conf.example` documents its format. `mm backup`
stores it in the encrypted vault; `mm restore` retrieves it. Managed hooks
reject unknown remotes, repository-level identity overrides and outgoing
commits with the wrong author. The full local policy lives in
`~/Repositories/GIT.md`.

## File triage

```bash
mm triage ~/Downloads/example.exe
```

The command reports file type and SHA-256, checks VirusTotal when `vt` is
configured, compares extension and magic bytes, and extracts a small set of
useful indicators. It never replaces a full malware-analysis environment.

## Secrets and backups

Keep API keys out of dotfiles. The shared helper can store and retrieve a value
through macOS Keychain:

```bash
source ~/Repositories/dev/mac-workstation/scripts/mm_common.sh
keychain_set "ANTHROPIC_API_KEY"
keychain_get "ANTHROPIC_API_KEY"
```

Recovery material lives in one encrypted sparsebundle:

```text
~/Library/Mobile Documents/com~apple~CloudDocs/Secure Vault/Secrets.sparsebundle
```

`mm backup` mounts it once and writes:

- `ssh-backup/`: a mirror of `~/.ssh`
- `gpg-backup/`: portable exports, a full `~/.gnupg` copy and the 10 most
  recent archives
- `git-profile/`: the machine-local Git identity
- `pem-archive/`: manual storage; created if absent, never synced or restored

Every backup is verified after writing. Files are compared by checksum and
relative path; missing, changed or unexpected payload files fail the run.
Directory metadata and Finder's `.DS_Store` are ignored. GPG verification
covers the snapshot and extracted archive. Each verified section replaces its
predecessor by rename, keeping one `.previous` copy. Restore falls back to it
if interrupted between renames. Backup and restore share a lock on this Mac.
On a new Mac, restore before backing up. Empty SSH selections, loss of all
SSH private keys or GPG secret exports, and invalid Git profiles block the
affected section. A single missing SSH key only gives a warning: it disappears
from `.previous` at the next backup. Leftovers of a run that was killed hard
stay encrypted in the vault and are removed by the next backup.

The vault password is handled by macOS and is never read or logged by the
scripts. After a successful backup, let iCloud Drive finish syncing before
shutting down or editing the vault elsewhere.

Use section flags when needed:

```bash
mm backup --ssh
mm backup --gpg
mm backup --git-profile
```

## Restore

`mm restore` is a dry run by default. For a complete recovery procedure, see
[Restore on a new Mac](docs/restore.md).

```bash
mm restore
mm restore --apply
```

For an urgent SSH-only restore before installing everything:

```bash
bash ~/Repositories/dev/mac-workstation/scripts/mm_restore.sh --ssh
bash ~/Repositories/dev/mac-workstation/scripts/mm_restore.sh --ssh --apply
```

## Downloads and iCloud Drive

`~/Downloads` remains local for browsers and AirDrop. When iCloud Drive exists,
`mm install` creates `~/Downloads/iCloud Downloads` as a symlink to iCloud
Drive's `Downloads` folder without replacing an existing entry. Cleanup tools
that follow symlinks, such as `find -L`, can cross into iCloud Drive.

## License

MIT — Thomas Coppens

## AI usage

AI was used extensively to design and write the shell scripts, analyze errors,
suggest improvements and help structure the documentation. I defined the
requirements, reviewed the changes, tested the resulting workflows and remain
responsible for the project and its maintenance.
## Local MySQL for development

With Docker Desktop running, open a terminal in the repository:

```sh
cd mysql
# First setup only. Keep this file when restarting the database.
(umask 077; set -C; printf 'MYSQL_ROOT_PASSWORD=%s\n' "$(openssl rand -hex 24)" > .env)
docker compose up -d
```

In MySQL Workbench choose **Standard TCP/IP**, host `127.0.0.1`, port `3306`,
user `root` and schema `dev`. The password is in `mysql/.env`.
MySQL restarts with Docker Desktop unless manually stopped. To start both at
login, enable Docker Desktop as a macOS login item.
Use `docker compose stop` to stop MySQL. The named volume retains your data;
`docker compose down -v` deletes it.
