#!/usr/bin/env bash
# Temporary local Finnish speech-to-text server for Observer development.
#
#   scripts/dev-stt-server.sh start|stop|restart|status
#
# Endpoint (loopback only), OpenAI-compatible:
#   POST http://127.0.0.1:8178/v1/audio/transcriptions
#   multipart: file, model (ignored), language (fi), temperature,
#              response_format=json|verbose_json|text
#   GET  http://127.0.0.1:8178/health
#
# Two processes:
#   1. whisper.cpp `whisper-server` (Homebrew whisper.cpp, Metal) on 127.0.0.1:8179 with
#      Finnish-NLP/whisper-large-finnish-v3 (ggml f16).
#   2. eval/stt/serve/openai_adapter.py on 127.0.0.1:8178: Silero VAD, cuts speech into
#      <=28 s chunks at pauses, decodes each without timestamp tokens (the Finnish model
#      was fine-tuned without them) and returns one segment per chunk. Silence -> no text.
#
# State in "~/Library/Application Support/Observer/dev-stt/":
#   models/  pids (whisper-server.pid, adapter.pid)  logs (whisper-server.log, adapter.log)  tmp/
# `start` downloads missing models there. Env overrides: STT_PORT, STT_BACKEND_PORT, STT_BEAM.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
ADAPTER="$REPO/eval/stt/serve/openai_adapter.py"
DIR="$HOME/Library/Application Support/Observer/dev-stt"
MODELS="$DIR/models"
HOST=127.0.0.1
PORT="${STT_PORT:-8178}"
BPORT="${STT_BACKEND_PORT:-8179}"
BEAM="${STT_BEAM:-5}"
MODEL_FILE="$MODELS/ggml-whisper-large-finnish-v3.bin"
MODEL_URL="https://huggingface.co/Finnish-NLP/Finnish-finetuned-whisper-models-ggml-format/resolve/main/ggml-model-fi-large-v3.bin"
MODEL_SHA256="89536e66c7b521189b55cd010c71faf50c447d281a38cf3f6ba616a5f4b78d2e"
VAD_FILE="$MODELS/ggml-silero-v6.2.0.bin"
VAD_URL="https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v6.2.0.bin"
VAD_SHA256="2aa269b785eeb53a82983a20501ddf7c1d9c48e33ab63a41391ac6c9f7fb6987"

export PATH="/opt/homebrew/bin:$PATH"

need() { command -v "$1" >/dev/null || { echo "missing '$1' ($2)" >&2; exit 1; }; }

pid_alive() { # pidfile pattern
  [ -f "$1" ] || return 1
  local pid; pid="$(cat "$1")"
  kill -0 "$pid" 2>/dev/null && ps -p "$pid" -o command= | grep -q -- "$2" && echo "$pid"
}

fetch() { # url dest sha256
  if [ ! -s "$2" ]; then
    echo "downloading $(basename "$2") ..."
    curl -fL --retry 3 -o "$2.part" "$1" && mv "$2.part" "$2"
  fi
  echo "$3  $2" | shasum -a 256 -c - >/dev/null || { echo "checksum mismatch: $2" >&2; exit 1; }
}

wait_health() { # url pidfile seconds
  for _ in $(seq 1 $(( $3 * 2 ))); do
    curl -sf -m 2 "$1" >/dev/null 2>&1 && return 0
    kill -0 "$(cat "$2")" 2>/dev/null || return 1
    sleep 0.5
  done
  return 1
}

port_busy() { lsof -nP -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1; }

# Runs its arguments as a command and starts it again whenever it exits.
# SIGTERM to this loop stops the command and ends the loop.
SUPERVISE='
child=""
trap "[ -n \"\$child\" ] && kill \"\$child\" 2>/dev/null; exit 0" TERM INT
while :; do
  "$@" &
  child=$!
  wait "$child"
  status=$?
  echo "$(date "+%Y-%m-%d %H:%M:%S") $1 exited with status $status; restarting in 2 s"
  sleep 2
done'

