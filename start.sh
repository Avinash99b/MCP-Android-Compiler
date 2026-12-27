#!/usr/bin/env bash
# Start (or reuse) a local reverse proxy that serves index.html and forwards
# /mcp to the remote Remote-Shell-MCP endpoint. The proxy makes the page
# same-origin with /mcp, which avoids the browser CORS restriction on the
# MCP server.
#
# Usage:
#   ./start.sh https://<subdomain>.<domain>/mcp
#   MCP_URL=https://<subdomain>.<domain>/mcp ./start.sh
#   ./start.sh                  # reuse a running proxy / saved endpoint
#   ./start.sh --status
#   ./start.sh --stop
#   ./start.sh --restart
#
# Options:
#   --port N      Listen on port N (default: 8080)
#   --no-open     Do not try to open a browser
#   -h, --help    Show this help

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
HTML_FILE="$SCRIPT_DIR/index.html"
STATE_DIR="${TMPDIR:-/tmp}/mcp-remote-shell-$(id -u)"
PID_FILE="$STATE_DIR/proxy.pid"
PORT_FILE="$STATE_DIR/proxy.port"
URL_FILE="$STATE_DIR/proxy.upstream"
LOG_FILE="$STATE_DIR/proxy.log"
PROXY_PY="$STATE_DIR/proxy.py"
DEFAULT_PORT=8080

usage() {
  cat <<'EOF'
Usage:
  ./start.sh [MCP_URL] [--port N] [--no-open]
  ./start.sh --status | --stop | --restart

MCP_URL defaults to $MCP_URL / $MCP_ENDPOINT, or the upstream saved by a
previous run. If the local proxy is already running it is reused; if a
different URL or port is requested the managed proxy is restarted.

Options:
  --port N      Listen on port N (default: 8080)
  --no-open     Do not try to open a browser
  --status      Show whether the proxy is running
  --stop        Stop the background proxy
  --restart     Stop and start the background proxy
  -h, --help    Show this help
EOF
}

die() { echo "error: $*" >&2; exit 1; }

need_python() {
  command -v python3 >/dev/null 2>&1 || die "python3 is required"
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
ACTION="start"
URL_ARG="${MCP_URL:-${MCP_ENDPOINT:-}}"
PORT_VALUE="${PORT:-}"
PORT_SET=0
[ -n "$PORT_VALUE" ] && PORT_SET=1
OPEN_BROWSER=1
RESTART=0
[ "${NO_OPEN:-0}" = "1" ] && OPEN_BROWSER=0

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --status) ACTION="status"; shift ;;
    --stop) ACTION="stop"; shift ;;
    --restart) RESTART=1; shift ;;
    --no-open) OPEN_BROWSER=0; shift ;;
    --port)
      [ $# -ge 2 ] || die "--port requires a value"
      PORT_VALUE="$2"; PORT_SET=1; shift 2 ;;
    --port=*)
      PORT_VALUE="${1#*=}"; PORT_SET=1; shift ;;
    -*)
      die "unknown option: $1 (try --help)" ;;
    *)
      [ -z "${URL_ARG:-}" ] || die "multiple MCP URLs given"
      URL_ARG="$1"; shift ;;
  esac
done

if [ "$PORT_SET" = 1 ]; then
  case "$PORT_VALUE" in
    ''|*[!0-9]*) die "invalid port: $PORT_VALUE" ;;
  esac
  [ "$PORT_VALUE" -ge 1 ] && [ "$PORT_VALUE" -le 65535 ] || die "port out of range: $PORT_VALUE"
fi

need_python

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
normalize_url() {
  python3 - "$1" <<'PY'
import sys
from urllib.parse import urlsplit, urlunsplit

s = (sys.argv[1] or "").strip()
if not s:
    sys.exit(1)
if "://" not in s:
    s = "https://" + s
p = urlsplit(s)
if p.scheme not in ("http", "https") or not p.netloc:
    print("error: MCP URL must be http(s)://host/...", file=sys.stderr)
    sys.exit(1)
path = p.path
if path in ("", "/"):
    path = "/mcp"
elif path.endswith("/"):
    path = path.rstrip("/")
print(urlunsplit((p.scheme, p.netloc, path, p.query, "")))
PY
}

