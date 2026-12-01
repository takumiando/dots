#!/bin/sh
set -eu

case ${1-} in
output)
    output=$(swaymsg -rt get_workspaces | jq -er '.[] | select(.focused).output')
    set -- -o "$output"
    ;;
region)
    geometry=$(slurp -d -w 1 -b '#00000099' -c '#ffffffff' -s '#00000000' </dev/null) || exit 0
    set -- -g "$geometry"
    ;;
window)
    windows=$(swaymsg -rt get_tree | jq -r '
        .. | objects | select(.pid? and .visible? == true) | .rect
        | "\(.x),\(.y) \(.width)x\(.height)"')
    [ -n "$windows" ] || exit 0
    geometry=$(printf '%s\n' "$windows" |
        flock -n "$XDG_RUNTIME_DIR/screenshot-window.lock" \
        slurp -r -b '#00000099' -B '#00000099' -s '#00000000') || exit 0
    set -- -g "$geometry"
    ;;
*)
    echo 'Usage: screenshot.sh output|region|window' >&2
    exit 2
    ;;
esac

dir="$HOME/Pictures/Screenshots"
mkdir -p "$dir"
file="$dir/Screenshot from $(date '+%Y-%m-%d %H-%M-%S-%N').png"
grim "$@" "$file"
wl-copy --type image/png < "$file"
swayosd-client --custom-icon camera-photo-symbolic --custom-message 'Screenshot saved' || :