start() {
  need whisper-server "brew install whisper.cpp"
  need whisper-vad-speech-segments "brew install whisper.cpp"
  need ffmpeg "brew install ffmpeg"
  need uv "brew install uv"
  mkdir -p "$MODELS" "$DIR/tmp" "$DIR/public"
  fetch "$MODEL_URL" "$MODEL_FILE" "$MODEL_SHA256"
  fetch "$VAD_URL" "$VAD_FILE" "$VAD_SHA256"
  cd "$DIR"

  if ! pid_alive "$DIR/whisper-server.pid" whisper-server >/dev/null; then
    port_busy "$BPORT" && { echo "port $BPORT is in use by another process" >&2; exit 1; }
    # Supervised: whisper-server has been seen to disappear while idle, with no
    # crash report. The loop restarts it and logs the exit status; the pid file
    # holds the supervisor, and stopping the supervisor stops the server.
    nohup bash -c "$SUPERVISE" whisper-server-supervisor \
      whisper-server --host "$HOST" --port "$BPORT" \
      --model "$MODEL_FILE" --language fi --beam-size "$BEAM" --no-timestamps \
      --threads 8 --public "$DIR/public" >>"$DIR/whisper-server.log" 2>&1 &
    echo $! >"$DIR/whisper-server.pid"
    wait_health "http://$HOST:$BPORT/health" "$DIR/whisper-server.pid" 120 \
      || { echo "whisper-server failed; see $DIR/whisper-server.log" >&2; tail -20 "$DIR/whisper-server.log" >&2
           stop_one "$DIR/whisper-server.pid" whisper-server; exit 1; }
  fi

  if ! pid_alive "$DIR/adapter.pid" openai_adapter.py >/dev/null; then
    port_busy "$PORT" && { echo "port $PORT is in use by another process" >&2; exit 1; }
    nohup uv run --script "$ADAPTER" --host "$HOST" --port "$PORT" \
      --backend "http://$HOST:$BPORT/inference" --vad-model "$VAD_FILE" --tmp-dir "$DIR/tmp" \
      >>"$DIR/adapter.log" 2>&1 &
    echo $! >"$DIR/adapter.pid"
    wait_health "http://$HOST:$PORT/health" "$DIR/adapter.pid" 60 \
      || { echo "adapter failed; see $DIR/adapter.log" >&2; tail -20 "$DIR/adapter.log" >&2; exit 1; }
  fi
  echo "running: http://$HOST:$PORT/v1/audio/transcriptions (backend pid $(cat "$DIR/whisper-server.pid"), adapter pid $(cat "$DIR/adapter.pid"))"
}

stop_one() { # pidfile pattern
  local pid
  if pid="$(pid_alive "$1" "$2")"; then
    pkill -TERM -P "$pid" 2>/dev/null || true   # uv's child python
    kill "$pid" 2>/dev/null || true
    for _ in $(seq 1 40); do kill -0 "$pid" 2>/dev/null || break; sleep 0.25; done
    kill -0 "$pid" 2>/dev/null && kill -9 "$pid"
    echo "stopped $2 (pid $pid)"
  fi
  rm -f "$1"
}

stop() {
  stop_one "$DIR/adapter.pid" openai_adapter.py
  stop_one "$DIR/whisper-server.pid" whisper-server
}

status() {
  local rc=0 p
  if p="$(pid_alive "$DIR/whisper-server.pid" whisper-server)"; then echo "whisper-server: pid $p, port $BPORT"; else echo "whisper-server: not running"; rc=3; fi
  if p="$(pid_alive "$DIR/adapter.pid" openai_adapter.py)"; then echo "adapter:        pid $p, port $PORT"; else echo "adapter:        not running"; rc=3; fi
  if curl -sf -m 3 "http://$HOST:$PORT/health" >/dev/null 2>&1; then
    echo "health:         ok  http://$HOST:$PORT/v1/audio/transcriptions"
  else echo "health:         not ok"; rc=3; fi
  echo "model:          $MODEL_FILE"
  echo "logs:           $DIR/{whisper-server,adapter}.log"
  return $rc
}

# --- launchd service -------------------------------------------------------
# `start` leaves the two processes as children of whatever shell ran it, and
# they die with that shell's session. Installed as a user LaunchAgent the
# server belongs to launchd instead: it survives terminal and agent sessions,
# restarts if either process exits, and starts at login.
LABEL="dev.ture.observer.stt"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
DOMAIN="gui/$(id -u)"

