#!/bin/sh
set -eu

build_controls_plugin() (
    dir=$(dirname "$(realpath "$0")")
    # shellcheck source=config/waybar/scripts/native-helper.sh
    . "$dir/native-helper.sh"
    rofi=$(realpath "$(command -v rofi)") || exit 1
    plugin_dir=
    if flags=$(pkg-config --cflags rofi gio-2.0 cairo 2>/dev/null); then
        # shellcheck disable=SC2086
        set -- $flags
    else
        # Look up the cached plugin before searching the Nix store for headers.
        compiler=$(realpath "$(command -v cc)") || exit 1
        key=$({ sha256sum "$dir/controls.c"; printf '%s\n' "$rofi" "$compiler"; } | sha256sum) || exit 1
        plugin_dir=${XDG_CACHE_HOME:-$HOME/.cache}/waybar/controls-rofi-${key%% *}.d
        if [ -x "$plugin_dir/controls.so" ]; then
            printf '%s\n' "$plugin_dir"
            exit 0
        fi

        # NixOS keeps Rofi's headers with the binary, GLib and Cairo in dev outputs.
        set -- /nix/store/*-glib-*-dev/lib/pkgconfig/glib-2.0.pc
        [ -f "$1" ] || exit 1
        glib=${1%/lib/pkgconfig/*}
        runtime=$(sed -n 's/^prefix=//p' "$1")
        set -- /nix/store/*-cairo-*-dev/include/cairo/cairo.h
        set -- -I"${rofi%/bin/*}/include" -I"$glib/include/glib-2.0" \
            -I"$runtime/lib/glib-2.0/include" -I"${1%/*}"
    fi
    plugin=$(native_runtime="$rofi" build_native_helper "$dir/controls.c" -shared -fPIC "$@") || exit 1
    plugin_dir=${plugin_dir:-$plugin.d}
    mkdir -p "$plugin_dir" || exit 1
    if [ ! -x "$plugin_dir/controls.so" ]; then
        ln -sfnT "$plugin" "$plugin_dir/controls.so" || exit 1
    fi
    printf '%s\n' "$plugin_dir"
)

case "${1:-}" in
--menu|--connections) ;;
*)
    # shellcheck source=config/waybar/scripts/panels.sh
    . "$(dirname "$(realpath "$0")")/panels.sh"
    select_panel controls || exit 0

    read -r WAYBAR_CPU_START < /proc/stat
    export WAYBAR_CPU_START
    if plugin_dir=$(build_controls_plugin); then
        export WAYBAR_CONTROLS_SCRIPT="$0"
        export ROFI_PLUGIN_PATH="$plugin_dir"
        WAYBAR_INITIAL_BACKLIGHT=$(brightnessctl -c backlight -m 2>/dev/null) || WAYBAR_INITIAL_BACKLIGHT=
        export WAYBAR_INITIAL_BACKLIGHT
        panel=${WAYBAR_INITIAL_BACKLIGHT%%,*}
        if [ -n "$panel" ]; then
            export WAYBAR_BACKLIGHT="/sys/class/backlight/$panel/brightness"
        fi
        set -- -show livecontrols -modes livecontrols -kb-custom-2 Right -me-accept-custom MouseSecondary
    else
        set -- -show controls -modes "controls:sh \"$0\" --menu" -kb-custom-2 Right,MouseSecondary
    fi
    exec rofi -pid "$XDG_RUNTIME_DIR/waybar-controls.pid" "$@" \
        -click-to-exit -hover-select -me-select-entry '' -me-accept-entry MousePrimary \
        -kb-move-char-back '' -kb-move-char-forward '' -ml-row-up '' -ml-row-down '' \
        -kb-cancel Escape,Control+g,Control+bracketleft \
        -kb-custom-1 Left -theme-str '
        * { font: "JetBrainsMono Nerd Font Mono 13px"; }
        window {
            location: northeast; anchor: northeast; y-offset: 0px;
            width: calc(37ch + 64px); padding: 16px 32px; children: [listview];
        }
        listview { layout: vertical; flow: horizontal; columns: 3; margin: 0px -11ch 0px 0px; spacing: 0px; }
        element { padding: 12px 0px; }
        element selected { text-color: @foreground; }
        element-text { vertical-align: 0.5; }
    '
    ;;
esac

launch() {
    app=$1
    shift
    ghostty --class="com.mitchellh.ghostty.$app" --title="$app" \
        --quit-after-last-window-closed=true "$@" >/dev/null &
    exit 0
}

cell() {
    printf '%s\000info\037%s\n' "${1:- }" "$2"
}

# Flow ASCII text across the two adjacent 16ch cells.
wide_value() {
    prefix=$(printf '%.16s' "$1")
    cell "$prefix" "$2"
    cell "${1#"$prefix"}" "$2"
}

network() {
    dev=$({ ip -j route show default; ip -j -6 route show default; } |
        jq -rs 'map(min_by(.metric // 0)) | .[0].dev // .[1].dev // empty')
    addr=offline
    if [ -n "$dev" ]; then
        wifi=$(nmcli -e no -g IN-USE,SIGNAL,SSID device wifi list ifname "$dev" --rescan no 2>/dev/null |
            sed -n 's/^\*://p' | LC_ALL=C tr -d '[:cntrl:]')
        if [ -n "$wifi" ]; then
            # Keep 2ch clear before the signal in the next 16ch cell.
            ssid=${wifi#*:}
            if [ "$(printf '%s' "$ssid" | wc -L)" -gt 14 ]; then
                ssid="$(printf '%s' "$ssid" | fold -w 13 | head -n 1)…"
            fi
            cell Wi-Fi Network
            cell "$(printf '%s' "$ssid" | jq -Rr @html)" Network
            cell "${wifi%%:*}%" Network
            return
        fi
        addr=$(ip -j address show dev "$dev" scope global |
            jq -r '[.[].addr_info[] | select(.local)] | sort_by(.family) | .[0].local // "offline"')
    fi
    if [ "$addr" = offline ]; then
        cell Network Network
    else
        cell Ethernet Network
    fi
    wide_value "$addr" Network
}

bluetooth() {
    busctl --system --json=short call org.bluez / org.freedesktop.DBus.ObjectManager GetManagedObjects 2>/dev/null |
        jq -r '.data[0] | if any(.[]; .["org.bluez.Adapter1"].Powered.data) then
            [.[] | select(.["org.bluez.Device1"].Connected.data)] | length |
            if . == 1 then "1 device" else "\(.) devices" end
        else "off" end'
}

system_usage() {
    # Keep the last CPU counters in this Rofi session, without a polling daemon.
    read -r cpu < /proc/stat
    printf '\000data\037%s\n' "$cpu"
    usage=$(printf '%s\n%s\n' "${ROFI_DATA:-${WAYBAR_CPU_START:-}}" "$cpu" | awk '
        /^cpu / {
            busy = $2 + $3 + $4 + $7 + $8 + $9
            total = busy + $5 + $6
            if (NR == 1) { old_busy = busy; old_total = total }
        }
        /^MemTotal:/ { mem = $2 }
        /^MemAvailable:/ {
            elapsed = total - old_total
            load = elapsed > 0 ? (busy - old_busy) * 100 / elapsed : 0
            printf "CPU %.0f%%  MEM %.0f%%", load, (mem - $2) * 100 / mem
            exit
        }
    ' - /proc/meminfo)
    cell System System
    wide_value "$usage" System
}

meter() {
    cell "$1" "$1"
    # At 2pt, 60 spaces give a continuous 120 × 4px track in JetBrains Mono.
    status=${2:-"0 n/a"}
    level=${status% *}
    [ "$level" -le 60 ] || level=60
    bar=$(printf '<span size="2pt" background="%s">%*s<span background_alpha="25%%">%*s</span></span>' \
        "$foreground" "$level" "" "$((60 - level))" "")
    cell "$bar" "$1-bar"
    cell "${status#* }" "$3"
}

audio() {
    status=$(LC_ALL=C wpctl get-volume "$2" 2>/dev/null | awk '
        /^Volume:/ {
            printf "%d %s", int($2 * 60 + 0.5), /MUTED/ ? "muted" : sprintf("%.0f%%", $2 * 100)
        }
    ')
    meter "$1" "$status" "$1-mute"
}

brightness() {
    if [ "$retv" -eq 0 ] && [ "${WAYBAR_INITIAL_BACKLIGHT+x}" ]; then
        printf '%s\n' "$WAYBAR_INITIAL_BACKLIGHT"
    else
        brightnessctl -c backlight -m 2>/dev/null
    fi | awk -F, '
        $2 == "backlight" && $5 > 0 { printf "%d %s", int($3 * 60 / $5 + 0.5), $4; exit }
    '
}

refresh_connections() (
    cache_dir=$1
    network > "$cache_dir/connections.new" &
    network_pid=$!
    cell Bluetooth Bluetooth > "$cache_dir/bluetooth.new"
    cell "$(bluetooth)" Bluetooth >> "$cache_dir/bluetooth.new"
    cell '' Bluetooth >> "$cache_dir/bluetooth.new"
    wait "$network_pid"
    cat "$cache_dir/bluetooth.new" >> "$cache_dir/connections.new"
    if ! cmp -s "$cache_dir/connections.new" "$cache_dir/connections"; then
        mv -f "$cache_dir/connections.new" "$cache_dir/connections"
        printf 'changed\n'
    fi
)

if [ "$1" = --connections ]; then
    refresh_connections "$2"
    exit
fi

# Refresh bits shared with controls.c. Rofi's custom return codes start at 10.
update_system=1
update_volume=2
update_mic=4
update_brightness=8
retv=${ROFI_RETV:-0}
update=0
if [ "$retv" -gt 12 ]; then
    update=$((retv - 12))
fi

theme=${XDG_CONFIG_HOME:-"$HOME/.config"}/sway/theme
case "$retv:${ROFI_INFO:-}" in
    1:Network)     launch wifitui -e wifitui --theme="$theme.wifitui.toml" ;;
    1:Bluetooth)   launch bluetui --config-file="$theme.bluetui.ghostty" -e bluetui ;;
    1:System)      launch htop -e htop ;;
    1:Volume)      launch wiremix -e wiremix --tab output ;;
    1:Mic)         launch wiremix -e wiremix --tab input ;;
    1:Volume-mute) swayosd-client --output-volume mute-toggle; update=$update_volume ;;
    1:Mic-mute)    swayosd-client --input-volume mute-toggle; update=$update_mic ;;
    1:Volume-bar|10:Volume-bar) swayosd-client --output-volume=-5; update=$update_volume ;;
    1:Mic-bar|10:Mic-bar)       swayosd-client --input-volume=-5; update=$update_mic ;;
    11:Volume-bar)    swayosd-client --output-volume +5; update=$update_volume ;;
    11:Mic-bar)       swayosd-client --input-volume +5; update=$update_mic ;;
    1:Brightness-bar|10:Brightness-bar) swayosd-client --brightness=-5; update=$update_brightness ;;
    11:Brightness-bar) swayosd-client --brightness +5; update=$update_brightness ;;
esac

if [ "${2:-}" = --cache-dir ]; then
    cache_dir=$3
else
    cache_dir=$(mktemp -d)
    trap 'rm -rf -- "$cache_dir"' EXIT
fi

jobs=
if [ ! -f "$cache_dir/system" ]; then
    update=$((update_system | update_volume | update_mic | update_brightness))
    refresh_connections "$cache_dir" >/dev/null &
    jobs=$!
fi
if [ "$((update & (update_volume | update_mic | update_brightness)))" -ne 0 ]; then
    foreground=$(sed -n 's/^ *foreground: \(#[0-9a-fA-F]*\);/\1/p' "$theme.rasi")
fi
if [ "$((update & update_volume))" -ne 0 ]; then
    audio Volume @DEFAULT_AUDIO_SINK@ > "$cache_dir/volume" &
    jobs="$jobs $!"
fi
if [ "$((update & update_mic))" -ne 0 ]; then
    audio Mic @DEFAULT_AUDIO_SOURCE@ > "$cache_dir/mic" &
    jobs="$jobs $!"
fi
if [ "$((update & update_brightness))" -ne 0 ]; then
    backlight=$(brightness)
    if [ -n "$backlight" ]; then
        meter Brightness "$backlight" Brightness > "$cache_dir/brightness"
    else
        : > "$cache_dir/brightness"
    fi
fi
if [ "$((update & update_system))" -ne 0 ]; then
    system_usage > "$cache_dir/system"
fi
for job in $jobs; do
    wait "$job"
done

printf '\000markup-rows\037true\n\000no-custom\037true\n\000keep-selection\037true\n\000use-hot-keys\037true\n'
lines=5
[ ! -s "$cache_dir/brightness" ] || lines=6
printf '\000theme\037listview { lines: %d; }\n' "$lines"

cat "$cache_dir/connections" "$cache_dir/system" "$cache_dir/volume" "$cache_dir/mic" "$cache_dir/brightness"
