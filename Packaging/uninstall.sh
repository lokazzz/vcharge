#!/bin/bash
# VibeCharge uninstaller. Self-contained: needs neither the repository nor Config/Local.xcconfig.
# Shipped inside the app as VibeCharge.app/Contents/Resources/uninstall.sh.
#
#   sudo /Applications/VibeCharge.app/Contents/Resources/uninstall.sh [options]
#
#   --keep-settings   keep /Library/Application Support/VibeCharge (settings, history)
#   --keep-app        keep VibeCharge.app and the vcharge symlink (used by the Homebrew cask,
#                     which removes those itself)
#   --label <label>   daemon label to remove (default: discovered; see below)
#   --app <path>      app bundle (default: /Applications/VibeCharge.app)
#   --dry-run         print every step without changing anything (works without root)
#   -y, --yes         accepted for scripts; the uninstaller never prompts
#
# Order (PID §8.1, §8.4): restore defaults FIRST, then remove the daemon, then files.
#   1. ask the running daemon to restore defaults: SIGTERM (it clears charge-inhibit / adapter-disable
#      and exits), wait for that process to exit
#   2. launchctl bootout (stops KeepAlive restarts; its SIGTERM is again a full restore)
#   3. unregister the SMAppService registration, if the daemon was registered that way
#   4. remove the LaunchDaemon plist, the app, the /usr/local/bin/vcharge symlink, the log
#   5. remove settings unless --keep-settings
# Every step is idempotent: running the uninstaller twice is safe.
#
# Daemon labels are discovered from: --label, $VCHARGE_DAEMON_LABEL, the label baked into this copy
# at build time, *.vibecharge.daemon.plist in /Library/LaunchDaemons, and the plists embedded in the app.
set -uo pipefail

VC_BAKED_LABEL=""   # replaced by build-app.sh with "<prefix>.vibecharge.daemon"

ORIG_ARGS="$*"
KEEP_SETTINGS=0
KEEP_APP=0
DRY_RUN=0
LABEL_ARG="${VCHARGE_DAEMON_LABEL:-}"
APP="/Applications/VibeCharge.app"
SUPPORT_DIR="/Library/Application Support/VibeCharge"
CLI_LINKS=("/usr/local/bin/vcharge" "/opt/homebrew/bin/vcharge")
LOG_FILES=("/var/log/vchargd.log")
LAUNCHCTL="${VC_LAUNCHCTL:-/bin/launchctl}"   # override only for testing

while [[ $# -gt 0 ]]; do
    case "$1" in
        --keep-settings) KEEP_SETTINGS=1 ;;
        --keep-app) KEEP_APP=1 ;;
        --label) LABEL_ARG="${2:?--label needs a value}"; shift ;;
        --app) APP="${2:?--app needs a value}"; shift ;;
        --dry-run) DRY_RUN=1 ;;
        -y|--yes) ;;
        -h|--help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 0 ;;
        *) echo "error: unknown option: $1 (see --help)" >&2; exit 2 ;;
    esac
    shift
done

