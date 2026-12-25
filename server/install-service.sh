#!/usr/bin/env bash
# Runs the server at login and starts it again whenever it stops. `install-service.sh remove` undoes this.
set -euo pipefail
cd "$(dirname "$0")"

LABEL="${MURMUR_SERVICE_LABEL:-app.murmur.server}"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
DOMAIN="gui/$(id -u)"
PORT="${PORT:-8765}"

launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
if [[ "${1:-}" == remove ]]; then
  rm -f "$PLIST"
  echo "Removed $LABEL"
  exit 0
fi

[[ -x .venv/bin/uvicorn ]] || { echo "Create .venv first, see README.md" >&2; exit 1; }
if lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1; then
  echo "Port $PORT is already in use. Stop that server first." >&2
  exit 1
fi

mkdir -p "$(dirname "$PLIST")" "$HOME/Library/Logs"
rm -f "$PLIST"
buddy() { /usr/libexec/PlistBuddy -c "$1" "$PLIST" >/dev/null; }
buddy "Add :Label string $LABEL"
buddy "Add :ProgramArguments array"
buddy "Add :ProgramArguments:0 string $PWD/run.sh"
buddy "Add :EnvironmentVariables dict"
buddy "Add :EnvironmentVariables:MURMUR_SERVER string 1"
buddy "Add :EnvironmentVariables:PORT string $PORT"
buddy "Add :EnvironmentVariables:PYTHONUNBUFFERED string 1"
buddy "Add :RunAtLoad bool true"
buddy "Add :KeepAlive bool true"
buddy "Add :ThrottleInterval integer 5"
# launchd's default of 256 open files is too low for a server with SQLite and many short requests.
buddy "Add :SoftResourceLimits dict"
buddy "Add :SoftResourceLimits:NumberOfFiles integer 8192"
buddy "Add :HardResourceLimits dict"
buddy "Add :HardResourceLimits:NumberOfFiles integer 16384"
buddy "Add :StandardOutPath string $HOME/Library/Logs/murmur-server.log"
buddy "Add :StandardErrorPath string $HOME/Library/Logs/murmur-server.log"

launchctl bootstrap "$DOMAIN" "$PLIST"
echo "Started $LABEL on http://127.0.0.1:$PORT (log: ~/Library/Logs/murmur-server.log)"
