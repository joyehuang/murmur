#!/usr/bin/env bash
# Starts the server on this Mac only. It has no login of its own: put authentication in front before exposing it.
set -euo pipefail
cd "$(dirname "$0")"
if [[ -f .env ]]; then set -a; source .env; set +a; fi
# macOS allows only 256 open files by default.
ulimit -n 8192 2>/dev/null || true
exec .venv/bin/uvicorn server:app --host 127.0.0.1 --port "${PORT:-8765}"
