#!/bin/sh
set -eu

if [ "${1:-}" != "--month" ]; then
    # shellcheck source=config/waybar/scripts/panels.sh
    . "$(dirname "$(realpath "$0")")/panels.sh"
    select_panel calendar || exit 0

    exec rofi -pid "$XDG_RUNTIME_DIR/waybar-calendar.pid" -show calendar -modes "calendar:sh \"$0\" --month" \
        -click-to-exit -me-select-entry '' -me-accept-entry MousePrimary -theme-str '
        * { font: "JetBrainsMono Nerd Font Mono 13px"; }
        window { children: [mainbox]; location: northeast; anchor: northeast; width: 360px; y-offset: 0px; padding: 12px 12px 30px; }
        mainbox { children: [listview, message]; spacing: 10px; }
        listview { layout: vertical; columns: 3; lines: 1; spacing: 0px; }
        element selected { text-color: @foreground; }
        element-text, textbox { horizontal-align: 0.5; }
    '
fi

today=$(date +%F)
current_month=${today%-*}-01
month=${ROFI_INFO:-$current_month}
highlight=
day=${today##*-}
day=${day#0}
if [ "$month" = "$current_month" ]; then
    theme=${XDG_CONFIG_HOME:-"$HOME/.config"}/sway/theme.rasi
    accent=$(sed -n 's/^ *accent: \(#[0-9a-fA-F]\{6\}\);/\1/p' "$theme")
    if [ -n "$accent" ]; then
        highlight="<span foreground=\"$accent\">$day</span>"
    fi
fi

# Rofi script headers occupy one line. Pango expands the embedded line breaks.
printf '\000message\037'
LC_ALL=C cal --color=never "$month" | awk -v day="$day" -v highlight="$highlight" '
    NR > 1 && NF {
        if (NR > 2) printf "&#10;&#10;"
        for (column = 0; column < 7; column++) {
            cell = substr($0, 3 * column + 1, 2)
            if (highlight && cell + 0 == day) sub(/[0-9]+/, highlight, cell)
            printf "%s%s", (column ? "    " : ""), cell
        }
    }
    END { print "" }
'
printf '\000no-custom\037true\n'
printf '<\000info\037%s\n' "$(date -d "$month -1 month" +%F)"
printf '%s\000info\037%s\n' "$(LC_ALL=C date -d "$month" '+%B %Y')" "$current_month"
printf '>\000info\037%s\n' "$(date -d "$month +1 month" +%F)"
