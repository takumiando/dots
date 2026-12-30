# shellcheck shell=sh
# These functions run in subshells so builds cannot change the caller's state.
build_native_helper() (
    source_file=$(realpath -- "$1") || exit 1
    shift
    compiler=$(command -v cc) || exit 1
    compiler=$(realpath "$compiler") || exit 1
    [ -r "$source_file" ] || exit 1

    inputs=$(sha256sum "$source_file" "$compiler" ${native_runtime:+"$native_runtime"}) || exit 1
    key=$(printf '%s\n' "$inputs" "$@" | sha256sum) || exit 1
    cache_dir=${XDG_CACHE_HOME:-$HOME/.cache}/waybar
    name=${source_file##*/}
    binary=$cache_dir/${name%.c}-${key%% *}
    header_state() {
        # ctime catches in-place edits even when a package restores the mtime.
        # shellcheck disable=SC2185
        find -L -files0-from "$1" -maxdepth 0 -printf '%D %i %s %C@\n' 2>/dev/null ||
            xargs -0r stat -Lc '%d %i %s %z' < "$1"
    }
    cache_valid() {
        [ -x "$binary" ] && [ -f "$binary.deps" ] && [ -f "$binary.state" ] &&
            header_state "$binary.deps" 2>/dev/null | cmp -s - "$binary.state"
    }
    if cache_valid; then
        printf '%s\n' "$binary"
        exit
    fi
    # Recording and Fcitx can request the same helper during Waybar startup.
    mkdir -p -- "$cache_dir" || exit 1
    exec 9>"$binary.lock"
    flock 9 || exit 1
    if ! cache_valid; then
        temporary=$(mktemp -- "$cache_dir/.${name%.c}.XXXXXXXX") || exit 1
        trap 'rm -f -- "$temporary" "$temporary.d" "$temporary.deps" "$temporary.state"' EXIT
        "$compiler" -O2 -MD -MP -MF "$temporary.d" "$source_file" -o "$temporary" "$@" || exit 1
        # -MP emits one target per included header, including system headers with -MD.
        sed -n '/:$/ { s/:$//; s/\\\([ #]\)/\1/g; s/\$\$/\$/g; p; }' "$temporary.d" |
            tr '\n' '\0' > "$temporary.deps" || exit 1
        header_state "$temporary.deps" > "$temporary.state" || exit 1
        chmod 700 "$temporary" || exit 1
        mv -f -- "$temporary" "$binary" || exit 1
        mv -f -- "$temporary.deps" "$binary.deps" || exit 1
        mv -f -- "$temporary.state" "$binary.state" || exit 1
    fi
    printf '%s\n' "$binary"
)

build_status_helper() (
    if flags=$(pkg-config --cflags --libs libsystemd 2>/dev/null); then
        # shellcheck disable=SC2086
        build_native_helper "$1" $flags
        exit
    fi

    # A separate systemd prefix can provide the runtime without development files.
    if systemctl=$(command -v systemctl) && systemctl=$(realpath "$systemctl"); then
        library=${systemctl%/bin/*}/lib/libsystemd.so.0
        if [ -r "$library" ]; then
            library=$(realpath "$library") || exit 1
            build_native_helper "$1" "$library" "-Wl,-rpath,${library%/*}"
            exit
        fi
    fi
    build_native_helper "$1" -l:libsystemd.so.0
)
