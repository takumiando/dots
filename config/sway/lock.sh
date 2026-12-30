#!/usr/bin/env bash
set -euo pipefail

lock_policy() {
    local service
    for service in hyprlock swaylock; do
        if [[ -r /etc/pam.d/$service ]]; then
            printf '%s\n' "$service"
            return
        fi
        if [[ -r /usr/lib/pam.d/$service ]]; then
            # Hyprlock checks the path before Linux-PAM resolves the service name.
            printf '/usr/lib/pam.d/%s\n' "$service"
            return
        fi
    done
    printf 'An installed Hyprlock or Swaylock PAM service is required.\n' >&2
    return 1
}

if [[ ${1:-} == --check ]]; then
    command -v hyprlock >/dev/null
    lock_policy >/dev/null
    exit
fi

unit=sway-screen-lock.service
if [[ ${1:-} != --notify ]]; then
    # Concurrent requests wait for the same lock to be acquired.
    exec 9>"${XDG_RUNTIME_DIR:?}/sway-screen-lock.start"
    flock 9
    if systemctl --user is-active --quiet "$unit"; then
        exit 0
    fi
    locker=$(realpath -- "$0")
    systemd-run --user --collect --service-type=notify --unit="$unit" \
        --property=PartOf=sway-session.target --property=NotifyAccess=all \
        --property=TimeoutStartSec=4s --setenv="PATH=$PATH" \
        --setenv="WAYLAND_DISPLAY=${WAYLAND_DISPLAY:?}" \
        --setenv="XDG_CONFIG_HOME=${XDG_CONFIG_HOME:-$HOME/.config}" -- bash "$locker" --notify
    exit
fi

config=${XDG_CONFIG_HOME:-$HOME/.config}/hypr/hyprlock.conf
pam=$(lock_policy)
local_config=$(mktemp -- "${XDG_RUNTIME_DIR:?}/hyprlock.XXXXXXXX.conf")
trap 'rm -f -- "$local_config"' EXIT
printf 'source = %s\nauth:pam:module = %s\n' "$config" "$pam" > "$local_config"

# swayidle -w and the lid binding wait for the compositor to acknowledge the lock.
stdbuf -oL -eL hyprlock --config "$local_config" --grace 0 --no-fade-in 2>&1 |
    while IFS= read -r line; do
        printf '%s\n' "$line"
        case $line in
            *onLockLocked*) systemd-notify --ready ;;
        esac
    done
