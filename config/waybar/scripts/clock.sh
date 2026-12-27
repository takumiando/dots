#!/usr/bin/env bash

show_clock() {
    printf '{"text":"%(%H:%M)T","class":"%s"}\n' -1 "$clock_class"
}

clock_class=none
show_clock

while :; do
    while :; do
        # Wake for a notification change or when the next minute starts.
        if IFS= read -r -t "$((60 - EPOCHSECONDS % 60))" status; then
            case "$status" in
                *notification) clock_class=notification ;;
                *)             clock_class=none ;;
            esac
        elif (( $? <= 128 )); then
            break
        fi
        show_clock
    done < <(swaync-client --subscribe-waybar | jq --unbuffered -r '.alt // empty')

    # Keep showing the time while SwayNC reconnects.
    clock_class=none
    show_clock
    sleep 1
done
