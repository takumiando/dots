#!/usr/bin/env bash

# shellcheck source=config/waybar/scripts/panels.sh
. "$(dirname "$(realpath "$0")")/panels.sh"

show_clock() {
    printf '{"text":"%(%H:%M)T","class":"%s"}\n' -1 "$clock_class"
}

clock_class=none
show_clock

while :; do
    was_visible=false
    while :; do
        # Wake for a notification change or when the next minute starts.
        if read -r -t "$((60 - EPOCHSECONDS % 60))" visible count; then
            if [ "$visible" = true ] && [ "$was_visible" != true ]; then
                select_panel notifications
            fi
            was_visible=$visible
            if [ "$count" -gt 0 ]; then
                clock_class=notification
            else
                clock_class=none
            fi
        elif (( $? <= 128 )); then
            break
        fi
        show_clock
    done < <(swaync-client --subscribe | jq --unbuffered -r '[.visible, .count] | @tsv')

    # Keep showing the time while SwayNC reconnects.
    clock_class=none
    show_clock
    sleep 1
done
