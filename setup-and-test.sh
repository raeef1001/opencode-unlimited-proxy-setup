#!/usr/bin/env bash
# setup-and-test.sh
#
# One-shot setup + test for opencode-unlimited-proxy on a fresh server:
#   1. Generates stack/.env if missing (random key/password, first free
#      loopback ports from 8080/8081) and starts the gateway stack
#   2. Shows this server's public IP(s)
#   3. Shows the egress IP(s)/blocks the WARP pool is using
#   4. Shows the free-tier fingerprint the engine sends upstream
#   5. Runs a free-LLM ping test through the gateway and shows the result
#   6. Asks yes/no: if yes, opens OpenCode (TUI in a terminal, one-shot
#      test when stdin is piped) configured ONLY for this gateway, with
#      its config/cache/state kept inside this folder.
#
# Nothing outside this script's folder is modified by the OpenCode launch
# (OPENCODE_CONFIG / OPENCODE_CONFIG_DIR / XDG_CACHE_HOME / XDG_DATA_HOME
# all point inside ./opencode-home and ./.cache / ./.local).
#
# NOTE: creating a fresh .env sets WARP_ACCEPT_TOS=1 so the gateway can
# start. Read Cloudflare's WARP terms first:
#   https://www.cloudflare.com/application/terms/

set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STACK="$ROOT_DIR/stack"
LOGS="$ROOT_DIR/logs"
PROJECT="ofu-setup"
PROVIDER="opencode-unlimited-proxy"
mkdir -p "$LOGS"

section() { printf '\n=== %s ===\n' "$*"; }
kv() { printf '%-30s %s\n' "$1" "$2"; }

# ---------------------------------------------------------------- setup
section "0. Server setup"
kv "Setup folder" "$ROOT_DIR"
kv "Stack" "$STACK"

if [ ! -f "$STACK/docker-compose.yml" ]; then
    echo "ERROR: stack/docker-compose.yml not found next to this script."
    exit 1
fi

# Preflight: fail early with install instructions, not a cryptic error later.
MISSING=0
for cmd in docker curl python3 openssl; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "MISSING: $cmd"
        MISSING=1
    fi
done
if command -v docker >/dev/null 2>&1 && ! docker compose version >/dev/null 2>&1; then
    echo "MISSING: docker compose plugin"
    MISSING=1
fi
if [ "$MISSING" = "1" ]; then
    cat <<'EOF'

Install Docker first. On Debian/Ubuntu, as root:

  curl -fsSL https://get.docker.com -o /tmp/get-docker.sh && sh /tmp/get-docker.sh
  systemctl enable --now docker        # if systemd is available
  docker --version && docker compose version

Other systems: https://docs.docker.com/engine/install/

Then run this script again.
EOF
    exit 1
fi

# Pick a free loopback port at/above $1 (used only for a fresh .env).
pick_port() {
    p="$1"
    while ss -ltn 2>/dev/null | grep -qE ":${p}[[:space:]]"; do p=$((p + 1)); done
    echo "$p"
}

if [ ! -f "$STACK/.env" ]; then
    API_PORT="$(pick_port 8080)"
    # 8081 is the seed config's original WebUI port. Using it for the API
    # makes config-init's sequential port rewrites collide BOTH listeners
    # onto the WebUI port (engine crash-loops on bind). Skip straight to 8082.
    [ "$API_PORT" = "8081" ] && API_PORT="$(pick_port 8082)"
    WEBUI_PORT="$(pick_port $((API_PORT + 1)))"
    KEY="sk-ofu-$(openssl rand -hex 16)"
    PASS="$(openssl rand -hex 12)"
    cat > "$STACK/.env" <<EOF
