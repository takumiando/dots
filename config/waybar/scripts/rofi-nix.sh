# shellcheck shell=sh
# Rofi's Nix wrapper links the unwrapped headers into its own prefix.
# Resolve split development outputs only when pkg-config is unavailable.
nix_dev_include() {
    prefix=${1%/lib/*}
    package=${prefix##*/}
    set -- "${prefix%/*}"/*-"${package#*-}"-dev/include/"$2"
    [ -r "$1" ] || return 1
    printf '%s\n' "${1%/*}"
}

build_nix_controls_plugin() {
    source_file=$1
    rofi=$2
    include=${rofi%/bin/*}/include
    [ -L "$include/rofi/mode.h" ] || return 1

    # Immutable compiler and Rofi paths let warm launches skip the store scan.
    compiler=$(realpath "$(command -v cc)") || return 1
    key=$({ sha256sum "$source_file"; printf '%s\n' "$rofi" "$compiler"; } | sha256sum) || return 1
    plugin_dir=${XDG_CACHE_HOME:-$HOME/.cache}/waybar/controls-rofi-${key%% *}.d
    if [ -x "$plugin_dir/controls.so" ]; then
        printf '%s\n' "$plugin_dir"
        return 0
    fi

    header=$(realpath "$include/rofi/mode.h") || return 1
    dependencies=$(ldd "${header%/include/*}/bin/rofi") || return 1
    glib=$(printf '%s\n' "$dependencies" | awk '$1 == "libglib-2.0.so.0" {print $3; exit}')
    cairo=$(printf '%s\n' "$dependencies" | awk '$1 == "libcairo.so.2" {print $3; exit}')
    [ -r "$glib" ] && [ -r "$cairo" ] || return 1
    glib_include=$(nix_dev_include "$glib" glib-2.0/glib.h) || return 1
    cairo_include=$(nix_dev_include "$cairo" cairo/cairo.h) || return 1
    plugin=$(build_native_helper "$source_file" -shared -fPIC -I"$include" \
        -I"$glib_include" -I"${glib%/*}/glib-2.0/include" -I"$cairo_include") || return 1
    link_controls_plugin "$plugin" "$plugin_dir"
}
