# shellcheck shell=sh
# These functions run in subshells so builds cannot change the caller's state.
build_native_helper() (
    source_file=$(realpath -- "$1") || exit 1
    shift
    compiler=$(command -v cc) || exit 1
    compiler=$(realpath "$compiler") || exit 1
    [ -r "$source_file" ] || exit 1

    # Linker arguments include the resolved libsystemd path on NixOS.
    key=$({ sha256sum "$source_file" "$compiler"; printf '%s\n' "$@"; } | sha256sum) || exit 1
    cache_dir=${XDG_CACHE_HOME:-$HOME/.cache}/waybar
    name=${source_file##*/}
    binary=$cache_dir/${name%.c}-${key%% *}
    if [ ! -x "$binary" ]; then
        mkdir -p -- "$cache_dir" || exit 1
        temporary=$(mktemp -- "$cache_dir/.${name%.c}.XXXXXXXX") || exit 1
        if ! "$compiler" -O2 "$source_file" -o "$temporary" "$@" ||
            ! chmod 700 "$temporary" || ! mv -f -- "$temporary" "$binary"; then
            rm -f -- "$temporary"
            exit 1
        fi
    fi
    printf '%s\n' "$binary"
)

build_status_helper() (
    library=/run/current-system/systemd/lib/libsystemd.so.0
    if [ -r "$library" ]; then
        library=$(realpath "$library") || exit 1
        build_native_helper "$1" "$library" "-Wl,-rpath,${library%/*}"
    else
        build_native_helper "$1" -l:libsystemd.so.0
    fi
)
