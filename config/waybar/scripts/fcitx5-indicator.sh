#!/bin/sh

script_dir=$(dirname "$(realpath "$0")")
# shellcheck source=config/waybar/scripts/native-helper.sh
if . "$script_dir/native-helper.sh" &&
    helper=$(build_status_helper "$script_dir/waybar-status.c") && "$helper" --check; then
    exec "$helper" fcitx
fi

previous_name=
have_output=0
while :; do
    name=$(fcitx5-remote -n 2>/dev/null) || name=
    if [ "$have_output" -eq 0 ] || [ "$name" != "$previous_name" ]; then
        case "$name" in
            mozc)       label=あ ;;
            keyboard-*) label=A ;;
            '')         label='?' ;;
            *)          label=$name ;;
        esac
        jq -cn --arg text "$label" --arg name "$name" \
            '{text: $text, class: $name, tooltip: (if $name == "" then "Fcitx5: Unable to get status" else "Fcitx5: " + $name end)}'
        previous_name=$name
        have_output=1
    fi
    sleep 0.25
done
