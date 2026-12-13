#!/usr/bin/env bash

select_player() {
    status=Stopped
    player=
    while read -r state instance; do
        case "$state" in
            Playing)
                status=$state
                player=$instance
                return
                ;;
            Paused)
                if [ -z "$player" ]; then
                    status=$state
                    player=$instance
                fi
                ;;
        esac
    done <<EOF
$(playerctl --all-players status --format '{{status}} {{playerInstance}}' 2>/dev/null)
EOF
}

if [ "${1-}" = play-pause ]; then
    select_player
    [ -z "$player" ] || exec playerctl --player "$player" play-pause
    exit 0
fi

# The shell relays UTF-8 bytes without interpreting them.
LC_ALL=C
previous_text=
title_since=0
columns=0
spectrum_pid=
retry_at=0
quiet_bars='⣀⣀⣀⣀'
spectrum=$quiet_bars
scroll_interval=0.025
spectrum_timeout=0.125
spectrum_renderer=
spectrum_prepared=0

stop_spectrum() {
    if [[ -n $spectrum_pid ]]; then
        exec {spectrum_fd}<&-
        kill "$spectrum_pid" 2>/dev/null
        wait "$spectrum_pid" 2>/dev/null
        spectrum_pid=
    fi
    spectrum=$quiet_bars
}

build_spectrum_renderer() {
    local source binary
    source=$(realpath "$0") || return 1
    # shellcheck source=config/waybar/scripts/native-helper.sh
    . "${source%/*}/native-helper.sh" || return 1
    binary=$(build_native_helper "${source%/*}/spectrum.c" -lm) || return 1
    "$binary" </dev/null >/dev/null 2>&1 || return 1
    printf '%s\n' "$binary"
}

spectrum_bars() {
    # Used when the native renderer cannot be built.
    LC_ALL=C.UTF-8 exec awk -F= '
        BEGIN { split("⣀⣠⣰⣸ ⣄⣤⣴⣼ ⣆⣦⣶⣾ ⣇⣧⣷⣿", rows, " ") }
        /^frame:/ { band = 0; bars = "" }
        /^lavfi\.astats\.[1-8]\.RMS_level=/ {
            level = ($2 == "-inf") ? 0 : int(($2 + 60) / 14)
            if (level < 0) level = 0
            if (level > 3) level = 3
            if (++band % 2) left = rows[level + 1]
            else bars = bars substr(left, level + 1, 1)
            if (band == 8) { print bars; fflush() }
        }'
}

start_spectrum() {
    if (( ! spectrum_prepared )); then
        spectrum_renderer=$(build_spectrum_renderer) || spectrum_renderer=
        spectrum_prepared=1
    fi
    # 1,000 samples at 24 kHz give one complete eight-band frame every 1/24 s.
    local bands='[b1][b2][b3][b4][b5][b6][b7][b8]'
    local filter="acrossover=split=90 180 375 750 1500 3000 6000${bands};${bands}amerge=inputs=8"
    local -a capture=(ffmpeg -nostdin -loglevel error -filter_complex_threads 1 \
        -f pulse -name 'Waybar spectrum' -sample_rate 24000 -channels 1 -fragment_size 2000 -i @DEFAULT_MONITOR@)
    if [[ -n $spectrum_renderer ]]; then
        exec {spectrum_fd}< <(exec "${capture[@]}" -filter_complex "$filter" \
            -c:a pcm_f32le -flush_packets 1 -f f32le - > >(exec "$spectrum_renderer"))
    else
        filter+=',asetnsamples=n=1000,astats=metadata=1:reset=1:measure_perchannel=RMS_level:measure_overall=none,'
        filter+='ametadata=mode=print:file=-:direct=1'
        exec {spectrum_fd}< <(exec "${capture[@]}" -filter_complex "$filter" -f null - > >(spectrum_bars))
    fi
    spectrum_pid=$!
}