health_json() {
  local port="$1"
  [ -n "$port" ] || return 1
  python3 - "$port" <<'PY' 2>/dev/null
import sys, urllib.request
try:
    with urllib.request.urlopen(f"http://127.0.0.1:{sys.argv[1]}/__health", timeout=1.0) as r:
        sys.stdout.write(r.read().decode("utf-8", "replace"))
except Exception:
    sys.exit(1)
PY
}

json_field() {
  python3 -c 'import json, sys
try:
    d = json.loads(sys.argv[1])
    v = d.get(sys.argv[2], "")
except Exception:
    v = ""
print("" if v is None else v)' "$1" "$2" 2>/dev/null || true
}

health_is_ours() {
  [ -n "${1:-}" ] && [ "$(json_field "$1" service)" = "mcp-remote-shell-proxy" ]
}

port_free() {
  python3 - "$1" <<'PY'
import socket, sys
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
try:
    s.bind(("127.0.0.1", int(sys.argv[1])))
except OSError:
    sys.exit(1)
finally:
    s.close()
PY
}

find_free_port() {
  python3 - "$1" <<'PY'
import socket, sys
start = int(sys.argv[1])
for p in range(start, min(start + 100, 65536)):
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        s.bind(("127.0.0.1", p))
    except OSError:
        continue
    finally:
        s.close()
    print(p)
    sys.exit(0)
sys.exit(1)
PY
}

wait_health() {
  local port="$1" pid="$2"
  local i h
  for i in {1..60}; do
    if ! kill -0 "$pid" 2>/dev/null; then return 1; fi
    h="$(health_json "$port" 2>/dev/null || true)"
    if health_is_ours "$h" && [ "$(json_field "$h" pid)" = "$pid" ]; then
      return 0
    fi
    sleep 0.1
  done
  return 1
}

write_state() {
  local pid="$1" port="$2" upstream="$3"
  mkdir -p "$STATE_DIR"
  printf '%s\n' "$pid" > "$PID_FILE"
  printf '%s\n' "$port" > "$PORT_FILE"
  printf '%s\n' "$upstream" > "$URL_FILE"
}

stop_pid() {
  local pid="$1" port="${2:-}" h="" cmdline=""
  [ -n "$pid" ] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  if [ -n "$port" ]; then
    h="$(health_json "$port" 2>/dev/null || true)"
  fi
  if [ -n "$h" ] && health_is_ours "$h" && [ "$(json_field "$h" pid)" = "$pid" ]; then
    :
  elif [ -r "/proc/$pid/cmdline" ]; then
    cmdline="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)"
    [[ "$cmdline" == *proxy.py* ]] || {
      echo "warning: pid $pid does not look like the MCP proxy; not killing it" >&2
      return 1
    }
  else
    echo "warning: pid $pid does not look like the MCP proxy; not killing it" >&2
    return 1
  fi
  kill "$pid" 2>/dev/null || true
  local i
  for i in {1..30}; do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill -9 "$pid" 2>/dev/null || true
  fi
  return 0
}

stop_cmd() {
  local stopped=0 pid="" port="" h="" hp=""
  if [ -f "$PID_FILE" ]; then
    pid="$(cat "$PID_FILE" 2>/dev/null || true)"
    port="$(cat "$PORT_FILE" 2>/dev/null || true)"
    if [ -n "$pid" ] && stop_pid "$pid" "$port"; then
      stopped=1
    fi
  fi
  # Also catch a running proxy whose state files were removed or are stale.
  if [ "$stopped" = 0 ]; then
    for port in "$port" "$DEFAULT_PORT" "${PORT_VALUE:-}"; do
      [ -n "$port" ] || continue
      h="$(health_json "$port" 2>/dev/null || true)"
      if health_is_ours "$h"; then
        hp="$(json_field "$h" pid)"
        if [ -n "$hp" ] && stop_pid "$hp" "$port"; then
          stopped=1
          break
        fi
      fi
    done
  fi
  rm -f "$PID_FILE"
  if [ "$stopped" = 1 ]; then
    echo "Stopped MCP Remote Shell proxy."
  else
    echo "No running MCP Remote Shell proxy."
  fi
}

