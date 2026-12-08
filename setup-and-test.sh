#!/usr/bin/env bash
# setup-and-test.sh
#
# One-shot setup + test for opencode-unlimited-proxy on a fresh server:
#   0. Auto-installs missing prerequisites on fresh Debian/Ubuntu
#      (curl/python3/openssl/Docker+compose; needs root or sudo.
#      Set OFU_NO_AUTOINSTALL=1 to disable.) Restricted containers
#      where namespaces are not permitted automatically use the
#      standalone engine binary instead (OFU_MODE=auto|docker|binary).
#   1. Generates stack/.env if missing (random key/password, first free
#      loopback ports from 8080/8081) and starts the gateway stack
#   2. Shows this server's public IP(s)
#   3. Shows the egress IP(s)/blocks the WARP pool is using
#   4. Shows the free-tier fingerprint the engine sends upstream
#   5. Runs a free-LLM ping test through the gateway and shows the result
#   6. If the ping passed, automatically opens OpenCode (TUI in a
#      terminal, one-shot test when stdin is piped) configured ONLY for
#      this gateway, config/cache/state inside this folder.
#      Set NO_OPENCODE=1 to skip the launch.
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
trap 'echo; echo "Interrupted. A background dockerd may still be coming up - just run this script again."; exit 130' INT
SUDO=""
if [ "$(id -u)" != "0" ] && command -v sudo >/dev/null 2>&1; then SUDO="sudo"; fi

section() { printf '\n=== %s ===\n' "$*"; }
kv() { printf '%-30s %s\n' "$1" "$2"; }

# Space-separated list of distinct egress /64 blocks registered so far,
# parsed from the engine log (binary mode: logs/engine.log, else docker logs).
seen_blocks() {
    if [ "${MODE:-docker}" = "binary" ]; then
        [ -f "$LOGS/engine.log" ] && grep -oE 'ready at [0-9a-fA-F:]+' "$LOGS/engine.log" 2>/dev/null | awk '{print $3}'
    else
        docker logs ofu-engine 2>&1 | grep -oE 'ready at [0-9a-fA-F:]+' | awk '{print $3}'
    fi | python3 -c '
import sys
seen = []
for line in sys.stdin:
    a = line.strip()
    if a:
        p = ":".join(a.split(":")[:4]) + "::/64"
        if p not in seen: seen.append(p)
print(" ".join(seen))'
}

# ---------------------------------------------------------------- setup
section "0. Server setup"
kv "Setup folder" "$ROOT_DIR"
kv "Stack" "$STACK"

if [ ! -f "$STACK/docker-compose.yml" ]; then
    echo "ERROR: stack/docker-compose.yml not found next to this script."
    exit 1
fi

# Preflight: on a fresh Debian/Ubuntu server, install missing tools
# (Docker included) automatically. Set OFU_NO_AUTOINSTALL=1 to disable.
bins_ok() {
    command -v docker >/dev/null 2>&1 || return 1
    docker compose version >/dev/null 2>&1 || return 1
    command -v curl >/dev/null 2>&1 || return 1
    command -v python3 >/dev/null 2>&1 || return 1
    command -v openssl >/dev/null 2>&1 || return 1
    return 0
}
daemon_ok() { docker info >/dev/null 2>&1; }
ensure_daemon() {
    command -v docker >/dev/null 2>&1 || return 1
    daemon_ok && return 0
    echo "Docker daemon is not reachable - trying to start it..."
    if command -v systemctl >/dev/null 2>&1; then
        $SUDO systemctl enable --now docker >/dev/null 2>&1 || true
    fi
    if ! daemon_ok && command -v service >/dev/null 2>&1; then
        $SUDO service docker start >/dev/null 2>&1 || true
    fi
    for _ in $(seq 1 15); do daemon_ok && return 0; sleep 2; done
    if ! daemon_ok && command -v dockerd >/dev/null 2>&1; then
        echo "No working service manager - starting dockerd detached in the background..."
        if command -v setsid >/dev/null 2>&1; then
            nohup $SUDO setsid dockerd >"$LOGS/dockerd.log" 2>&1 </dev/null &
        else
            nohup $SUDO dockerd >"$LOGS/dockerd.log" 2>&1 </dev/null &
        fi
        for _ in $(seq 1 15); do daemon_ok && return 0; sleep 2; done
        echo "dockerd (default storage) did not come up - retrying with vfs storage (for containers without privileges)..."
        command -v pkill >/dev/null 2>&1 && pkill dockerd >/dev/null 2>&1 || true
        sleep 2
        if command -v setsid >/dev/null 2>&1; then
            nohup $SUDO setsid dockerd --storage-driver=vfs --iptables=false --ip6tables=false --bridge=none >"$LOGS/dockerd-vfs.log" 2>&1 </dev/null &
        else
            nohup $SUDO dockerd --storage-driver=vfs --iptables=false --ip6tables=false --bridge=none >"$LOGS/dockerd-vfs.log" 2>&1 </dev/null &
        fi
        for _ in $(seq 1 15); do daemon_ok && return 0; sleep 2; done
    fi
    return 1
}
MODE="${OFU_MODE:-auto}"
if [ "$MODE" = "auto" ]; then
    MODE="docker"
    if [ "$(id -u)" = "0" ] && ! unshare --mount true >/dev/null 2>&1; then
        MODE="binary"
        echo "Restricted container detected (unshare --mount is not permitted): using the standalone engine binary - Docker is not needed."
    fi
