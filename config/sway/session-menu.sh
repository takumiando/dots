#!/bin/sh
set -eu

choice=$(printf '%s\n' Logout Reboot Poweroff | rofi -dmenu -no-custom \
    -no-auto-select -click-to-exit -me-select-entry '' -me-accept-entry MousePrimary \
    -theme-str '
        * { background-color: @accent; text-color: @on-accent; border-radius: 0px; }
        window {
            location: center; anchor: center; y-offset: 0px;
            width: 216px; height: 216px; padding: 24px;
            children: [listview];
        }
        listview { layout: vertical; columns: 1; lines: 3; spacing: 6px; }
        element { padding: 16px 0px; }
        element selected { background-color: @on-accent; text-color: @accent; }
        element-text { background-color: inherit; text-color: inherit; horizontal-align: 0.5; }
    ') || exit 0

case "$choice" in
    Logout)   exec swaymsg exit ;;
    Reboot)   exec systemctl reboot ;;
    Poweroff) exec systemctl poweroff ;;
esac