update_spectrum() {
    local bars
    if [[ -z $spectrum_pid ]]; then
        if (( SECONDS < retry_at )); then
            wait_for_player -t "$spectrum_timeout"
            return
        fi
        start_spectrum
    fi
    # A timeout keeps the last bars. EOF means the monitor needs to restart.
    if IFS= read -r -t "$spectrum_timeout" -u "$spectrum_fd" bars; then
        spectrum=$bars
    elif (( $? == 1 )); then
        stop_spectrum
        retry_at=$((SECONDS + 5))
    fi
}

send_title() {
    # Quote metadata for both Pango markup and the JSON strings it travels in.
    printf '%s' "$text" | jq -Rrs --argjson columns "$columns" '
        def markup: @html | gsub("\\\\"; "&#92;");
        def json_string_content: @json | .[1:-1];

        # Approximate glyph advances for the 13 px font and its fallbacks.
        def glyph_width:
            if test("[\\p{Emoji_Presentation}\uFE0F]") then 16
            elif test("[\uFF61-\uFF9F]") then 7
            elif test("[\\p{Han}\\p{Hiragana}\\p{Katakana}\\p{Hangul}\u3000-\u303F\u30A0-\u30FF\uFF01-\uFF60\uFFE0-\uFFE6]") then 13
            else 8
            end;

        def glyph_markup:
            if . == " " then "<span fallback=\"false\"> </span>" else markup end;

        ["title", (markup | json_string_content)]
        + (if $columns > 40 then
            [(. + "   ") | scan("\\X") | (glyph_width | tostring), (glyph_markup | json_string_content)]
        else [] end)
        | join("\t")
    '
}