fi
case "$MODE" in
    docker|binary) ;;
    *) echo "ERROR: OFU_MODE must be auto, docker or binary (got '$MODE')"; exit 1 ;;
esac
if [ "$MODE" = "docker" ]; then
if ! bins_ok; then
    echo "Missing prerequisites (docker/compose/curl/python3/openssl) - installing..."
    if [ "${OFU_NO_AUTOINSTALL:-0}" = "1" ]; then
        echo "OFU_NO_AUTOINSTALL=1 set: not installing anything."
    elif command -v apt-get >/dev/null 2>&1; then
        SUDO=""
        if [ "$(id -u)" != "0" ]; then
            command -v sudo >/dev/null 2>&1 && SUDO="sudo" || {
                echo "ERROR: need root (or sudo) to install Docker on a fresh server."
                echo "Re-run as root, or install Docker manually: https://docs.docker.com/engine/install/"
                exit 1
            }
        fi
        $SUDO apt-get update
        $SUDO apt-get install -y ca-certificates curl python3 openssl iproute2
        if ! command -v docker >/dev/null 2>&1; then
            echo "Installing Docker via the official convenience script..."
            curl -fsSL https://get.docker.com -o /tmp/get-docker.sh && $SUDO sh /tmp/get-docker.sh || \
                $SUDO apt-get install -y docker.io docker-compose-v2
        fi
        # Daemon start is handled by ensure_daemon below.
        if ! docker compose version >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1; then
            $SUDO apt-get install -y docker-compose-v2 >/dev/null 2>&1 || true
        fi
    fi
fi
ensure_daemon || true
if ! bins_ok; then
    cat <<'EOF'

ERROR: prerequisites still missing. On Debian/Ubuntu, as root:

  curl -fsSL https://get.docker.com -o /tmp/get-docker.sh && sh /tmp/get-docker.sh
  systemctl enable --now docker        # if systemd is available
  docker --version && docker compose version

Other systems: https://docs.docker.com/engine/install/

Then run this script again.
EOF
    exit 1
fi
if ! daemon_ok; then
    echo "Docker daemon is not reachable (docker info fails):"
    for f in "$LOGS"/dockerd*.log; do
        if [ -f "$f" ]; then echo "--- $f (last 30 lines) ---"; tail -30 "$f"; fi
    done
    if [ "${OFU_MODE:-auto}" = "docker" ]; then
        cat <<'EOF'

This usually means the machine is an unprivileged container without
systemd (PID 1 is not systemd), so dockerd cannot start normally.
Options:
  1. Use a real VM/VPS with systemd (recommended), or a privileged container.
  2. Or start dockerd manually in another terminal and watch its log:
       dockerd --storage-driver=vfs --iptables=false --ip6tables=false --bridge=none
     If that stays up, run this script again.
EOF
        exit 1
    fi
    echo "Falling back to the standalone engine binary (no Docker needed)."
    MODE="binary"
else
    echo "Prerequisites OK (docker, compose, curl, python3, openssl; daemon reachable)."