step() { printf '==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
run() {
    local q; q="$(printf '%q ' "$@")"
    if [[ $DRY_RUN == 1 ]]; then printf '    [dry-run] %s\n' "${q% }"; return 0; fi
    printf '    + %s\n' "${q% }"
    "$@"
}

if [[ $EUID -ne 0 ]]; then
    if [[ $DRY_RUN == 1 ]]; then
        echo "note: not root; dry-run only shows what would happen." >&2
    else
        cat >&2 <<EOF
error: the uninstaller must run as root, because it stops a system LaunchDaemon and removes files
       in /Library and /Applications. Run:
           sudo "$0" $ORIG_ARGS
       Over SSH: ssh <host> sudo /Applications/VibeCharge.app/Contents/Resources/uninstall.sh
       Preview without changes: "$0" --dry-run
EOF
        exit 4
    fi
fi

# ---------------------------------------------------------------------------------------------
# Discover labels.
LABELS=()
add_label() {
    local l="$1" x
    [[ -n "$l" ]] || return 0
    [[ "$l" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || { echo "warning: ignoring invalid label '$l'" >&2; return 0; }
    for x in "${LABELS[@]+"${LABELS[@]}"}"; do [[ "$x" == "$l" ]] && return 0; done
    LABELS+=("$l")
}
add_label "$LABEL_ARG"
add_label "$VC_BAKED_LABEL"
for p in /Library/LaunchDaemons/*.vibecharge.daemon.plist "$APP"/Contents/Library/LaunchDaemons/*.vibecharge.daemon.plist; do
    [[ -e "$p" ]] || continue
    f="$(basename "$p")"; add_label "${f%.plist}"
done
if [[ -n "$LABEL_ARG" ]]; then
    # An explicit label replaces discovery (validated: it ends up in paths removed as root).
    [[ "$LABEL_ARG" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || { echo "error: invalid label '$LABEL_ARG'" >&2; exit 2; }
    LABELS=("$LABEL_ARG")
fi

step "VibeCharge uninstaller$( [[ $DRY_RUN == 1 ]] && echo ' (dry run)')"
if [[ ${#LABELS[@]} -eq 0 ]]; then
    info "no VibeCharge daemon label found (nothing installed, or pass --label <prefix>.vibecharge.daemon)"
else
    info "daemon label(s): ${LABELS[*]}"
fi

# ---------------------------------------------------------------------------------------------
daemon_pid() {  # prints the PID of the running job, if any
    "$LAUNCHCTL" print "system/$1" 2>/dev/null | awk '$1 == "pid" && $2 == "=" { print $3; exit }'
}
wait_for_exit() {  # wait_for_exit <pid> <seconds>
    local pid="$1" i
    for ((i = 0; i < $2 * 2; i++)); do
        kill -0 "$pid" 2>/dev/null || return 0
        sleep 0.5
    done
    return 1
}
SMAPPSERVICE_LABELS=()

for LABEL in "${LABELS[@]+"${LABELS[@]}"}"; do
    step "[$LABEL] restore defaults (SIGTERM to the daemon)"
    if ! "$LAUNCHCTL" print "system/$LABEL" >/dev/null 2>&1; then
        info "not loaded; nothing to stop"
    else
        # Loaded without a classic plist but with one embedded in the app → registered via SMAppService.
        if [[ ! -e "/Library/LaunchDaemons/$LABEL.plist" && -e "$APP/Contents/Library/LaunchDaemons/$LABEL.plist" ]]; then
            SMAPPSERVICE_LABELS+=("$LABEL")
        fi
        pid="$(daemon_pid "$LABEL")"
        if [[ -z "$pid" ]]; then
            info "loaded but not running"
        else
            # First ask the daemon to undo persistent hardware state too (e.g. the Intel BCLM limit, PID §8.4).
            RESET_OK=0
            if [[ -x "$APP/Contents/MacOS/vcharge" ]]; then
                if run /usr/bin/env VCHARGE_MACH_SERVICE="$LABEL" "$APP/Contents/MacOS/vcharge" daemon reset-hardware; then
                    RESET_OK=1
                else
                    info "warning: reset-hardware failed; continuing with SIGTERM"
                fi
            fi
            if [[ $RESET_OK == 1 ]]; then
                # Reset done and control suspended. A SIGTERM here would let KeepAlive respawn a daemon that
                # re-applies the policy before bootout, so go straight to bootout.
                info "hardware reset done; stopping the daemon with bootout"
            else
                # The daemon traps SIGTERM, clears charge-inhibit/adapter-disable and exits (PID §8.1).
                run "$LAUNCHCTL" kill TERM "system/$LABEL"
                if [[ $DRY_RUN == 1 ]]; then
                    info "[dry-run] would wait up to 30 s for PID $pid to exit"
                elif wait_for_exit "$pid" 30; then
                    info "daemon (PID $pid) restored defaults and exited"
                else
                    info "warning: PID $pid still running after 30 s; bootout will send SIGTERM again, then SIGKILL"
                fi
            fi
        fi
    fi

    step "[$LABEL] remove from launchd (bootout)"
    # KeepAlive may already have restarted it; bootout's SIGTERM is again a full restore, and
    # launchd waits ExitTimeOut (30 s) before SIGKILL.
    if "$LAUNCHCTL" print "system/$LABEL" >/dev/null 2>&1; then
        run "$LAUNCHCTL" bootout "system/$LABEL" || info "warning: bootout returned an error"
        if [[ $DRY_RUN != 1 ]]; then
            for _ in 1 2 3 4 5 6 7 8 9 10; do
                "$LAUNCHCTL" print "system/$LABEL" >/dev/null 2>&1 || break
                sleep 1
            done
            if "$LAUNCHCTL" print "system/$LABEL" >/dev/null 2>&1; then
                info "warning: system/$LABEL is still loaded"
            else
                info "unloaded"
            fi
        fi
    else
        info "not loaded"
    fi

    step "[$LABEL] remove LaunchDaemon plist"
    if [[ -e "/Library/LaunchDaemons/$LABEL.plist" ]]; then
        run rm -f "/Library/LaunchDaemons/$LABEL.plist"
    else
        info "/Library/LaunchDaemons/$LABEL.plist not present"
    fi
done

# ---------------------------------------------------------------------------------------------
step "unregister SMAppService (Login Items → Allow in the Background)"
if [[ ${#SMAPPSERVICE_LABELS[@]} -eq 0 ]]; then
    info "no SMAppService-managed daemon was loaded"
elif [[ ! -x "$APP/Contents/MacOS/VibeChargeApp" ]]; then
    info "app not found; the stale Login Items entry disappears once the app is gone (or on next login)"
else
    # SMAppService.unregister() must be called by the app that registered it, in the user session.
    console_user="$(/usr/bin/stat -f %Su /dev/console 2>/dev/null || true)"
    if [[ -z "$console_user" || "$console_user" == root || "$console_user" == loginwindow ]]; then
        info "no user logged in at the console (headless); skipping. The daemon is already booted out;"
        info "the stale Login Items entry is harmless and disappears once the app is removed."
    else
        console_uid="$(/usr/bin/id -u "$console_user")"
        if [[ $DRY_RUN == 1 ]]; then
            run "$LAUNCHCTL" asuser "$console_uid" /usr/bin/sudo -u "$console_user" "$APP/Contents/MacOS/VibeChargeApp" --unregister-daemon
        else
            info "+ VibeChargeApp --unregister-daemon (as $console_user, 15 s timeout)"
            "$LAUNCHCTL" asuser "$console_uid" /usr/bin/sudo -u "$console_user" \
                "$APP/Contents/MacOS/VibeChargeApp" --unregister-daemon >/dev/null 2>&1 &
            upid=$!
            if wait_for_exit "$upid" 15; then
                wait "$upid" && info "unregistered" || info "warning: unregister returned an error (continuing)"
            else
                kill "$upid" 2>/dev/null; info "warning: unregister timed out (continuing)"
            fi
        fi
    fi
fi

# ---------------------------------------------------------------------------------------------
step "quit the menu bar app"
if /usr/bin/pgrep -qx VibeChargeApp 2>/dev/null; then
    run /usr/bin/pkill -TERM -x VibeChargeApp || true
else
    info "not running"
fi

step "remove CLI symlink(s)"
if [[ $KEEP_APP == 1 ]]; then
    info "kept (--keep-app)"
else
    for link in "${CLI_LINKS[@]}"; do
        if [[ -L "$link" ]]; then
            target="$(/usr/bin/readlink "$link")"
            case "$target" in
                *VibeCharge.app/Contents/*) run rm -f "$link" ;;
                *) info "$link points to $target (not ours); left alone" ;;
            esac
        elif [[ -e "$link" ]]; then
            info "$link is not a symlink (not ours); left alone"
        else
            info "$link not present"
        fi
    done
fi

step "remove app"
if [[ $KEEP_APP == 1 ]]; then
    info "kept (--keep-app)"
elif [[ -d "$APP" ]]; then
    run rm -rf "$APP"
else
    info "$APP not present"
fi

step "forget installer receipt"
RECEIPTS="$(/usr/sbin/pkgutil --pkgs 2>/dev/null | /usr/bin/grep '\.vibecharge\.pkg$' || true)"
if [[ -n "$RECEIPTS" ]]; then
    for r in $RECEIPTS; do
        run /usr/sbin/pkgutil --forget "$r" || true
    done
else
    info "no package receipt"
fi

step "remove logs"
for f in "${LOG_FILES[@]}"; do
    if [[ -e "$f" ]]; then run rm -f "$f"; else info "$f not present"; fi
done

step "remove settings and history"
if [[ $KEEP_SETTINGS == 1 ]]; then
    info "kept: $SUPPORT_DIR (--keep-settings)"
elif [[ -d "$SUPPORT_DIR" ]]; then
    run rm -rf "$SUPPORT_DIR"
else
    info "$SUPPORT_DIR not present"
fi

step "done$( [[ $DRY_RUN == 1 ]] && echo ' (dry run; nothing was changed)')"
info "Per-user files (if any) remain in ~/Library/Preferences and ~/Library/Application Support/VibeCharge."
exit 0
