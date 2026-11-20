#!/bin/sh
# Records both tracks with the real app while a Finnish phrase plays with the
# speakers muted, so the system-audio path can be checked without making a sound.
# The process tap captures audio before the output volume is applied, so the
# system track is still non-silent when muted.
#
# Usage: scripts/silent-capture-check.sh OUT_DIR [SECONDS] [PHRASE] [-- extra app args]
# Needs the Microphone and System Audio Recording grants to exist already
# (it runs the self-test with --no-prompt).
# With --store among the extra app args, the recording becomes a session of the
# active profile under $OBSERVER_HOME, which is passed to the app with `open --env`
# (an app launched by `open` does not inherit the shell's environment).
# OBSERVER_APP names another bundle than build/Observer.app (for example one built
# with `scripts/build-app.sh DIR` while the user's copy is running).
set -eu

here="$(cd "$(dirname "$0")" && pwd)"
app="${OBSERVER_APP:-$here/../build/Observer.app}"
out="${1:?usage: silent-capture-check.sh OUT_DIR [SECONDS] [PHRASE] [-- extra app args]}"
seconds="${2:-9}"
phrase="${3:-Tämä on hiljainen testi. Kokouksessa päätettiin siirtää julkaisu joulukuulle.}"
[ "$#" -ge 3 ] && shift 3 || shift "$#"
[ "${1:-}" = "--" ] && shift

[ -d "$app" ] || { echo "$app is missing; run scripts/build-app.sh first" >&2; exit 2; }
mkdir -p "$out"

was_muted="$(osascript -e 'output muted of (get volume settings)')"
say_pid=""
restore() {
    # Never unmute while speech could still be playing.
    [ -n "$say_pid" ] && kill "$say_pid" 2>/dev/null || true
    killall say 2>/dev/null || true
    osascript -e "set volume output muted $was_muted" >/dev/null
}
trap restore EXIT INT TERM

osascript -e 'set volume output muted true' >/dev/null
(sleep 2.5; exec say -v Satu "$phrase") &
say_pid=$!
if [ -n "${OBSERVER_HOME:-}" ]; then
    open -n -W --env "OBSERVER_HOME=$OBSERVER_HOME" "$app" --args --self-test --seconds "$seconds" --out "$out" --no-prompt "$@"
else
    open -n -W "$app" --args --self-test --seconds "$seconds" --out "$out" --no-prompt "$@"
fi
wait "$say_pid" 2>/dev/null || true
say_pid=""
restore
trap - EXIT INT TERM

echo "result: $out/result.json"