fi
fi # end docker-mode prerequisites
if [ "$MODE" = "binary" ]; then
    BIN_MISSING=0
    for cmd in curl python3 openssl; do
        command -v "$cmd" >/dev/null 2>&1 || { echo "MISSING: $cmd"; BIN_MISSING=1; }
    done
    if [ "$BIN_MISSING" = "1" ] && command -v apt-get >/dev/null 2>&1 && [ "${OFU_NO_AUTOINSTALL:-0}" != "1" ]; then
        $SUDO apt-get update
        $SUDO apt-get install -y ca-certificates curl python3 openssl iproute2
        BIN_MISSING=0
        for cmd in curl python3 openssl; do command -v "$cmd" >/dev/null 2>&1 || BIN_MISSING=1; done
    fi
    if [ "$BIN_MISSING" = "1" ]; then
        echo "ERROR: binary mode needs curl, python3 and openssl. Install them (e.g. apt-get install -y curl python3 openssl) and re-run."
        exit 1
    fi
    echo "Prerequisites OK for binary mode (curl, python3, openssl; no Docker needed)."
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
WARP_POOL_SIZE=8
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
STOP_HINT="(cd \"$STACK\" && docker compose -p $PROJECT down -v)"
start_binary() {
    BIN_DIR="$ROOT_DIR/engine-bin"; DATA_DIR="$ROOT_DIR/engine-data"
    mkdir -p "$BIN_DIR" "$DATA_DIR"
    ENGINE_TAG="$(grep -oE 'opencode2api:v[0-9.]+' "$STACK/generate-compose.py" | head -1 | cut -d: -f2)"
    ENGINE_TAG="${ENGINE_TAG:-v1.5.2}"
    case "$(uname -m)" in
        x86_64|amd64) ARCH=amd64 ;;
        aarch64|arm64) ARCH=arm64 ;;
        *) echo "ERROR: standalone binary not published for arch $(uname -m); use Docker mode (OFU_MODE=docker) on a VM/VPS."; exit 1 ;;
    esac
    ASSET="opencode2api_${ENGINE_TAG}_linux_${ARCH}.tar.gz"
    if [ ! -x "$BIN_DIR/opencode2api" ]; then
        echo "Downloading engine binary $ASSET ..."
        curl -fsSL -o "$BIN_DIR/$ASSET" "https://github.com/jasonxu114514/opencode2api/releases/download/${ENGINE_TAG}/${ASSET}" || { echo "ERROR: binary download failed"; exit 1; }
        curl -fsSL -o "$BIN_DIR/$ASSET.sha256" "https://github.com/jasonxu114514/opencode2api/releases/download/${ENGINE_TAG}/${ASSET}.sha256" && (cd "$BIN_DIR" && sha256sum -c "$ASSET.sha256") || echo "WARNING: engine binary checksum could not be verified"
        tar -xzf "$BIN_DIR/$ASSET" -C "$BIN_DIR"
        SRC_BIN="$(find "$BIN_DIR" -name opencode2api -type f | head -1)"
        [ -n "$SRC_BIN" ] && cp "$SRC_BIN" "$BIN_DIR/opencode2api" && chmod +x "$BIN_DIR/opencode2api"
    fi
    [ -x "$BIN_DIR/opencode2api" ] || { echo "ERROR: engine binary missing after download"; exit 1; }
    WARP_SRC="$(grep '^WARP_SOURCE_IPV6=' "$STACK/.env" | cut -d= -f2-)"
    POOL_SZ="$(grep '^WARP_POOL_SIZE=' "$STACK/.env" | cut -d= -f2-)"; POOL_SZ="${POOL_SZ:-4}"
    WEBUI_USER="$(grep '^WEBUI_USERNAME=' "$STACK/.env" | cut -d= -f2-)"; WEBUI_USER="${WEBUI_USER:-admin}"
    WEBUI_PASS="$(grep '^WEBUI_PASSWORD=' "$STACK/.env" | cut -d= -f2-)"; WEBUI_PASS="${WEBUI_PASS:-changeme-changeme}"
    python3 - "$STACK/config.json" "$DATA_DIR/config.json" "$KEY" "$API_PORT" "$WEBUI_PORT" "$WEBUI_USER" "$WEBUI_PASS" "$WARP_SRC" "$POOL_SZ" <<'PY'
