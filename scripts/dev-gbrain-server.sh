#!/usr/bin/env bash
# Throwaway local gbrain HTTP server for Observer development.
#
#   scripts/dev-gbrain-server.sh start|stop|restart|status|grant|grant-fenced
#   scripts/dev-gbrain-server.sh gbrain ARGS...   (gbrain CLI against this brain only)
#
# Mirrors the user's Docker server (`gbrain serve --http --bind 0.0.0.0 --port 7433
# --surface starter --advertise verbs` on Postgres) as closely as a local PGLite
# brain allows:
#   gbrain serve --http --bind 127.0.0.1 --port 7533 --surface starter --advertise verbs
# `starter` is the narrowest surface on which put_page is callable: under `verbs`
# only the seven memory verbs exist and a client cannot write a page.
# `--advertise verbs` keeps tools/list down to the verbs and request_tools.
# Override with GBRAIN_DEV_SURFACE and GBRAIN_DEV_ADVERTISE (verbs|starter|full).
# GBRAIN_DEV_CHAT_MODEL names the gateway's chat model (ollama:NAME); there is no
# default. It is read only when the brain is created: `stop`, delete the state
# directory and `start` again to change it.
# Differences, on purpose:
#   - PGLite instead of Postgres (no container, no database server).
#   - Loopback bind instead of 0.0.0.0 (nothing else needs to reach it).
#   - GBRAIN_ADMIN_BOOTSTRAP_TOKEN comes from a private file, so `grant` can provision
#     clients through the running server (PGLite is single-writer: while serve runs,
#     no other process may open the brain).
#
# Endpoints (loopback only):
#   GET  http://127.0.0.1:7533/health
#   POST http://127.0.0.1:7533/token   OAuth 2.1 (client_credentials for machine clients)
#   POST http://127.0.0.1:7533/mcp     MCP Streamable HTTP, Bearer token
#
# State in "~/Library/Application Support/Observer/dev-gbrain/":
#   home/.gbrain/        the brain (GBRAIN_HOME=home)   coordination/
#   admin-token          owner bootstrap credential (0600, never printed)
#   observer.json        credentials for client "observer" (0600, written by `grant`)
#   observer-fenced.json credentials for "observer-fenced" (0600, written by `grant-fenced`)
#   server.pid  server.log
#
# The server process gets an empty environment plus the variables below; the
# gateway key is read from its file at start and passed only in that environment.
# Env overrides: GBRAIN_DEV_PORT (7533), GBRAIN_DEV_SURFACE (starter),
#   GBRAIN_DEV_GATEWAY (http://127.0.0.1:11434/v1), GBRAIN_DEV_KEY_FILE (~/.config/observer/llm.api-key),
#   GBRAIN_DEV_DIR (the state directory above). A second server for a second
#   profile: GBRAIN_DEV_DIR=/some/other/dir GBRAIN_DEV_PORT=7534 scripts/dev-gbrain-server.sh start
#   (and the same variables for grant, status and stop).
set -euo pipefail

DIR="${GBRAIN_DEV_DIR:-$HOME/Library/Application Support/Observer/dev-gbrain}"
GHOME="$DIR/home"
COORD="$DIR/coordination"
HOST=127.0.0.1
PORT="${GBRAIN_DEV_PORT:-7533}"
SURFACE="${GBRAIN_DEV_SURFACE:-starter}"
# What tools/list shows, narrower than the surface (verbs|starter|full).
ADVERTISE="${GBRAIN_DEV_ADVERTISE:-verbs}"
GATEWAY="${GBRAIN_DEV_GATEWAY:-http://127.0.0.1:11434/v1}"
KEY_FILE="${GBRAIN_DEV_KEY_FILE:-$HOME/.config/observer/llm.api-key}"
EMBED_MODEL="ollama:qwen3-embedding-4b"
EMBED_DIMS=2560
CHAT_MODEL="${GBRAIN_DEV_CHAT_MODEL:-}"
ADMIN_TOKEN="$DIR/admin-token"
CREDS="$DIR/observer.json"
PIDFILE="$DIR/server.pid"
LOG="$DIR/server.log"
GBRAIN="$(command -v gbrain || echo "$HOME/.bun/bin/gbrain")"
SELF="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
BUN_DIR="$(dirname "$(command -v bun || echo "$HOME/.bun/bin/bun")")"

