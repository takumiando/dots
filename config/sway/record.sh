#!/bin/sh
set -eu

unit=sway-record.service
if [ "$#" -eq 1 ] && [ "$1" = watch ]; then
    script_dir=$(dirname "$(realpath "$0")")
    helper_dir=$script_dir/../waybar/scripts
    # shellcheck source=config/waybar/scripts/native-helper.sh
    if . "$helper_dir/native-helper.sh" &&
        helper=$(build_status_helper "$helper_dir/waybar-status.c") && "$helper" --check; then
        exec "$helper" recording
    fi
    previous=:
    while :; do
        label=$(sh "$0" status) || label=
        if [ "$label" != "$previous" ]; then
            printf '{"text":"%s"}\n' "$label"
            previous=$label
        fi
        sleep 0.5
    done
elif [ "$#" -eq 1 ] && [ "$1" = status ]; then
    pid=$(systemctl --user show "$unit" --property=MainPID --value)
    [ "${pid:-0}" -gt 0 ] || exit 0
    elapsed=$(ps -p "$pid" -o etimes=) || exit 0
    printf 'REC %02d:%02d:%02d\n' \
        "$((elapsed / 3600))" "$((elapsed / 60 % 60))" "$((elapsed % 60))"
    exit 0
elif [ "$#" -ne 0 ]; then
    echo 'Usage: record.sh [watch|status]' >&2
    exit 2
fi

if systemctl --user is-active --quiet "$unit"; then
    exec systemctl --user stop "$unit"
fi

output=$(swaymsg -rt get_workspaces | jq -er '.[] | select(.focused).output')
dir="$HOME/Videos/Screencasts"
mkdir -p "$dir"
exec systemd-run --user --collect --unit="$unit" \
    --property=PartOf=sway-session.target --property=KillSignal=SIGINT --property=KillMode=mixed \
    gpu-screen-recorder -w "$output" -f 60 -a default_output -ac aac -o "$dir/$(date '+%Y-%m-%d_%H-%M-%S-%N').mp4"