import json, sys
src, dst, key, api_port, webui_port, wuser, wpass, warp_src, pool_sz = sys.argv[1:10]
c = json.load(open(src))
c["listen"] = f"127.0.0.1:{api_port}"
c["server_keys"] = [key]
c.setdefault("webui", {})["listen"] = f"127.0.0.1:{webui_port}"
c["webui"]["username"] = wuser
c["webui"]["password"] = wpass
if warp_src: c.setdefault("warp", {})["source_ipv6"] = warp_src
try: c.setdefault("warp", {})["pool_size"] = int(pool_sz)
except Exception: pass
json.dump(c, open(dst, "w"), indent=2)
PY
    if curl -s -m 3 "$BASE/healthz" >/dev/null 2>&1; then
        echo "Engine binary already running at $BASE - restarting it to apply the current config..."
        if [ -f "$DATA_DIR/engine.pid" ]; then
            kill "$(cat "$DATA_DIR/engine.pid")" >/dev/null 2>&1 || true
        fi
        sleep 3
        curl -s -m 3 "$BASE/healthz" >/dev/null 2>&1 && { EPID="$(ss -ltnp 2>/dev/null | grep ":${API_PORT} " | grep -oE 'pid=[0-9]+' | head -1 | cut -d= -f2)"; [ -n "$EPID" ] && kill "$EPID" >/dev/null 2>&1 || true; sleep 3; }
    fi
    echo "Starting engine binary (no Docker)..."
    if command -v setsid >/dev/null 2>&1; then
        nohup setsid "$BIN_DIR/opencode2api" -config "$DATA_DIR/config.json" >"$LOGS/engine.log" 2>&1 </dev/null &
    else
        nohup "$BIN_DIR/opencode2api" -config "$DATA_DIR/config.json" >"$LOGS/engine.log" 2>&1 </dev/null &
    fi
    for _ in $(seq 1 15); do curl -s -m 3 "$BASE/healthz" >/dev/null 2>&1 && break; sleep 2; done
    EPID="$(ss -ltnp 2>/dev/null | grep ":${API_PORT} " | grep -oE 'pid=[0-9]+' | head -1 | cut -d= -f2)"
    if [ -n "$EPID" ]; then echo "$EPID" > "$DATA_DIR/engine.pid"; echo "Engine binary pid: $EPID"; fi
}
if [ "$MODE" = "binary" ]; then
    STOP_HINT="kill \"\$(cat $ROOT_DIR/engine-data/engine.pid 2>/dev/null)\""
    start_binary
else
    echo "Starting isolated stack (compose project: $PROJECT)..."
    if ! (cd "$STACK" && docker compose -p "$PROJECT" up -d) >"$LOGS/compose-up.log" 2>&1; then
        echo "docker compose up failed:"; tail -20 "$LOGS/compose-up.log"
        if [ "${OFU_MODE:-auto}" != "docker" ]; then
            echo "Falling back to the standalone engine binary (no Docker needed)..."
            MODE="binary"
            STOP_HINT="kill \"\$(cat $ROOT_DIR/engine-data/engine.pid 2>/dev/null)\""
            start_binary
        else
            exit 1
        fi
    fi
fi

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
    if [ "$MODE" = "binary" ]; then tail -20 "$LOGS/engine.log" 2>/dev/null; else docker logs ofu-engine 2>&1 | tail -20; fi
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
if [ "$MODE" = "binary" ]; then
    EGRESS="$(grep -oE 'ready at [0-9a-fA-F:]+' "$LOGS/engine.log" 2>/dev/null | awk '{print $3}' | sort -u || true)"
else
    EGRESS="$(docker logs ofu-engine 2>&1 | grep -oE 'ready at [0-9a-fA-F:]+' | awk '{print $3}' | sort -u || true)"
fi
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
EFFECTIVE_CONFIG="$STACK/config.json"
[ "$MODE" = "binary" ] && EFFECTIVE_CONFIG="$ROOT_DIR/engine-data/config.json"
python3 - "$EFFECTIVE_CONFIG" "$ENGINE_VER" <<'PY'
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
echo "Warming up WARP pool (waiting for at least 2 exits, up to 60s)..."
POOL_EXITS=0
for _ in $(seq 1 12); do
    POOL_EXITS="$(curl -s -m 10 "$BASE/healthz" 2>/dev/null | python3 -c 'import json,sys
