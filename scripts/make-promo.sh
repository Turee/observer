#!/bin/bash
# Makes the README's promo animation from the app's own UI snapshots:
#   assets/promo.gif         the animation shown at the top of the README
#   build/promo.mp4          a higher quality H.264 version (git-ignored)
#
# It builds ObserverApp, renders the snapshots (--render-snapshots, invented
# sample data, nothing captured from the screen) into a temporary directory,
# lays each scene out as an SVG (window, shadow, caption), renders the SVGs
# with rsvg-convert and joins the scenes with crossfades in ffmpeg. Nothing is
# downloaded and nothing is edited by hand, so run it again whenever the UI
# changes. The crop rectangles below are in snapshot pixels (2x points): check
# them against the new snapshots if a view's layout moves.
#
# Needs ffmpeg, rsvg-convert (brew install librsvg) and ImageMagick (magick).
# The snapshots are always 2x, whatever displays the Mac has (or none).
#
# Usage: scripts/make-promo.sh    (PROMO_KEEP_WORK=1 keeps the intermediate files)
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
for tool in ffmpeg rsvg-convert magick swift; do
    command -v "$tool" >/dev/null || { echo "error: $tool not found" >&2; exit 1; }
done

work="$(mktemp -d)"
if [ -n "${PROMO_KEEP_WORK:-}" ]; then echo "intermediate files: $work"; else trap 'rm -rf "$work"' EXIT; fi
snaps="$work/snaps"   # the SVGs live next to the PNGs they reference
frames="$work/frames"
mkdir -p "$frames" "$repo/build"

cd "$repo"
echo "building ObserverApp..."
swift build --product ObserverApp >/dev/null
echo "rendering snapshots..."
.build/debug/ObserverApp --render-snapshots "$snaps" >/dev/null
width="$(magick identify -format %w "$snaps/panel-recording-live-dark.png")"
if [ "$width" != 720 ]; then
    echo "error: expected 2x snapshots (a 720 px wide panel), got a $width px wide one" >&2
    exit 1
fi
cp assets/icon.svg "$snaps/icon.svg"

# The canvas is 1760x1100; the GIF is half of that, so a 2x snapshot shown at
# zoom 1 has its text at its real 1x size in the GIF.
W=1760
H=1100
FPS=25      # the master and the MP4
GIF_FPS=10
FADE=0.4    # crossfade between the two Settings sections, seconds
DIP=0.5     # fade out to the background and in again between scenes, seconds

font="Helvetica Neue"
text_color="#F4F6FF"
muted="#A9B1D6"
accent="#3DE0D0"   # the icon's teal

defs() {
    cat <<EOF
<defs>
  <radialGradient id="bg" cx="50%" cy="0%" r="110%">
    <stop offset="0" stop-color="#232C66"/>
    <stop offset="0.55" stop-color="#11163A"/>
    <stop offset="1" stop-color="#080B1C"/>
  </radialGradient>
  <filter id="shadow" x="-20%" y="-20%" width="140%" height="150%">
    <feGaussianBlur stdDeviation="28"/>
  </filter>
</defs>
<rect width="$W" height="$H" fill="url(#bg)"/>
EOF
}