service_loaded() { launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; }

# Runs both processes in the foreground and returns when either one exits, so
# launchd (KeepAlive) restarts the pair together.
foreground() {
  need whisper-server "brew install whisper.cpp"
  need whisper-vad-speech-segments "brew install whisper.cpp"
  need ffmpeg "brew install ffmpeg"
  need uv "brew install uv"
  mkdir -p "$MODELS" "$DIR/tmp" "$DIR/public"
  fetch "$MODEL_URL" "$MODEL_FILE" "$MODEL_SHA256"
  fetch "$VAD_URL" "$VAD_FILE" "$VAD_SHA256"
  cd "$DIR"
  whisper-server --host "$HOST" --port "$BPORT" \
    --model "$MODEL_FILE" --language fi --beam-size "$BEAM" --no-timestamps \
    --threads 8 --public "$DIR/public" >>"$DIR/whisper-server.log" 2>&1 &
  local backend=$!
  echo "$backend" >"$DIR/whisper-server.pid"
  uv run --script "$ADAPTER" --host "$HOST" --port "$PORT" \
    --backend "http://$HOST:$BPORT/inference" --vad-model "$VAD_FILE" --tmp-dir "$DIR/tmp" \
    >>"$DIR/adapter.log" 2>&1 &
  local adapter=$!
  echo "$adapter" >"$DIR/adapter.pid"
  halt() {
    pkill -TERM -P "$adapter" 2>/dev/null || true   # uv's child python
    kill "$backend" "$adapter" 2>/dev/null || true
    rm -f "$DIR/whisper-server.pid" "$DIR/adapter.pid"
  }
  trap 'halt; exit 0' TERM INT
  while kill -0 "$backend" 2>/dev/null && kill -0 "$adapter" 2>/dev/null; do sleep 2; done
  echo "$(date '+%Y-%m-%d %H:%M:%S') a server process exited; stopping the pair so launchd restarts it"
  halt
  exit 1
}

install_service() {
  stop >/dev/null 2>&1 || true
  mkdir -p "$(dirname "$PLIST")" "$DIR"
  cat >"$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key><string>$LABEL</string>
	<key>ProgramArguments</key>
	<array><string>/bin/bash</string><string>$REPO/scripts/dev-stt-server.sh</string><string>foreground</string></array>
	<key>EnvironmentVariables</key>
	<dict><key>PATH</key><string>/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin</string></dict>
	<key>RunAtLoad</key><true/>
	<key>KeepAlive</key><true/>
	<key>ThrottleInterval</key><integer>5</integer>
	<key>ProcessType</key><string>Interactive</string>
	<key>StandardOutPath</key><string>$DIR/service.log</string>
	<key>StandardErrorPath</key><string>$DIR/service.log</string>
</dict>
</plist>
EOF
  launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
  launchctl bootstrap "$DOMAIN" "$PLIST"
  for _ in $(seq 1 240); do
    curl -sf -m 2 "http://$HOST:$PORT/health" >/dev/null 2>&1 && { echo "service $LABEL installed and healthy"; return 0; }
    sleep 0.5
  done
  echo "service installed but not healthy yet; see $DIR/service.log" >&2; return 1
}

uninstall_service() {
  launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
  rm -f "$PLIST" "$DIR/whisper-server.pid" "$DIR/adapter.pid"
  echo "service $LABEL removed"
}

case "${1:-}" in
  start) if [ -f "$PLIST" ]; then service_loaded || launchctl bootstrap "$DOMAIN" "$PLIST"; echo "running as launchd service $LABEL"; else start; fi ;;
  stop) if service_loaded; then launchctl bootout "$DOMAIN/$LABEL"; echo "stopped service $LABEL (it starts again at login or with 'start')"; else stop; fi ;;
  restart) "$0" stop; "$0" start ;;
  status) if [ -f "$PLIST" ]; then echo "service:        $LABEL $(service_loaded && echo loaded || echo 'not loaded')"; fi; status ;;
  foreground) foreground ;;
  install-service) install_service ;;
  uninstall-service) uninstall_service ;;
  *) echo "usage: $0 start|stop|restart|status|install-service|uninstall-service" >&2; exit 2 ;;
esac
