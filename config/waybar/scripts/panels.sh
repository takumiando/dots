#!/bin/sh

# Rofi locks each PID file while its panel is open. Ignore stale files.
select_panel() {
    for panel in controls calendar; do
        if pkill -INT -L -F "${XDG_RUNTIME_DIR:?}/waybar-$panel.pid" 2>/dev/null; then
            [ "$panel" != "$1" ] || return 1
        fi
    done
    if [ "$1" != notifications ]; then
        swaync-client --close-panel --skip-wait >/dev/null 2>&1 || :
    fi
}
