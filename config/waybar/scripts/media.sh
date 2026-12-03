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

previous_text=
title_since=0
columns=0
spectrum_pid=
retry_at=0
quiet_bars='⣀⣀⣀⣀'
spectrum=$quiet_bars

stop_spectrum() {
    if [[ -n $spectrum_pid ]]; then
        exec {spectrum_fd}<&-
        kill "$spectrum_pid" 2>/dev/null
        wait "$spectrum_pid" 2>/dev/null
        spectrum_pid=
    fi
    spectrum=$quiet_bars
}

spectrum_bars() {
    # Each row raises the left dot column; each character raises the right one.
    exec awk -F= '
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
    # 1,000 samples at 24 kHz give one complete eight-band frame every 1/24 s.
    local bands='[b1][b2][b3][b4][b5][b6][b7][b8]'
    local filter="acrossover=split=90 180 375 750 1500 3000 6000${bands};"
    filter+="${bands}amerge=inputs=8,asetnsamples=n=1000,"
    filter+='astats=metadata=1:reset=1:measure_perchannel=RMS_level:measure_overall=none,'
    filter+='ametadata=mode=print:file=-:direct=1'
    exec {spectrum_fd}< <(exec ffmpeg -nostdin -loglevel error -filter_complex_threads 1 \
        -f pulse -name 'Waybar spectrum' -sample_rate 24000 -channels 1 -fragment_size 2000 -i @DEFAULT_MONITOR@ \
        -filter_complex "$filter" -f null - > >(spectrum_bars))
    spectrum_pid=$!
}

update_spectrum() {
    local bars
    if [[ -n $spectrum_pid ]] && ! kill -0 "$spectrum_pid" 2>/dev/null; then
        stop_spectrum
        retry_at=$((SECONDS + 5))
    fi
    if [[ -z $spectrum_pid ]]; then
        if (( SECONDS < retry_at )); then
            sleep 0.125
            return
        fi
        start_spectrum
    fi
    # The audio stream clocks the display. A stalled monitor must not block MPRIS.
    if IFS= read -r -t 0.125 -u "$spectrum_fd" bars; then
        spectrum=$bars
    fi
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

# Metadata has already been flattened to one line without tabs. Keep one JSON
# formatter running so redrawing the spectrum does not spawn a jq per frame.
exec > >(exec jq -Rc --unbuffered '
        split("\t") as [$status, $spectrum, $width, $tick, $text]
        | ($width | tonumber) as $columns
        | ($tick | tonumber) as $frame
        | (if $columns > 40 then
            ($text + "   ") as $ring
            | ($frame % (($ring | length) + 15)) as $phase
            # Sixteen eighth-second frames hold the beginning for two seconds.
            | (if $phase < 16 then 0 else $phase - 15 end) as $offset
            | ($ring * 3)[$offset:$offset + 40]
        else
            $text
        end) as $title
        | {
            text: (if $title == "" then "" else $spectrum + "  " + $title end),
            tooltip: $text,
            class: ($status | ascii_downcase)
        }
    ')

exec {events_fd}< <(watch_players)
events_pid=$!
trap 'stop_spectrum; kill "$events_pid" 2>/dev/null; wait "$events_pid" 2>/dev/null' EXIT
trap 'exit 0' INT TERM

IFS= read -r -u "$events_fd" || exit 1
update_player
while :; do
    if read -r -t 0 -u "$events_fd"; then
        # Coalesce a burst of signals. On EOF Waybar restarts the subscription.
        while read -r -t 0 -u "$events_fd"; do
            IFS= read -r -u "$events_fd" || exit 1
        done
        update_player
    fi

    if [[ $status == Playing && -n $text ]]; then
        update_spectrum
    else
        stop_spectrum
    fi

    now=${EPOCHREALTIME/./}
    frame=$(( (now - title_since) / 125000 ))
    printf '%s\t%s\t%d\t%d\t%s\n' "$status" "$spectrum" "$columns" "$frame" "$text"

    if [[ $status != Playing || -z $text ]]; then
        if (( columns > 40 )); then
            sleep 0.125
        else
            # A static label needs no more frames until a player changes.
            IFS= read -r -u "$events_fd" || exit 1
            update_player
        fi
    fi
done
