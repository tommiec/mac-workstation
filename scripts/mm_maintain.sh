#!/bin/bash
# =========================================================
# mm_maintain.sh
# Run maintenance now: Homebrew, macOS updates, optional secrets backup
#
# Usage (after installation):
#   mm maintain
#   or
#   bash ~/Repositories/dev/mac-workstation/scripts/mm_maintain.sh
#
# What this script does:
#   - Runs brew doctor
#   - Optionally upgrades outdated Homebrew casks
#   - Detects macOS updates and can open Software Update in System Settings
#   - Optionally backs up SSH, GPG and the git profile in one vault session
#
# Homebrew may ask for your password when a cask upgrade needs it.
# =========================================================

set -o pipefail
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/mm_common.sh"

RUN_LOG="$LOG_DIR/maintain_$(date '+%Y-%m-%d_%H-%M-%S').log"

mkdir -p "$LOG_DIR"
exec > >(tee -a "$RUN_LOG") 2>&1
trap 'record_script_result "mm_maintain.sh" "$?" "$RUN_LOG"' EXIT

notify_user "Mac Manager started" "Maintenance run started."

echo "── 🔍 Mac Manager maintenance ──"

echo
echo "── 🍺 Homebrew ───────────────────────────────────"

# ── Brew doctor ──────────────────────
# brew doctor exits with 0 on a healthy system, otherwise 1.
# We show the full output and log based on the exit code,
# not by grepping the output (more robust across Homebrew text changes).

BREW_DOCTOR_STATUS=0
BREW_DOCTOR_OUT="$(brew doctor 2>&1)" || BREW_DOCTOR_STATUS=$?
echo "$BREW_DOCTOR_OUT" >> "$RUN_LOG"

if [[ "$BREW_DOCTOR_STATUS" -eq 0 ]]; then
    log_ok "brew doctor OK"
else
    log_warn "brew doctor reported warnings — details saved to $RUN_LOG"
    echo "$BREW_DOCTOR_OUT" | grep -E '^(Warning:|Error:)' | head -n 5 | sed 's/^/      /' || true
fi

# ── Homebrew cask upgrades ───────────

run_step "brew update" brew update

OUTDATED_STATUS=0
OUTDATED_CASKS_RAW="$(brew outdated --cask --quiet)" || OUTDATED_STATUS=$?
OUTDATED_CASK_COUNT="$(printf '%s\n' "$OUTDATED_CASKS_RAW" | awk 'NF { count++ } END { print count + 0 }')"

if [[ "$OUTDATED_STATUS" -ne 0 ]]; then
    log_error "Could not check outdated Homebrew casks"
elif [[ "$OUTDATED_CASK_COUNT" -eq 0 ]]; then
    log_ok "No outdated Homebrew casks"
else
    log_info "$OUTDATED_CASK_COUNT Homebrew cask(s) available for upgrade"
    while IFS= read -r cask; do
        [[ -n "$cask" ]] && echo "      - $cask"
    done <<< "$OUTDATED_CASKS_RAW"

    read -r -p "   Upgrade Homebrew casks? (y/N): " confirm_casks

    if [[ "$confirm_casks" =~ ^[Yy]$ ]]; then
        OUTDATED_CASKS=()
        CASK_UPGRADED=0
        CASK_FAILED=0
        CASK_FAILED_NAMES=""
        while IFS= read -r cask; do
            [[ -n "$cask" ]] && OUTDATED_CASKS+=("$cask")
        done <<< "$OUTDATED_CASKS_RAW"

        for cask in "${OUTDATED_CASKS[@]}"; do
            echo "   Upgrading cask: $cask"
            if brew upgrade --cask "$cask"; then
                CASK_UPGRADED=$((CASK_UPGRADED + 1))
            else
                CASK_FAILED=$((CASK_FAILED + 1))
                CASK_FAILED_NAMES="${CASK_FAILED_NAMES:+$CASK_FAILED_NAMES, }$cask"
            fi
        done

        if [[ "$CASK_FAILED" -eq 0 ]]; then
            log_ok "Homebrew casks upgraded ($CASK_UPGRADED)"
        else
            log_error "Homebrew casks: $CASK_UPGRADED upgraded, $CASK_FAILED failed ($CASK_FAILED_NAMES)"
        fi
    else
        log_warn "$OUTDATED_CASK_COUNT Homebrew cask(s) remain outdated (upgrade skipped)"
    fi
fi

# ── macOS updates ────────────────────

echo
echo "── 🍎 macOS updates ──────────────────────────────"

UPDATE_STATUS=0
UPDATES="$(/usr/sbin/softwareupdate --list 2>&1)" || UPDATE_STATUS=$?
echo "$UPDATES" >> "$RUN_LOG"
COUNT="$(count_macos_updates "$UPDATES")"

if [[ "$UPDATE_STATUS" -ne 0 ]]; then
    log_error "macOS update check failed: $UPDATES"
elif [[ "$COUNT" -eq 0 ]]; then
    log_ok "No macOS updates available"
else
    log_warn "$COUNT macOS update(s) available"
    echo "$UPDATES" | awk '/^[[:space:]]*\*/ { sub(/^[[:space:]]*\*[[:space:]]*/, ""); print "      - " $0 }'

    # softwareupdate can show its own password prompt for major and beta
    # upgrades. That prompt is not guaranteed to disable terminal echo, so
    # never collect a macOS password through this script. System Settings uses
    # macOS's protected authentication UI instead.
    read -r -p "   Open Software Update in System Settings now? (y/N): " confirm

    if [[ "$confirm" =~ ^[Yy]$ ]]; then
        if open "x-apple.systempreferences:com.apple.Software-Update-Settings.extension"; then
            log_info "Software Update opened in System Settings; install the update there"
        else
            log_warn "Could not open Software Update; open System Settings manually"
        fi
    else
        log_info "Updates not opened"
    fi
fi

# ── Secrets backup ────────────────────
# mm backup keeps the three independent backup formats, but mounts the vault
# only once. A failure in one section never prevents the others from running.
echo
echo "── 🔐 Secrets backup ─────────────────────────────"

read -r -p "   Back up SSH, GPG and git profile to the encrypted vault? (y/N): " confirm_backup
if [[ "$confirm_backup" =~ ^[Yy]$ ]]; then
    if bash "$SCRIPT_DIR/mm_backup.sh"; then
        log_ok "Secrets backup completed"
    else
        log_error "Secrets backup incomplete"
    fi
else
    log_info "Secrets backup skipped"
fi

notify_user "Mac Manager completed" "Maintenance run finished."

summary_print
exit "$STEP_FAILED"