WARP_ACCEPT_TOS=1
OPENCODE2API_SERVER_KEYS=$KEY
WEBUI_USERNAME=admin
WEBUI_PASSWORD=$PASS
LISTEN_PORT=$API_PORT
WEBUI_PORT=$WEBUI_PORT
WARP_POOL_SIZE=4
WARP_SOURCE_IPV6=
EOF
    chmod 600 "$STACK/.env"
    echo "Created stack/.env (generated key/password, ports $API_PORT/$WEBUI_PORT)."
else
    echo "Reusing existing stack/.env"
fi

KEY="$(grep '^OPENCODE2API_SERVER_KEYS=' "$STACK/.env" | cut -d= -f2-)"
API_PORT="$(grep '^LISTEN_PORT=' "$STACK/.env" | cut -d= -f2-)"; API_PORT="${API_PORT:-8080}"
WEBUI_PORT="$(grep '^WEBUI_PORT=' "$STACK/.env" | cut -d= -f2-)"; WEBUI_PORT="${WEBUI_PORT:-8081}"
BASE="http://127.0.0.1:$API_PORT"
echo "Starting isolated stack (compose project: $PROJECT)..."
(cd "$STACK" && docker compose -p "$PROJECT" up -d) >"$LOGS/compose-up.log" 2>&1 || {
    echo "ERROR: docker compose up failed"; tail -20 "$LOGS/compose-up.log"; exit 1; }

echo "Waiting for engine + WARP pool..."
READY=0
for _ in $(seq 1 30); do
    H="$(curl -s -m 10 "$BASE/healthz" 2>/dev/null || true)"
    WARP_STATUS="$(printf '%s' "$H" | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("warp",{}).get("status",""))
except Exception: print("")' 2>/dev/null)"
    if [ "$WARP_STATUS" = "ready" ]; then READY=1; break; fi
    sleep 10
done
curl -s -m 10 "$BASE/healthz" > "$LOGS/healthz.json" 2>/dev/null || true
ENGINE_VER="$(python3 -c 'import json; print(json.load(open("'$LOGS/healthz.json'")).get("version","unknown"))' 2>/dev/null || echo unknown)"
WARP_LINE="$(python3 -c 'import json; w=json.load(open("'$LOGS/healthz.json'")).get("warp",{}); print("active=%s standby=%s cooling=%s size=%s" % (w.get("active"), w.get("standby"), w.get("cooling"), w.get("size")))' 2>/dev/null || echo 'unknown')"
if [ "$READY" != "1" ]; then
    echo "ERROR: WARP pool not ready (status: ${WARP_STATUS:-none}). Recent engine logs:"
    docker logs ofu-engine 2>&1 | tail -20
    exit 1
fi
echo "Engine ready: version=$ENGINE_VER warp: $WARP_LINE"

# ------------------------------------------------------------------- IPs
section "1. IP addresses"
SERVER_IPV4="$(curl -s -m 10 https://api.ipify.org 2>/dev/null || echo unknown)"
kv "Server public IPv4 (direct)" "$SERVER_IPV4"
echo "Server global IPv6 address(es):"
ip -6 addr show scope global 2>/dev/null | grep -oE 'inet6 [^ ]+' | awk '{print "  - " $2}' || echo "  (none)"
kv "Gateway API (loopback only)" "$BASE/v1"
kv "Gateway dashboard (loopback)" "http://127.0.0.1:$WEBUI_PORT"

echo "Isolated system egress (WARP exits, from engine logs):"
EGRESS="$(docker logs ofu-engine 2>&1 | grep -oE 'ready at [0-9a-fA-F:]+' | awk '{print $3}' | sort -u || true)"
if [ -n "$EGRESS" ]; then
    printf '%s\n' "$EGRESS" | python3 -c '
import sys
seen = {}
for line in sys.stdin:
    a = line.strip()
    if not a: continue
    prefix = ":".join(a.split(":")[:4]) + "::/64"
    seen.setdefault(prefix, a)
for p in sorted(seen):
    print(f"  /64 block {p}   e.g. {seen[p]}")