status_cmd() {
  local pid="" port="" h=""
  if [ -f "$PID_FILE" ]; then
    pid="$(cat "$PID_FILE" 2>/dev/null || true)"
    port="$(cat "$PORT_FILE" 2>/dev/null || true)"
  fi
  if [ -n "$port" ]; then
    h="$(health_json "$port" 2>/dev/null || true)"
  fi
  if ! health_is_ours "$h" && [ -z "$h" ]; then
    h="$(health_json "$DEFAULT_PORT" 2>/dev/null || true)"
    [ -n "$h" ] && port="$DEFAULT_PORT"
  fi
  if health_is_ours "$h"; then
    local hp hport hup
    hp="$(json_field "$h" pid)"
    hport="$(json_field "$h" port)"
    hup="$(json_field "$h" upstream)"
    echo "running (pid $hp) on http://localhost:${hport:-$port}/ -> $hup"
    exit 0
  fi
  echo "not running"
  exit 1
}

start_proxy() {
  local port="$1" upstream="$2" pid=""
  mkdir -p "$STATE_DIR"
  cat > "$PROXY_PY" <<'PY'
#!/usr/bin/env python3
"""Tiny same-origin static + MCP reverse proxy for the MCP Remote Shell page."""
import http.server
import json
import os
import sys
import urllib.error
import urllib.request


def main():
    if len(sys.argv) < 4:
        print("usage: proxy.py PORT UPSTREAM ROOT", file=sys.stderr)
        return 2
    port = int(sys.argv[1])
    upstream = sys.argv[2]
    root = sys.argv[3]

    class Handler(http.server.SimpleHTTPRequestHandler):
        def __init__(self, *args, **kwargs):
            super().__init__(*args, directory=root, **kwargs)

        def log_message(self, fmt, *args):
            sys.stderr.write("[proxy] " + (fmt % args) + "\n")
            sys.stderr.flush()

        def _json(self, obj, status=200):
            data = json.dumps(obj).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)

        def _proxy(self):
            length = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(length) if length else None
            keep = ("content-type", "accept", "mcp-session-id",
                    "mcp-protocol-version", "authorization")
            headers = {k: v for k, v in self.headers.items() if k.lower() in keep}
            req = urllib.request.Request(
                upstream, data=body, headers=headers, method=self.command)
            try:
                resp = urllib.request.urlopen(req, timeout=120)
                code = resp.status
                data = resp.read()
                ctype = resp.headers.get("Content-Type", "")
                hdrs = resp.headers
            except urllib.error.HTTPError as exc:
                code = exc.code
                data = exc.read()
                ctype = exc.headers.get("Content-Type", "")
                hdrs = exc.headers
            except Exception as exc:
                self._json({"error": "proxy request failed", "detail": str(exc)}, 502)
                return
            self.send_response(code)
            self.send_header("Content-Type", ctype or "application/octet-stream")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            for k in ("mcp-session-id", "mcp-protocol-version"):
                v = hdrs.get(k)
                if v:
                    self.send_header(k, v)
            self.end_headers()
            self.wfile.write(data)

        def _is_mcp(self):
            path = self.path.split("?", 1)[0]
            return path == "/mcp" or path.startswith("/mcp/")

        def do_GET(self):
            path = self.path.split("?", 1)[0]
            if path == "/__health":
                self._json({
                    "ok": True,
                    "service": "mcp-remote-shell-proxy",
                    "pid": os.getpid(),
                    "port": port,
                    "upstream": upstream,
                    "root": root,
                })
                return
            if self._is_mcp():
                return self._proxy()
            return super().do_GET()

        def do_HEAD(self):
            path = self.path.split("?", 1)[0]
            if path == "/__health":
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                return
            if self._is_mcp():
                return self._proxy()
            return super().do_HEAD()

        def do_POST(self):
            if self._is_mcp():
                return self._proxy()
            return self.send_error(405, "Method Not Allowed")

        def do_DELETE(self):
            if self._is_mcp():
                return self._proxy()
            return self.send_error(405, "Method Not Allowed")

    http.server.ThreadingHTTPServer.allow_reuse_address = True
    httpd = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
    print(f"[proxy] serving {root} at http://localhost:{port}/ -> {upstream}", flush=True)
    httpd.serve_forever()