update_player() {
    select_player
    text=
    if [ -n "$player" ]; then
        text=$(playerctl --player "$player" metadata --format '{{title}}
{{artist}}' 2>/dev/null | jq -Rrs '
            split("\n") | map(select(length > 0)) | join(" - ")
            | gsub("[\r\t]"; " ")
        ')
    fi

    if [ "$text" != "$previous_text" ]; then
        title_since=${EPOCHREALTIME/./}
        # Count display columns so Japanese titles also start scrolling when needed.
        columns=$(printf '%s' "$text" | LC_ALL=C.UTF-8 wc -L)
        spectrum_timeout=0.125
        if (( columns > 40 )); then
            spectrum_timeout=$scroll_interval
        fi
        send_title
        previous_text=$text
    fi
}

watch_players() {
    local properties="type='signal',path='/org/mpris/MediaPlayer2',interface='org.freedesktop.DBus.Properties',member='PropertiesChanged',arg0='org.mpris.MediaPlayer2.Player'"
    local owners="type='signal',sender='org.freedesktop.DBus',member='NameOwnerChanged',arg0namespace='org.mpris.MediaPlayer2'"
    exec stdbuf -oL dbus-monitor --session "$properties" "$owners" > >(exec awk '
        function changed() { print "changed"; fflush() }
        /^signal / {
            property = ""
            sender = $3
            # The initial NameAcquired arrives once the subscription is ready.
            if (/member=NameAcquired$/ || /member=NameOwnerChanged$/) {
                delete playback
                changed()
            }
            next
        }
        /^ +string "Metadata"$/ { changed() }
        /^ +string "PlaybackStatus"$/ {
            # Invalidated properties are strings in an array, outside a dict entry.
            if (!dict_key) {
                delete playback[sender]
                changed()
            } else {
                property = "PlaybackStatus"
            }
        }
        property == "PlaybackStatus" && $1 == "variant" {
            if (playback[sender] != $NF) {
                playback[sender] = $NF
                changed()
            }
            property = ""
        }
        { dict_key = ($0 ~ /^ +dict entry\($/) }
    ')
}

wait_for_player() {
    if IFS= read -r "$@" -u "$events_fd"; then
        # Coalesce a burst of signals. On EOF Waybar restarts the subscription.
        while read -r -t 0 -u "$events_fd"; do
            IFS= read -r -u "$events_fd" || exit 1
        done
        update_player
    elif (( $? <= 128 )); then
        exit 1
    fi
}

# The title record contains pre-escaped JSON text and width/text pairs. Frame
# records only need the status, spectrum and elapsed time.
format_media() {
    LC_ALL=C exec awk -F '\t' '
        BEGIN { viewport = 320; pixels_per_second = 64; hold_ms = 2000 }

        $1 == "title" {
            tooltip = $2
            title_changed = 1
            strip = ""
            delete glyph_at
            delete pixel_offset
            delete markup_offset
            lap_width = 0
            for (field = 3; field <= NF; field += 2) lap_width += $field
            if (lap_width == 0) next
            # Extend through the seam so a viewport is always one slice.
            glyph_count = (NF - 2) / 2
            pixel = 0
            for (glyph = 0; pixel < lap_width + viewport; ++glyph) {
                field = 3 + (glyph % glyph_count) * 2
                markup_offset[glyph] = length(strip) + 1
                pixel_offset[glyph] = pixel
                strip = strip $(field + 1)
                end = pixel + $field
                while (pixel < end) glyph_at[pixel++] = glyph
            }
            markup_offset[glyph] = length(strip) + 1
            pixel_offset[glyph] = pixel
            scroll_ms = int((lap_width * 1000 + pixels_per_second - 1) / pixels_per_second)
            next
        }

        function edge(glyph, visible,    text, width, percent) {
            text = substr(strip, markup_offset[glyph], markup_offset[glyph + 1] - markup_offset[glyph])
            width = pixel_offset[glyph + 1] - pixel_offset[glyph]
            if (visible == width) return text
            percent = int(visible * 100 / width + 0.5)
            return sprintf("<span size=\\\"%d%%\\\" alpha=\\\"%d%%\\\">%s</span>", percent, percent, text)
        }

        $1 == "frame" {
            position = 0
            if (lap_width > 0) {
                phase = ($4 > 0 ? $4 : 0) % (hold_ms + scroll_ms)
                position = phase > hold_ms ? int((phase - hold_ms) * pixels_per_second / 1000) : 0
            }
            if (!title_changed && $2 == previous_status && $3 == previous_bars && position == previous_position) next
            title = tooltip
            if (lap_width > 0) {
                right_edge = position + viewport
                first = glyph_at[position]
                last = glyph_at[right_edge - 1]
                middle = substr(strip, markup_offset[first + 1], markup_offset[last] - markup_offset[first + 1])
                title = edge(first, pixel_offset[first + 1] - position) middle edge(last, right_edge - pixel_offset[last])
            }
            label = title == "" ? "" : $3 "  " title
            printf "{\"text\":\"%s\",\"tooltip\":\"%s\",\"class\":\"%s\"}\n", label, tooltip, tolower($2)
            fflush()
            title_changed = 0
            previous_status = $2
            previous_bars = $3
            previous_position = position
        }
    '
}

exec > >(format_media)

exec {events_fd}< <(watch_players)
events_pid=$!
trap 'stop_spectrum; kill "$events_pid" 2>/dev/null; wait "$events_pid" 2>/dev/null' EXIT
trap 'exit 0' INT TERM

wait_for_player
while :; do
    if read -r -t 0 -u "$events_fd"; then
        wait_for_player
    fi

    if [[ $status == Playing && -n $text ]]; then
        update_spectrum
    else
        stop_spectrum
    fi

    now=${EPOCHREALTIME/./}
    elapsed_ms=$(( (now - title_since) / 1000 ))
    printf 'frame\t%s\t%s\t%d\n' "$status" "$spectrum" "$elapsed_ms"

    if [[ $status != Playing || -z $text ]]; then
        if (( columns > 40 )); then
            wait_for_player -t "$scroll_interval"
        else
            # A static label needs no more frames until a player changes.
            wait_for_player
        fi
    fi
done
