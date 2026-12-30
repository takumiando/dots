#!/bin/sh
set -eu

target=sway-session.target

idle_error() {
    printf '%s\n' "$1" >&2
    if command -v swaynag >/dev/null 2>&1; then
        swaynag -t error -m "$1" &
    fi
}

start_idle() {
    if ! bash "${XDG_CONFIG_HOME:-$HOME/.config}/sway/lock.sh" --check; then
        idle_error 'Automatic locking requires Hyprlock and a screen-lock PAM policy.'
        return 1
    fi

    # The session target may already have started its own idle manager.
    if systemctl --user --quiet is-active swayidle.service sway-desktop-idle.service; then
        return 0
    fi
    if ! command -v swayidle >/dev/null 2>&1 || ! command -v systemd-inhibit >/dev/null 2>&1; then
        idle_error 'Automatic locking requires swayidle and systemd-inhibit.'
        return 1
    fi

    # Wait off the startup path so failures after exec are reported too.
    if ! systemd-run --user --collect --wait --service-type=exec --unit=sway-desktop-idle.service \
        --property="PartOf=$target" --property=Restart=on-failure --property=RestartSec=1s \
        --setenv="PATH=$PATH" -- systemd-inhibit --what=handle-lid-switch --mode=block \
        --who=swayidle --why='Sway handles lid close' swayidle -w; then
        if systemctl --user --quiet is-active "$target"; then
            idle_error 'Automatic locking failed. Check the user journal for sway-desktop-idle.service.'
        fi
        return 1
    fi
}

start_service() {
    unit=$1
    shift
    if [ "$(systemctl --user show --property=LoadState --value "$unit")" = loaded ]; then
        systemctl --user start "$unit"
    else
        executable=$(command -v "$1") || return 0
        shift
        systemd-run --user --collect --service-type=exec --unit="$unit" \
            --property="PartOf=$target" --setenv="PATH=$PATH" -- "$executable" "$@"
    fi
}

start_polkit() {
    if [ "$(systemctl --user show --property=LoadState --value mate-polkit.service)" = loaded ]; then
        systemctl --user start mate-polkit.service
        return
    fi
    if agent=$(command -v polkit-mate-authentication-agent-1); then
        start_service mate-polkit.service "$agent"
    else
        for agent in /usr/libexec/polkit-mate-authentication-agent-1 \
            /usr/lib/mate-polkit/polkit-mate-authentication-agent-1 \
            /usr/lib/polkit-mate/polkit-mate-authentication-agent-1; do
            if [ -x "$agent" ]; then
                start_service mate-polkit.service "$agent"
                break
            fi
        done
    fi
}

case "${1:-start}" in
    reload-waybar)
        if systemctl --user --quiet is-active waybar.service; then
            exec systemctl --user kill --kill-who=main --signal=USR2 waybar.service
        fi
        # Also support Waybar started from an earlier config or by hand.
        pkill -USR2 -u "$(id -u)" -x 'waybar|\.waybar-wrapped' || [ "$?" -eq 1 ]
        exit
        ;;
    start) ;;
    *) exit 2 ;;
esac

export XDG_CURRENT_DESKTOP="${XDG_CURRENT_DESKTOP:-sway}"
set -- SWAYSOCK WAYLAND_DISPLAY XDG_CURRENT_DESKTOP
if [ -n "${DISPLAY:-}" ]; then
    set -- "$@" DISPLAY
else
    systemctl --user unset-environment DISPLAY
fi
systemctl --user import-environment "$@"
if command -v dbus-update-activation-environment >/dev/null 2>&1; then
    dbus-update-activation-environment "$@" || :
fi

# A concurrent start from a distribution snippet joins the same systemd job.
if ! systemctl --user --quiet is-active "$target"; then
    systemctl --user start "$target"
fi

start_idle &
start_service waybar.service waybar || :
start_service swaync.service swaync || :
start_service fcitx5.service fcitx5 -D || :
start_service swayosd.service swayosd-server || :
start_polkit || :

# Leave shutdown to the distribution when its Sway config already handles it.
if grep -Esq '^[[:space:]]*exec(_always)?[[:space:]].*systemctl[[:space:]].*stop[[:space:]]+sway-session\.target\b' /etc/sway/config.d/*; then
    exit 0
fi
trap 'systemctl --user stop "$target"' EXIT
trap 'exit' HUP INT TERM
# The IPC connection also closes if Sway exits without a shutdown event.
swaymsg -m -t subscribe '["shutdown"]' >/dev/null