[ "$PORT" = 7433 ] && { echo "refusing port 7433: that is the user's real brain" >&2; exit 2; }
[ -x "$GBRAIN" ] || { echo "missing gbrain (bun add -g gbrain)" >&2; exit 1; }

# Runs gbrain isolated from ~/.gbrain: empty environment, only what it needs,
# working directory GBRAIN_HOME. Replaces the current process.
# Usage: genv_exec [VAR=value ...] -- gbrain-args...
genv_exec() {
  local extra=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do extra+=("$1"); shift; done
  shift
  mkdir -p "$GHOME" "$COORD"
  cd "$GHOME"
  exec env -i \
    HOME="$HOME" PATH="$BUN_DIR:/usr/bin:/bin:/usr/sbin:/sbin" LANG="${LANG:-en_US.UTF-8}" \
    TMPDIR="${TMPDIR:-/tmp}" GBRAIN_HOME="$GHOME" GBRAIN_COORDINATION_HOME="$COORD" \
    GBRAIN_SKIP_STARTUP_HOOKS=1 GBRAIN_SELF_UPGRADE_MODE=off GBRAIN_NO_AUTOPILOT_INSTALL=1 \
    OLLAMA_BASE_URL="$GATEWAY" OLLAMA_API_KEY="$(cat "$KEY_FILE")" \
    ${extra[@]+"${extra[@]}"} "$GBRAIN" "$@"
}
genv() { ( genv_exec "$@" ); }

pid_alive() {
  [ -f "$PIDFILE" ] || return 1
  local pid; pid="$(cat "$PIDFILE")"
  kill -0 "$pid" 2>/dev/null && ps -p "$pid" -o command= | grep -q -- "serve --http --bind $HOST --port $PORT" && echo "$pid"
}

port_busy() { lsof -nP -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1; }

init_brain() {
  [ -f "$DIR/initialized" ] && return 0
  [ -n "$CHAT_MODEL" ] || { echo "error: set GBRAIN_DEV_CHAT_MODEL to the gateway's chat model (ollama:NAME)" >&2; return 1; }
  echo "creating throwaway PGLite brain in $GHOME ..."
  genv -- init --pglite --non-interactive --json \
    --embedding-model "$EMBED_MODEL" --embedding-dimensions "$EMBED_DIMS" \
    --chat-model "$CHAT_MODEL" --expansion-model "$CHAT_MODEL" >>"$DIR/init.log" 2>&1
  genv -- apply-migrations --yes --no-autopilot-install >>"$DIR/init.log" 2>&1
  genv -- config set self_upgrade.mode off >>"$DIR/init.log" 2>&1
  genv -- config set provider_base_urls.ollama "$GATEWAY" >>"$DIR/init.log" 2>&1
  genv -- transcripts archive off >>"$DIR/init.log" 2>&1 || true
  date -u +%FT%TZ >"$DIR/initialized"
}

start() {
  mkdir -p "$DIR"; chmod 700 "$DIR"
  [ -r "$KEY_FILE" ] || { echo "gateway key file not readable: $KEY_FILE" >&2; exit 1; }
  if p="$(pid_alive)"; then echo "already running (pid $p) on http://$HOST:$PORT/mcp"; return 0; fi
  port_busy "$PORT" && { echo "port $PORT is in use by another process" >&2; exit 1; }
  init_brain
  if [ ! -s "$ADMIN_TOKEN" ]; then (umask 077; openssl rand -hex 32 >"$ADMIN_TOKEN"); fi
  # Detached (nohup, stdin from /dev/null): survives the shell that started it.
  # The pid file holds the gbrain process itself (`_serve` execs into it).
  nohup "$SELF" _serve >>"$LOG" 2>&1 </dev/null &
  echo $! >"$PIDFILE"
  for _ in $(seq 1 120); do
    curl -sf -m 2 "http://$HOST:$PORT/health" >/dev/null 2>&1 && break
    kill -0 "$(cat "$PIDFILE")" 2>/dev/null || { echo "server exited; see $LOG" >&2; tail -20 "$LOG" >&2; exit 1; }
    sleep 0.5
  done
  curl -sf -m 2 "http://$HOST:$PORT/health" >/dev/null || { echo "server not healthy after 60 s; see $LOG" >&2; exit 1; }
  echo "running: http://$HOST:$PORT/mcp (pid $(cat "$PIDFILE"), surface $SURFACE)"
}

