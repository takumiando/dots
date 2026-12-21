#!/bin/sh
set -eu

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export HOME="$tmp/home"
mkdir -p "$HOME/.config" "$tmp/dots/home" "$tmp/dots/config/sway" "$tmp/dots/local/bin"
cp install "$tmp/dots/"
cp local/bin/swaytheme "$tmp/dots/local/bin/"
cp -R config/sway/themes "$tmp/dots/config/sway/"
cd "$tmp/dots"

touch home/profile config/example
echo keep > "$HOME/.profile"
ln -s missing "$HOME/.config/example"
if ./install >/dev/null 2>"$tmp/errors"; then exit 1; fi
grep -qF "$HOME/.profile" "$tmp/errors"
test "$(cat "$HOME/.profile")" = keep
test "$(readlink "$HOME/.config/example")" = "$PWD/config/example"

mv "$HOME/.profile" "$HOME/backup"
mkdir "config/my app"
touch "config/my app/file name" "home/my profile"
./install >/dev/null
test "$(readlink "$HOME/.profile")" = "$PWD/home/profile"
test "$(readlink "$HOME/.config/my app/file name")" = "$PWD/config/my app/file name"
test "$(readlink "$HOME/.my profile")" = "$PWD/home/my profile"