# caption LINE1 [LINE2]: the scene's caption, centred in the band above the window.
caption() {
    if [ $# -eq 1 ]; then
        echo "<text x=\"$((W / 2))\" y=\"118\" text-anchor=\"middle\" font-family=\"$font\" font-weight=\"700\" font-size=\"50\" fill=\"$text_color\">$1</text>"
    else
        echo "<text x=\"$((W / 2))\" y=\"84\" text-anchor=\"middle\" font-family=\"$font\" font-weight=\"700\" font-size=\"50\" fill=\"$text_color\">$1</text>"
        echo "<text x=\"$((W / 2))\" y=\"150\" text-anchor=\"middle\" font-family=\"$font\" font-weight=\"700\" font-size=\"50\" fill=\"$text_color\">$2</text>"
    fi
}

# window ID IMAGE CX CY CW CH ZOOM [X Y] [SCROLL_FROM SCROLL_OFFSET]: the crop
# (CX,CY,CW,CH) of a snapshot as a window with rounded corners and a shadow,
# scaled by ZOOM, centred in the area below the caption unless X Y are given.
# With SCROLL_FROM, rows from SCROLL_FROM down are shown SCROLL_OFFSET pixels
# further down the snapshot (the content scrolls, the header above stays).
window() {
    local id=$1 img=$2 cx=$3 cy=$4 cw=$5 ch=$6 zoom=$7
    local iw ih w h x y r
    iw=$(magick identify -format %w "$snaps/$img")
    ih=$(magick identify -format %h "$snaps/$img")
    w=$(awk "BEGIN{printf \"%d\", $cw*$zoom+0.5}")
    h=$(awk "BEGIN{printf \"%d\", $ch*$zoom+0.5}")
    x=${8:-$(((W - w) / 2))}
    y=${9:-$((190 + (870 - h) / 2))}
    r=$(awk "BEGIN{printf \"%d\", 22*$zoom+0.5}")
    cat <<EOF
<rect x="$x" y="$((y + 18))" width="$w" height="$h" rx="$r" fill="#000" fill-opacity="0.6" filter="url(#shadow)"/>
<clipPath id="clip-$id"><rect x="$x" y="$y" width="$w" height="$h" rx="$r"/></clipPath>
<g clip-path="url(#clip-$id)">
EOF
    if [ $# -ge 11 ]; then
        local split=${10} offset=${11} top bottom
        top=$(awk "BEGIN{printf \"%.2f\", ($split-$cy)*$zoom}")
        bottom=$(awk "BEGIN{printf \"%.2f\", $h-($split-$cy)*$zoom}")
        echo "<svg x=\"$x\" y=\"$y\" width=\"$w\" height=\"$top\" viewBox=\"$cx $cy $cw $((split - cy))\" preserveAspectRatio=\"none\"><image href=\"$img\" width=\"$iw\" height=\"$ih\"/></svg>"
        echo "<svg x=\"$x\" y=\"$(awk "BEGIN{print $y+$top}")\" width=\"$w\" height=\"$bottom\" viewBox=\"$cx $(awk "BEGIN{print $split+$offset}") $cw $((cy + ch - split))\" preserveAspectRatio=\"none\"><image href=\"$img\" width=\"$iw\" height=\"$ih\"/></svg>"
    else
        echo "<svg x=\"$x\" y=\"$y\" width=\"$w\" height=\"$h\" viewBox=\"$cx $cy $cw $ch\" preserveAspectRatio=\"none\"><image href=\"$img\" width=\"$iw\" height=\"$ih\"/></svg>"
    fi
    cat <<EOF
</g>
<rect x="$x" y="$y" width="$w" height="$h" rx="$r" fill="none" stroke="#FFFFFF" stroke-opacity="0.16" stroke-width="2"/>
EOF
}

# scene NAME: renders $snaps/NAME.svg (written by the caller) to $frames/NAME.png.
render() {
    rsvg-convert -w "$W" -h "$H" "$snaps/$1.svg" -o "$frames/$1.png"
}

svg_open() { echo "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"$W\" height=\"$H\" viewBox=\"0 0 $W $H\">"; defs; }

echo "composing scenes..."

# 1. Opening card.
{
    svg_open
    echo "<image href=\"icon.svg\" x=\"$((W / 2 - 170))\" y=\"170\" width=\"340\" height=\"340\"/>"
    echo "<text x=\"$((W / 2))\" y=\"640\" text-anchor=\"middle\" font-family=\"$font\" font-weight=\"700\" font-size=\"120\" fill=\"$text_color\">Observer</text>"
    echo "<text x=\"$((W / 2))\" y=\"740\" text-anchor=\"middle\" font-family=\"$font\" font-weight=\"500\" font-size=\"52\" fill=\"$muted\">A macOS menu bar app that turns Finnish meetings into notes</text>"
    echo "</svg>"
} >"$snaps/s1-open.svg"
render s1-open

# 2. Recording: the top of the menu bar panel, both tracks with sound.
{
    svg_open
    caption "Record from the menu bar: your mic and the system audio"
    window rec panel-recording-live-dark.png 0 0 720 440 1.4
    echo "</svg>"
} >"$snaps/s2-record.svg"
render s2-record

# 3. Processing: one meeting transcribing, the next one queued.
{
    svg_open
    caption "Stop, and it processes the recording on its own"
    window proc panel-processing-dark.png 0 0 720 666 1.25
    echo "</svg>"
} >"$snaps/s3-process.svg"
render s3-process

# 4. Transcript with the speakers told apart.
{
    svg_open
    caption "The Finnish transcript, with the speakers told apart"
    window tr session-transcript-dark.png 0 0 1440 812 1
    echo "</svg>"
} >"$snaps/s4-transcript.svg"
render s4-transcript

# 5. Review: corrections, and questions about the terms it could not settle.
{
    svg_open
    caption "Terms it cannot settle, it asks you about instead of guessing"
    window rev session-review-dark.png 0 0 1440 856 1
    echo "</svg>"
} >"$snaps/s5-review.svg"
render s5-review

# 6. Summary: the header stays, the notes scroll down to the open questions.
pan_frames=45   # 1.8 s at 25 fps
pan_max=240
for i in $(seq 0 "$pan_frames"); do
    offset=$(awk "BEGIN{t=$i/$pan_frames; printf \"%.1f\", $pan_max*t*t*(3-2*t)}")
    {
        svg_open
        caption "The notes: summary, decisions, action items, open questions"
        window sum session-summary-dark.png 0 0 1440 866 1 "" "" 216 "$offset"
        echo "</svg>"
    } >"$snaps/s6-summary-$i.svg"
    render "s6-summary-$i"
done

# 7. Where it goes: the endpoints, then the profile's memory engine, in one window.
settings_caption=("It sends only to the endpoints you set up:" "your speech-to-text, your chat model, your memory engine")
for part in endpoints profiles; do
    {
        svg_open
        caption "${settings_caption[@]}"
        window "set-$part" "settings-$part-dark.png" 0 0 1520 892 0.92 "" 212
        echo "</svg>"
    } >"$snaps/s7-$part.svg"
    render "s7-$part"
done

# 8. Closing card.
{
    svg_open
    echo "<image href=\"icon.svg\" x=\"$((W / 2 - 120))\" y=\"200\" width=\"240\" height=\"240\"/>"
    echo "<text x=\"$((W / 2))\" y=\"580\" text-anchor=\"middle\" font-family=\"$font\" font-weight=\"700\" font-size=\"76\" fill=\"$text_color\">github.com/Turee/observer</text>"
    echo "<rect x=\"$((W / 2 - 60))\" y=\"640\" width=\"120\" height=\"6\" rx=\"3\" fill=\"$accent\"/>"
    echo "<text x=\"$((W / 2))\" y=\"760\" text-anchor=\"middle\" font-family=\"$font\" font-weight=\"700\" font-size=\"60\" fill=\"$text_color\">Tell everyone before you record.</text>"
    echo "</svg>"
} >"$snaps/s8-close.svg"
render s8-close

# The background alone, for the transitions between scenes.
{ svg_open; echo "</svg>"; } >"$snaps/bg.svg"
render bg

# The timeline: each clip is a concat list of frames and how long each shows,
# with the fade that leads into it: "dip" fades out to the bare background and
# then in (so two captions never overlap), "cross" crossfades (the two
# Settings sections, which share their caption and window). The last clip is
# the opening card again, so the animation ends on the frame it starts with
# and loops cleanly.
clips=()
durations=()
joins=()
clip() {   # clip NAME JOIN then FRAME SECONDS pairs
    local name=$1 list="$work/$1.txt" seconds=0
    joins+=("$2")
    shift 2
    : >"$list"
    while [ $# -gt 0 ]; do
        printf "file '%s'\nduration %s\n" "$frames/$1.png" "$2" >>"$list"
        seconds=$(awk "BEGIN{print $seconds+$2}")
        last=$1
        shift 2
    done
    printf "file '%s'\n" "$frames/$last.png" >>"$list"   # the concat demuxer drops the last duration otherwise
    clips+=("$name")
    durations+=("$seconds")
}
clip c1 none s1-open 1.4
clip c2 dip s2-record 3.0
clip c3 dip s3-process 2.6
clip c4 dip s4-transcript 3.0
clip c5 dip s5-review 3.8
summary_args=(s6-summary-0 1.2)
for i in $(seq 1 $((pan_frames - 1))); do summary_args+=("s6-summary-$i" 0.04); done
summary_args+=("s6-summary-$pan_frames" 1.84)
clip c6 dip "${summary_args[@]}"
clip c7 dip s7-endpoints 2.6
clip c8 cross s7-profiles 2.6
clip c9 dip s8-close 2.2
clip c10 dip s1-open 0.45

inputs=()
filter=""
n=0
add_input() {   # add_input LIST SECONDS: one more input stream, labelled v$n
    inputs+=(-f concat -safe 0 -i "$1")
    filter+="[$n:v]fps=$FPS,format=rgb24,trim=duration=$2,setpts=PTS-STARTPTS[v$n];"
    n=$((n + 1))
}
printf "file '%s'\nduration 1\nfile '%s'\n" "$frames/bg.png" "$frames/bg.png" >"$work/bg.txt"
add_input "$work/${clips[0]}.txt" "${durations[0]}"
previous="v0"
length=${durations[0]}
xfade() {   # xfade SECONDS: fades the output so far into the latest input, of length $2
    filter+="[$previous][v$((n - 1))]xfade=transition=fade:duration=$1:offset=$(awk "BEGIN{print $length-$1}")[x$n];"
    previous="x$n"
    length=$(awk "BEGIN{print $length-$1+$2}")
}
for i in $(seq 1 $((${#clips[@]} - 1))); do
    if [ "${joins[$i]}" = dip ]; then
        add_input "$work/bg.txt" "$DIP"
        xfade "$(awk "BEGIN{print $DIP/2}")" "$DIP"
        add_input "$work/${clips[$i]}.txt" "${durations[$i]}"
        xfade "$(awk "BEGIN{print $DIP/2}")" "${durations[$i]}"
    else
        add_input "$work/${clips[$i]}.txt" "${durations[$i]}"
        xfade "$FADE" "${durations[$i]}"
    fi
done
filter="${filter%;}"
total=$length

echo "joining scenes ($total s)..."
master="$work/master.mkv"
ffmpeg -v error -y "${inputs[@]}" -filter_complex "$filter" -map "[$previous]" \
    -t "$total" -c:v ffv1 -pix_fmt rgb24 "$master"

echo "encoding build/promo.mp4..."
ffmpeg -v error -y -i "$master" -vf "format=yuv420p" -c:v libx264 -preset slow -crf 18 -tune animation \
    -threads 1 -movflags +faststart -map_metadata -1 -fflags +bitexact -flags:v +bitexact \
    build/promo.mp4

echo "encoding assets/promo.gif..."
ffmpeg -v error -y -i "$master" -filter_complex \
    "fps=$GIF_FPS,scale=$((W / 2)):-1:flags=lanczos,split[a][b];[a]palettegen=max_colors=256:stats_mode=full[p];[b][p]paletteuse=dither=bayer:bayer_scale=5:diff_mode=rectangle" \
    -loop 0 -map_metadata -1 -fflags +bitexact assets/promo.gif

ls -l assets/promo.gif build/promo.mp4