print(f"  -> {len(seen)} distinct egress block(s) seen in logs")'
else
    echo "  (no 'ready at' egress lines in logs yet)"
fi

# ------------------------------------------------------------ fingerprint
section "2. Fingerprint the engine sends upstream (free tier)"
python3 - "$STACK/config.json" "$ENGINE_VER" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
print(f"  Engine version (healthz) : {sys.argv[2]}")
print(f"  anonymous upstream       : {c.get('anonymous')}  -> {c.get('upstream',{}).get('anonymous')}")
print(f"  free_only                : {c.get('models',{}).get('free_only')}")
print(f"  warp pool                : enabled={c.get('warp',{}).get('enabled')} stack={c.get('warp',{}).get('stack')} pool_size={c.get('warp',{}).get('pool_size')} source_ipv6={c.get('warp',{}).get('source_ipv6')!r}")
print(f"  retry.max_attempts       : {c.get('retry',{}).get('max_attempts')}")
PY
cat <<'EOF'
  Gate 1  User-Agent          : opencode/<version >= 1.18.0> ... (engine-internal;
                                  exact string is minted inside the engine binary
                                  and is not exposed by its API)
  Gate 2  Session header      : x-opencode-session: ses_<canonical descending id>
                                  12 hex chars (timestamp-encoded, first 12 end
                                  in "ffe") + 14 base62 chars, stable per session
  Gate 3  Tools               : a tool named exactly "read" is injected upstream
                                  (caller tools preserved; plain zero-tool chat
                                  requests otherwise get 403)
  Gate 4  Streaming           : stream forced to true upstream; SSE is
                                  reassembled for non-streaming callers
  Upstream auth               : Authorization: Bearer public (anonymous path)
  Local auth (you -> gateway) : Bearer <server key from repo/stack/.env>
EOF

# ------------------------------------------------------------------ ping
section "3. Free-LLM ping test (through the isolated gateway)"
curl -s -m 30 "$BASE/v1/models" -H "Authorization: Bearer $KEY" > "$LOGS/models.json" || true
MODEL="$(python3 - "$LOGS/models.json" <<'PY'
import json, sys
try:
    ids = [m["id"] for m in json.load(open(sys.argv[1])).get("data", [])]
except Exception:
    ids = []
for pref in ("deepseek-v4.1-flash-free", "big-pickle"):
    if pref in ids:
        print(pref); break
else:
    print(ids[0] if ids else "")
PY
)"
MODEL_COUNT="$(python3 -c 'import json; print(len(json.load(open("'$LOGS/models.json'")).get("data",[])))' 2>/dev/null || echo 0)"
kv "Models returned" "$MODEL_COUNT"
kv "Ping model" "${MODEL:-<none>}"

PING_OK=0
PING_TIME=""
if [ -n "$MODEL" ]; then
    for attempt in 1 2 3 4 5; do
        code="$(curl -s -m 120 -o "$LOGS/ping-body.json" -w '%{http_code} %{time_total}' \
            "$BASE/v1/chat/completions" \
            -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' \
            -d "{\"model\":\"$MODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"Reply with exactly: PONG\"}],\"stream\":false,\"max_tokens\":200}" 2>/dev/null || echo '000 0')"
        http="${code%% *}"; secs="${code##* }"
        ans="$(python3 - "$LOGS/ping-body.json" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    m = d["choices"][0]["message"]
    print(((m.get("content") or "") + (m.get("reasoning_content") or "")).strip())
except Exception:
    try: print("ERROR: " + str(d.get("error", {}).get("message", ""))[:120])
    except Exception: print("ERROR: unparsable response")
PY
)"
        echo "  attempt $attempt: HTTP $http in ${secs}s -> ${ans:0:80}"
        case "$ans" in
            *PONG*) PING_OK=1; PING_TIME="$secs"; break ;;
        esac
        sleep 8   # give the pool time to rotate off exhausted exits
    done