try:
    w = json.load(sys.stdin).get("warp", {})
    print(int(w.get("active", 0)) + int(w.get("standby", 0)))
except Exception: print(0)' 2>/dev/null || echo 0)"
    [ "${POOL_EXITS:-0}" -ge 2 ] 2>/dev/null && break
    sleep 5
done
echo "Pool exits available (active+standby): $POOL_EXITS"
MODEL_COUNT=0
for _ in $(seq 1 12); do
    curl -s -m 30 "$BASE/v1/models" -H "Authorization: Bearer $KEY" > "$LOGS/models.json" || true
    MODEL_COUNT="$(python3 -c 'import json; print(len(json.load(open("'$LOGS/models.json'")).get("data",[])))' 2>/dev/null || echo 0)"
MODEL2="$(python3 - "$LOGS/models.json" <<'PY'
import json, sys
try:
    ids = [m["id"] for m in json.load(open(sys.argv[1])).get("data", [])]
except Exception:
    ids = []
pref = ["deepseek-v4.1-flash-free", "big-pickle", "mimo-v2.6-flash-free", "tinsel-alpha-free"]
ordered = [p for p in pref if p in ids] + [i for i in ids if i not in pref]
print(ordered[1] if len(ordered) > 1 else (ordered[0] if ordered else ""))
PY
)"
    [ "${MODEL_COUNT:-0}" -gt 0 ] 2>/dev/null && break
    sleep 10   # fresh engine: catalogue refresh lands asynchronously
done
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
kv "Models returned" "$MODEL_COUNT"
kv "Ping model" "${MODEL:-<none>}"

PING_OK=0
PING_TIME=""
if [ -n "$MODEL" ]; then
    # Test exits one by one: after each failure, wait until a NEW distinct
    # /64 block has registered before the next try, so successive attempts
    # never keep hitting only the same burned exits. (The gateway API has
    # no "use this exact exit" parameter; the engine also rotates exits
    # internally on 429 within each request.)
    SEEN_BLOCKS="$(seen_blocks)"
    echo "  Exit blocks already registered: ${SEEN_BLOCKS:-<none yet>}"
    for attempt in 1 2 3 4 5 6 7 8 9 10; do
        if [ "$attempt" = "6" ] && [ -n "$MODEL2" ] && [ "$MODEL2" != "$MODEL" ]; then
            echo "  -> primary model exhausted on all fresh blocks; switching ping model to $MODEL2"
            MODEL="$MODEL2"
        fi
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
        echo "  -> waiting for a NEW exit block to register (up to 75s; registrations pause 60s when rate-limited)..."
        NEW_BLOCK=""
        for _ in $(seq 1 15); do
            sleep 5
            CUR_BLOCKS="$(seen_blocks)"
            for b in $CUR_BLOCKS; do
                case " $SEEN_BLOCKS " in
                    *" $b "*) ;;
                    *) NEW_BLOCK="$b"; break ;;
                esac
            done
            [ -n "$NEW_BLOCK" ] && break
        done
        if [ -n "$NEW_BLOCK" ]; then
            echo "  -> new exit block registered: $NEW_BLOCK - testing with it next"
        else
            echo "  -> no new block yet (registration may be paused) - continuing anyway"
        fi
        SEEN_BLOCKS="$(seen_blocks)"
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

# ------------------------------------------------- open OpenCode (automatic)
section "5. Open OpenCode with this gateway"
if [ "$PING_OK" != "1" ]; then
    echo "Ping test did not pass - not launching OpenCode."
    echo "The gateway is still running at $BASE/v1 (see summary above; quota resets 00:00 UTC)."
    echo "Leave it running for a few minutes - fresh WARP exits keep registering in"
    echo "the background - then run this script again. To see why exits are scarce:"
    echo "  grep warp $LOGS/engine.log | tail -15   (binary mode)"
    echo "  python3 scripts/gate-probe.py          (tests your direct exit)"
    echo "Stop it:  $STOP_HINT"
    exit 1
fi
if [ "${NO_OPENCODE:-0}" = "1" ]; then
    echo "NO_OPENCODE=1: skipping OpenCode launch. Gateway is running at $BASE/v1"
    exit 0
fi
echo "Ping passed - opening OpenCode automatically (set NO_OPENCODE=1 to skip)..."
{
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
} # end automatic-launch block
