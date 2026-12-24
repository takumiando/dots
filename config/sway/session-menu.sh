#!/bin/sh
set -eu

choice=$(printf '%s\n' Logout Reboot Poweroff | rofi -dmenu -no-custom \
    -no-auto-select -click-to-exit -me-select-entry '' -me-accept-entry MousePrimary \
    -theme-str '
        window {
            location: center; anchor: center; y-offset: 0px;
            width: 40ch; padding: 24px 30px;
            children: [listview];
        }
        listview { lines: 3; spacing: 3ch; }
        element { children: [textbox-marker, element-text]; spacing: 1ch; }
        textbox-marker { content: ">"; expand: false; text-color: transparent; }
        textbox-marker selected { text-color: @accent; }
    ') || exit 0

case "$choice" in
    Logout)   exec swaymsg exit ;;
    Reboot)   exec systemctl reboot ;;
    Poweroff) exec systemctl poweroff ;;
esac
