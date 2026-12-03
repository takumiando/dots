#!/bin/sh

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
frame=0
columns=0

trap 'exit 0' INT TERM

while :; do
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
        frame=0
        # Count display columns so Japanese titles also start scrolling when needed.
        columns=$(printf '%s' "$text" | LC_ALL=C.UTF-8 wc -L)
        previous_text=$text
    fi

    jq -cn --arg text "$text" --arg status "$status" \
        --argjson frame "$frame" --argjson columns "$columns" '
        {
            text: (
                if $columns > 40 then
                    ($text + "   ") as $ring
                    | ($frame % (($ring | length) + 15)) as $phase
                    # Sixteen eighth-second frames hold the beginning for two seconds.
                    | (if $phase < 16 then 0 else $phase - 15 end) as $offset
                    | ($ring * 3)[$offset:$offset + 40]
                else
                    $text
                end
            ),
            tooltip: $text,
            class: ($status | ascii_downcase)
        }
    ' || exit

    frame=$((frame + 1))
    sleep 0.125
done