fi

# --------------------------------------------------------------- summary
section "4. Result summary"
{
    kv "Engine version" "$ENGINE_VER"
    kv "Server public IPv4 (direct)" "$SERVER_IPV4"
    kv "Gateway API" "$BASE/v1"
    kv "WARP pool" "$WARP_LINE"
    kv "Models available" "$MODEL_COUNT"
    if [ "$PING_OK" = "1" ]; then
        kv "Free-LLM ping test" "PASS (model=$MODEL, ${PING_TIME}s)"
    else
        kv "Free-LLM ping test" "FAIL/INCONCLUSIVE (see attempts above; quota is per egress /64, resets 00:00 UTC)"
    fi
} | tee "$LOGS/last-run-summary.txt"

# ---------------------------------------------------------------- prompt
section "5. Open OpenCode with this isolated setup?"
printf 'Open OpenCode now using the isolated gateway above? [y/N] '
read -r ans || ans=""
case "$(printf '%s' "$ans" | tr '[:upper:]' '[:lower:]')" in
    y|yes)
        CFG_DIR="$ROOT_DIR/opencode-home"
        CFG="$CFG_DIR/opencode.jsonc"
        mkdir -p "$CFG_DIR" "$ROOT_DIR/.cache" "$ROOT_DIR/.local/share"
        python3 - "$LOGS/models.json" "$CFG" "$BASE" "$KEY" "$MODEL" <<'PY'
import json, sys
models_path, out_path, base, key, model = sys.argv[1:6]
try: ids = [m["id"] for m in json.load(open(models_path)).get("data", [])]
except Exception: ids = []
cfg = {
    "model": f"opencode-unlimited-proxy/{model}",
    "provider": {
        "opencode-unlimited-proxy": {
            "npm": "@ai-sdk/openai-compatible",
            "name": "opencode-unlimited-proxy (isolated)",
            "options": {"baseURL": f"{base}/v1", "apiKey": key},
            "models": {i: {} for i in ids},
        }
    },
}
json.dump(cfg, open(out_path, "w"), indent=2)
print(f"Wrote isolated OpenCode config: {out_path}")
PY
        if ! command -v opencode >/dev/null 2>&1; then
            echo "opencode CLI not found in PATH. Config is ready at: $CFG"
            echo "Install OpenCode, then run:"
            echo "  OPENCODE_CONFIG=$CFG opencode --standalone --model $PROVIDER/$MODEL"
            exit 0
        fi
        export OPENCODE_CONFIG="$CFG"
        export OPENCODE_CONFIG_DIR="$CFG_DIR"
        export XDG_CACHE_HOME="$ROOT_DIR/.cache"
        export XDG_DATA_HOME="$ROOT_DIR/.local/share"
        cd "$ROOT_DIR"
        # --standalone is required: without it OpenCode v2 talks to its
        # background service, which ignores OPENCODE_CONFIG/XDG isolation
        # env vars (models then show as "unavailable").
        if [ -t 0 ] && [ -t 1 ]; then
            echo "Launching OpenCode TUI with the isolated gateway (model: $PROVIDER/$MODEL)..."
            exec opencode --standalone --model "$PROVIDER/$MODEL"
        else
            echo "Non-interactive stdin detected: running a one-shot 'opencode run' instead of the TUI..."
            timeout 240 opencode --standalone run --auto --model "$PROVIDER/$MODEL" "Reply with exactly: PONG"
            rc=$?
            echo "opencode run exit code: $rc"
            exit $rc
        fi
        ;;
    *)
        echo "Not launching OpenCode."
        echo "The isolated gateway is still running at $BASE/v1"
        echo "Stop it:  (cd \"$STACK\" && docker compose -p $PROJECT down -v)"
        echo "Delete everything:  rm -rf \"$ROOT_DIR\""
        [ "$PING_OK" = "1" ] && exit 0 || exit 1
        ;;
esac
