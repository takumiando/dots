#!/bin/sh
set -eu

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export PATH="$tmp:$PATH"
export XDG_CONFIG_HOME="$tmp"
mkdir "$tmp/sway"
echo '    foreground: #ffffff;' > "$tmp/sway/theme.rasi"
cat > "$tmp/ip" <<'MOCK'
#!/bin/sh
case "$*" in
    *address*) echo '[{"addr_info":[{"family":"inet","local":"192.0.2.1"},{}]}]' ;;
    *) if [ "${OFFLINE:-}" ]; then echo '[]'; else echo '[{"dev":"wlan0"}]'; fi ;;
esac
MOCK
cat > "$tmp/nmcli" <<'MOCK'
#!/bin/sh
[ -z "${WIRED:-}" ] || exit 1
printf ':42:Other\n*:77:%s\037\n' "${SSID:-SC}"
MOCK
cat > "$tmp/brightnessctl" <<'MOCK'
#!/bin/sh
[ -z "${NO_BACKLIGHT:-}" ] || exit 1
[ "$*" = '-c backlight -m' ] || exit 1
value=$(cat "$XDG_CONFIG_HOME/brightness")
echo "panel,backlight,$value,$value%,100"
MOCK
echo 90 > "$tmp/brightness"
cat > "$tmp/busctl" <<'MOCK'
#!/bin/sh
echo '{"data":[{
    "a":{"org.bluez.Adapter1":{"Powered":{"data":true}}},
    "b":{"org.bluez.Device1":{"Connected":{"data":true}}},
    "c":{"org.bluez.Device1":{"Connected":{"data":false}}}
}]}'
MOCK
cat > "$tmp/wpctl" <<'MOCK'
#!/bin/sh
case "$*" in
    'get-volume @DEFAULT_AUDIO_SINK@') echo 'Volume: 0.50' ;;
    'get-volume @DEFAULT_AUDIO_SOURCE@') echo 'Volume: 0.88 [MUTED]' ;;
    *) exit 1 ;;
esac
MOCK
cat > "$tmp/swayosd-client" <<'MOCK'
#!/bin/sh
echo "$*" >> "$XDG_CONFIG_HOME/osd"
case "$*" in
    --brightness=-5) echo 85 > "$XDG_CONFIG_HOME/brightness" ;;
    '--brightness +5') echo 90 > "$XDG_CONFIG_HOME/brightness" ;;
esac
MOCK
cat > "$tmp/ghostty" <<'MOCK'
#!/bin/sh
echo "$*" >&2
MOCK
chmod +x "$tmp"/*

echo 'cpu  130 0 0 1070 0 0 0 0 0 0' > "$tmp/stat"
printf 'MemTotal: 1000 kB\nMemAvailable: 760 kB\n' > "$tmp/meminfo"
sed "s|/proc/|$tmp/|g" config/waybar/scripts/controls.sh > "$tmp/controls.sh"
export WAYBAR_CPU_START='cpu  100 0 0 100 0 0 0 0 0 0'

menu() {
    ROFI_INFO=$1 ROFI_RETV=$2 sh "$tmp/controls.sh" --menu | tr '\000\037' ' '
}

menu '' 0 > "$tmp/rows"
grep -Fq 'lines: 6' "$tmp/rows"
grep -Fxq 'Wi-Fi info Network' "$tmp/rows"
grep -Fxq 'SC info Network' "$tmp/rows"
grep -Fxq '77% info Network' "$tmp/rows"
if grep -Fq '192.0.2.1' "$tmp/rows"; then exit 1; fi
SSID='大阪:Wi-Fi<&>' menu '' 0 > "$tmp/wide"
grep -Fxq '大阪:Wi-Fi&lt;&amp;&gt; info Network' "$tmp/wide"
grep -Fxq '77% info Network' "$tmp/wide"
SSID='12345678901234' menu '' 0 | grep -Fxq '12345678901234 info Network'
SSID='SpaceCubics-Office-WiFi-5GHz' menu '' 0 | grep -Fxq 'SpaceCubics-O… info Network'
SSID='大阪オフィス会議室-5G' menu '' 0 | grep -Fxq '大阪オフィス… info Network'
grep -Fxq '1 device info Bluetooth' "$tmp/rows"
grep -Fxq 'CPU 3%  MEM 24% info System' "$tmp/rows"
grep -Fxq " data $(cat "$tmp/stat")" "$tmp/rows"
ROFI_DATA='cpu  105 0 0 995 0 0 0 0 0 0' menu '' 12 | grep -Fxq 'CPU 25%  MEM 24% info System'
grep -Exq '<span size="2pt" background="#ffffff"> {30}<span background_alpha="25%"> {30}</span></span> info Volume-bar' "$tmp/rows"
grep -Fxq '50% info Volume-mute' "$tmp/rows"
grep -Fxq 'muted info Mic-mute' "$tmp/rows"
grep -Fxq '90% info Brightness' "$tmp/rows"
WIRED=1 menu '' 0 > "$tmp/wired"
grep -Fq 'lines: 6' "$tmp/wired"
grep -Fxq 'Ethernet info Network' "$tmp/wired"
grep -Fxq '192.0.2.1 info Network' "$tmp/wired"
if grep -Eq 'wlan0|SC' "$tmp/wired"; then exit 1; fi
WIRED=1 NO_BACKLIGHT=1 menu '' 0 > "$tmp/desktop"
grep -Fq 'lines: 5' "$tmp/desktop"
if grep -q Brightness "$tmp/desktop"; then exit 1; fi
OFFLINE=1 menu '' 0 | grep -Fxq 'offline info Network'
menu System 1 2>&1 | grep -q -- '-e htop$'
menu Volume 1 2>&1 | grep -q -- '-e wiremix --tab output$'
menu Mic 1 2>&1 | grep -q -- '-e wiremix --tab input$'
jq -e '.network."on-click-right" == "swayosd-client --output-volume mute-toggle"' config/waybar/config.jsonc >/dev/null
menu Volume-bar 1 >/dev/null
menu Volume-bar 11 >/dev/null
menu Volume-mute 1 >/dev/null
menu Mic-bar 1 >/dev/null
menu Mic-bar 11 >/dev/null
menu Mic-mute 1 >/dev/null
menu Brightness-bar 1 | grep -Fxq '85% info Brightness'
menu Brightness-bar 11 | grep -Fxq '90% info Brightness'
# A background refresh must never activate the selected control.
menu Volume-bar 12 > "$tmp/refresh"
cmp "$tmp/rows" "$tmp/refresh"
diff -u - "$tmp/osd" <<'EOF'
--output-volume=-5
--output-volume +5
--output-volume mute-toggle
--input-volume=-5
--input-volume +5
--input-volume mute-toggle
--brightness=-5
--brightness +5
EOF

# Exercise panel switching without signalling the user's Rofi or SwayNC.
. ./config/waybar/scripts/panels.sh
export XDG_RUNTIME_DIR="$tmp"
pkill() {
    [ "$*" = "-INT -L -F $tmp/waybar-$open.pid" ] || return 1
    open=none
}
cat > "$tmp/swaync-client" <<'MOCK'
#!/bin/sh
echo "$*" >> "$XDG_RUNTIME_DIR/notifications"
MOCK
chmod +x "$tmp/swaync-client"
open=calendar
select_panel controls
test "$open" = none
open=controls
if select_panel controls; then exit 1; fi
test "$open" = none
open=calendar
select_panel notifications
test "$open" = none
test "$(cat "$tmp/notifications")" = "--close-panel --skip-wait"
