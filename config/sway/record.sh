#!/bin/sh
set -eu

unit=sway-record.service
if [ "${1:-}" = status ]; then
    pid=$(systemctl --user show "$unit" --property=MainPID --value)
    [ "${pid:-0}" -gt 0 ] || exit 0
    elapsed=$(ps -p "$pid" -o etimes=) || exit 0
    printf 'REC %02d:%02d:%02d\n' \
        "$((elapsed / 3600))" "$((elapsed / 60 % 60))" "$((elapsed % 60))"
    exit 0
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