# Machine credential for Observer, the same command the user runs on their host
# (there with the Docker server's URL and owner credential). Arguments: client
# name, credentials file, extra grant flags.
#   --harness generic         a renewable machine client: client_credentials, 1 h tokens
#   --profile memory-writer   scopes read+write; operation snapshot of every remote
#                             read/write op (no admin, no agent delegation)
#   --source default          writes land in, and reads come from, source "default"
#   --skills memory-only      no shared-skill membership operations
# `grant` (client "observer") is unfenced: only an unfenced writer gets the server's
# fact extraction and event (chronicle) extraction for its pages. `grant-fenced` adds
# --bound-slug-prefixes meetings/,slack/,notes/: writes outside those prefixes are
# refused, but the server then skips facts and chronicle for every page it writes.
grant_client() {
  local name="$1" out="$2"; shift 2
  pid_alive >/dev/null || { echo "server not running" >&2; exit 1; }
  if [ -e "$out" ]; then echo "credentials already exist: $out"; return 0; fi
  genv -- mcp grant "$name" --harness generic --profile memory-writer --source default \
    --skills memory-only "$@" \
    --url "http://$HOST:$PORT/mcp" --admin-token-file "$ADMIN_TOKEN" \
    --credentials-out "$out" --json
  chmod 600 "$out"
}

stop() {
  local pid
  if pid="$(pid_alive)"; then
    # SIGTERM lets serve close PGLite cleanly (an unclosed PGLite can corrupt its WAL).
    kill "$pid" 2>/dev/null || true
    for _ in $(seq 1 80); do kill -0 "$pid" 2>/dev/null || break; sleep 0.25; done
    kill -0 "$pid" 2>/dev/null && kill -9 "$pid"
    echo "stopped (pid $pid)"
  fi
  rm -f "$PIDFILE"
}

status() {
  local rc=0 p
  if p="$(pid_alive)"; then echo "server:      pid $p, http://$HOST:$PORT/mcp, surface $(ps -p "$p" -o command= | sed -n 's/.*--surface \([a-z]*\).*/\1/p')"; else echo "server:      not running"; rc=3; fi
  if curl -sf -m 3 "http://$HOST:$PORT/health" >/dev/null 2>&1; then echo "health:      ok"; else echo "health:      not ok"; rc=3; fi
  echo "brain:       $GHOME/.gbrain (PGLite)"
  if [ -s "$CREDS" ]; then echo "credentials: $CREDS"; else echo "credentials: none (run: $0 grant)"; fi
  [ -s "$DIR/observer-fenced.json" ] && echo "fenced:      $DIR/observer-fenced.json"
  echo "log:         $LOG"
  return $rc
}

case "${1:-}" in
  start) start ;;
  stop) stop ;;
  restart) stop; start ;;
  status) status ;;
  grant) grant_client observer "$CREDS" ;;
  grant-fenced) grant_client observer-fenced "$DIR/observer-fenced.json" --bound-slug-prefixes meetings/,slack/,notes/ ;;
  # Runs the gbrain CLI against this throwaway brain only (same isolated environment).
  # While the server runs, PGLite is locked: commands that open the database fail
  # with live_serve; owner actions go through the server with --admin-token-file.
  gbrain) shift; genv -- "$@" ;;
  # Internal: the server process. --fail-fast mirrors GBRAIN_SERVE_FAIL_FAST in the
  # Docker server (exit instead of serving status-only when the brain cannot open).
  _serve) genv_exec GBRAIN_ADMIN_BOOTSTRAP_TOKEN="$(cat "$ADMIN_TOKEN")" GBRAIN_SERVE_FAIL_FAST=1 -- \
            serve --http --bind "$HOST" --port "$PORT" --surface "$SURFACE" ${ADVERTISE:+--advertise "$ADVERTISE"} --suppress-bootstrap-token ;;
  *) echo "usage: $0 start|stop|restart|status|grant|grant-fenced|gbrain ARGS..." >&2; exit 2 ;;
esac