if __name__ == "__main__":
    raise SystemExit(main())
PY
  {
    echo "--- $(date -u '+%Y-%m-%dT%H:%M:%SZ') starting proxy on port $port -> $upstream ---"
  } >> "$LOG_FILE"
  nohup python3 "$PROXY_PY" "$port" "$upstream" "$SCRIPT_DIR" >> "$LOG_FILE" 2>&1 < /dev/null &
  pid=$!
  disown "$pid" 2>/dev/null || true
  if ! wait_health "$port" "$pid"; then
    echo "error: proxy failed to start on port $port" >&2
    if [ -f "$LOG_FILE" ]; then
      echo "--- last log lines ---" >&2
      tail -n 20 "$LOG_FILE" >&2 || true
    fi
    kill "$pid" 2>/dev/null || true
    rm -f "$PID_FILE" "$PORT_FILE" "$URL_FILE"
    return 1
  fi
  write_state "$pid" "$port" "$upstream"
  return 0
}

open_browser() {
  local url="$1"
  [ "$OPEN_BROWSER" = 1 ] || return 0
  if command -v xdg-open >/dev/null 2>&1 && { [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; }; then
    (nohup xdg-open "$url" >/dev/null 2>&1 &) || true
  elif [ "$(uname -s)" = "Darwin" ] && command -v open >/dev/null 2>&1; then
    (nohup open "$url" >/dev/null 2>&1 &) || true
  elif command -v wslview >/dev/null 2>&1; then
    (nohup wslview "$url" >/dev/null 2>&1 &) || true
  fi
}

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------
if [ "$ACTION" = "status" ]; then
  status_cmd
fi

if [ "$ACTION" = "stop" ]; then
  stop_cmd
  exit 0
fi

[ -f "$HTML_FILE" ] || die "index.html not found next to start.sh ($HTML_FILE)"

mkdir -p "$STATE_DIR"

existing_pid="$(cat "$PID_FILE" 2>/dev/null || true)"
existing_port="$(cat "$PORT_FILE" 2>/dev/null || true)"
existing_upstream="$(cat "$URL_FILE" 2>/dev/null || true)"
existing_health=""
if [ -n "$existing_port" ]; then
  existing_health="$(health_json "$existing_port" 2>/dev/null || true)"
  health_is_ours "$existing_health" || existing_health=""
fi

if [ "$RESTART" = 1 ] && [ -n "$existing_health" ]; then
  rp="$(json_field "$existing_health" pid)"
  rport="$(json_field "$existing_health" port)"
  stop_pid "$rp" "$rport" || true
  existing_health=""
  existing_pid=""
fi

req_upstream=""
if [ -n "${URL_ARG:-}" ]; then
  if ! req_upstream="$(normalize_url "$URL_ARG")"; then
    die "invalid MCP URL: $URL_ARG"
  fi
fi

if [ "$PORT_SET" = 1 ]; then
  desired_port="$PORT_VALUE"
elif [ -n "$existing_port" ]; then
  desired_port="$existing_port"
else
  desired_port="$DEFAULT_PORT"
fi

REUSED=0
FINAL_PID=""
FINAL_PORT=""
FINAL_UPSTREAM=""

# 1. Reuse a healthy proxy tracked by state, unless a different URL/port was requested.
if [ -n "$existing_health" ]; then
  rp="$(json_field "$existing_health" pid)"
  rport="$(json_field "$existing_health" port)"
  rup="$(json_field "$existing_health" upstream)"
  if [ "$PORT_SET" = 1 ] && [ "$PORT_VALUE" != "$rport" ]; then
    th="$(health_json "$PORT_VALUE" 2>/dev/null || true)"
    if ! port_free "$PORT_VALUE" && ! health_is_ours "$th"; then
      die "port $PORT_VALUE is already in use by another process (choose another --port)"
    fi
    stop_pid "$rp" "$rport" || true
    existing_health=""
  elif [ -n "$req_upstream" ] && [ "$req_upstream" != "$rup" ]; then
    stop_pid "$rp" "$rport" || true
    existing_health=""
  else
    REUSED=1
    FINAL_PID="$rp"
    FINAL_PORT="$rport"
    FINAL_UPSTREAM="$rup"
    existing_upstream="$rup"
    write_state "$rp" "$rport" "$rup"
  fi
fi

# 2. No tracked service. If no upstream is known, probe the desired port for an
#    untracked proxy we started earlier (e.g. state files were cleaned).
if [ "$REUSED" = 0 ] && [ -z "$req_upstream" ] && [ -z "$existing_upstream" ]; then
  h="$(health_json "$desired_port" 2>/dev/null || true)"
  if health_is_ours "$h"; then
    REUSED=1
    FINAL_PID="$(json_field "$h" pid)"
    FINAL_PORT="$(json_field "$h" port)"
    FINAL_UPSTREAM="$(json_field "$h" upstream)"
    existing_upstream="$FINAL_UPSTREAM"
    write_state "$FINAL_PID" "$FINAL_PORT" "$FINAL_UPSTREAM"
  fi
fi

# 3. Start a fresh proxy if we are not reusing one.
if [ "$REUSED" = 0 ]; then
  if [ -n "$req_upstream" ]; then
    UPSTREAM="$req_upstream"
  elif [ -n "$existing_upstream" ]; then
    if ! UPSTREAM="$(normalize_url "$existing_upstream")"; then
      die "saved MCP URL is invalid: $existing_upstream"
    fi
  else
    echo "error: an MCP endpoint URL is required the first time." >&2
    echo >&2
    usage >&2
    exit 1
  fi

  PORT="$desired_port"
  h="$(health_json "$PORT" 2>/dev/null || true)"
  if health_is_ours "$h"; then
    hp="$(json_field "$h" pid)"
    hport="$(json_field "$h" port)"
    hup="$(json_field "$h" upstream)"
    if [ "$hup" = "$UPSTREAM" ]; then
      REUSED=1
      FINAL_PID="$hp"
      FINAL_PORT="$hport"
      FINAL_UPSTREAM="$hup"
      write_state "$hp" "$hport" "$hup"
    elif [ -n "$req_upstream" ] || [ "$RESTART" = 1 ]; then
      stop_pid "$hp" "$hport" || true
    else
      # No explicit URL: keep the already-running proxy rather than killing it.
      REUSED=1
      FINAL_PID="$hp"
      FINAL_PORT="$hport"
      FINAL_UPSTREAM="$hup"
      existing_upstream="$hup"
      write_state "$hp" "$hport" "$hup"
    fi
  elif ! port_free "$PORT"; then
    if [ "$PORT_SET" = 1 ]; then
      die "port $PORT is already in use by another process (choose --port)"
    fi
    if ! PORT="$(find_free_port "$((PORT + 1))")"; then
      die "could not find a free port near $desired_port"
    fi
    echo "Port $desired_port is busy; using port $PORT instead."
  fi

  if [ "$REUSED" = 0 ]; then
    if ! start_proxy "$PORT" "$UPSTREAM"; then
      exit 1
    fi
    FINAL_PID="$(cat "$PID_FILE")"
    FINAL_PORT="$PORT"
    FINAL_UPSTREAM="$UPSTREAM"
  fi
fi

PAGE_URL="http://localhost:${FINAL_PORT}/"
if [ "$REUSED" = 1 ]; then
  echo "MCP Remote Shell proxy already running (pid $FINAL_PID)"
else
  echo "MCP Remote Shell proxy started (pid $FINAL_PID)"
fi
echo "  page     : $PAGE_URL"
echo "  endpoint : /mcp  ->  $FINAL_UPSTREAM"
echo "  log      : $LOG_FILE"
echo "  stop     : $SCRIPT_DIR/start.sh --stop"

open_browser "$PAGE_URL"
