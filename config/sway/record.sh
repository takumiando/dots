#!/bin/sh
set -eu

unit=sway-record.service
if systemctl --user is-active --quiet "$unit"; then
    exec systemctl --user stop "$unit"
fi

output=$(swaymsg -rt get_workspaces | jq -er '.[] | select(.focused).output')
dir="$HOME/Videos/Screencasts"
mkdir -p "$dir"
exec systemd-run --user --collect --unit="$unit" \
    --property=PartOf=sway-session.target --property=KillSignal=SIGINT --property=KillMode=mixed \
    gpu-screen-recorder -w "$output" -f 60 -o "$dir/$(date '+%Y-%m-%d_%H-%M-%S-%N').mp4"
