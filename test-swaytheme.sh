#!/bin/sh
set -eu

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export XDG_CONFIG_HOME="$tmp"
themes=$tmp/sway/themes
mkdir -p "$themes"
test -z "$(./local/bin/swaytheme -l)"

printf '%s\n' 'accent = "#FF6600"' > "$themes/orange.toml"
printf '%s\n' 'accent = "#001020"' 'on_accent = "#aBcDeF"' > "$themes/dark.toml"
touch "$themes/invalid name.toml"
printf '\033[48;2;0;16;32m\033[38;2;171;205;239mdark\033[0m\n' > "$tmp/expected"
printf '\033[48;2;255;102;0m\033[38;2;0;0;0morange\033[0m\n' >> "$tmp/expected"
for option in -l --list; do
    ./local/bin/swaytheme "$option" > "$tmp/actual"
    cmp "$tmp/expected" "$tmp/actual"
done
test ! -e "$tmp/sway/theme.conf"
