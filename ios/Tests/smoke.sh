#!/bin/sh
set -eu
gateway=${1:?Pass the current kraken-sync-dev binary}
case "$gateway" in /*) ;; *) gateway="$PWD/$gateway" ;; esac
test -x "$gateway" || { echo "Gateway executable missing" >&2; exit 1; }
cd "$(dirname "$0")/.."
fixture=$(mktemp -d)
cleanup() {
    if [ -n "${gateway_pid:-}" ]; then kill "$gateway_pid" 2>/dev/null || true; fi
    rm -rf "$fixture"
}
trap cleanup EXIT
key=$(openssl rand -hex 32)
(umask 077; printf '%s' "$key" > "$fixture/key")
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
origin="http://127.0.0.1:$port"
env -i HOME="$fixture" PATH="$PATH" KRAKEN_SYNC_AUTH=key KRAKEN_SYNC_PORT="$port" KRAKEN_SYNC_ORIGIN="$origin" \
    KRAKEN_SYNC_TOKEN_FILE="$fixture/key" "$gateway" > "$fixture/gateway.log" 2>&1 &
gateway_pid=$!
for attempt in 1 2 3 4 5; do
    kill -0 "$gateway_pid" 2>/dev/null || { cat "$fixture/gateway.log" >&2; exit 1; }
    if curl --noproxy "*" -fsS "$origin/session" >/dev/null 2>&1; then break; fi
    sleep 1
done
curl --noproxy "*" -fsS "$origin/session" >/dev/null
xcrun swift run --disable-automatic-resolution --skip-update --scratch-path "$fixture/swift-build" -j 2 KrakenWireSmoke "$origin" "$key"

# Reuse the compiled Swift client against an isolated owner-mode gateway.
kill "$gateway_pid"
wait "$gateway_pid" || true
gateway_pid=
fixture=$(cd "$fixture" && pwd -P)
mkdir -m 700 "$fixture/project"
(umask 077; printf '{"projects":[{"id":"offline","title":"Test","folder":"%s/project"}]}\n' "$fixture" > "$fixture/projects.json")
env -i HOME="$fixture" PATH="$PATH" KRAKEN_SYNC_AUTH=ntka KRAKEN_SYNC_PORT="$port" \
    KRAKEN_SYNC_ORIGIN=https://kraken.example.test KRAKEN_SYNC_OWNER_SUB=owner-fixture \
    KRAKEN_SYNC_TOKEN_FILE="$fixture/key" KRAKEN_SYNC_ENGINE=claude-chat-only \
    KRAKEN_SYNC_WORKSPACES_FILE="$fixture/projects.json" KRAKEN_SYNC_STATE_DIR="$fixture/state" \
    "$gateway" > "$fixture/hosted.log" 2>&1 &
gateway_pid=$!
for attempt in 1 2 3 4 5; do
    kill -0 "$gateway_pid" 2>/dev/null || { cat "$fixture/hosted.log" >&2; exit 1; }
    if curl --noproxy "*" -fsS "$origin/healthz" >/dev/null 2>&1; then break; fi
    sleep 1
done
curl --noproxy "*" -fsS "$origin/healthz" >/dev/null
"$fixture/swift-build/debug/KrakenWireSmoke" --enrollment "$origin" "$fixture" "$gateway"
