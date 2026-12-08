# OpenCode Unlimited Proxy — Server Setup

A self-hosted, zero-cost, OpenAI-compatible gateway for OpenCode's free
models. No upstream API key. Point OpenCode (or any OpenAI-compatible
app) at it and use the free models.

Based on [ebouther/opencode-unlimited-proxy](https://github.com/ebouther/opencode-unlimited-proxy)
(MIT), with the engine pinned to `opencode2api` **v1.5.2**.

## Requirements

- Linux server (amd64/arm64)
- Docker Engine + Compose v2, `git`, `curl`, `python3`, `openssl`
  - Debian/Ubuntu: the setup script installs Docker automatically on a
    fresh server (as root). Manual install:
    `curl -fsSL https://get.docker.com -o /tmp/get-docker.sh && sh /tmp/get-docker.sh`
  - Restricted containers where Docker namespaces are not permitted:
    the script detects this and automatically runs the standalone
    engine binary instead — no Docker needed
    (`OFU_MODE=auto|docker|binary`).
- Outbound TCP 443 and UDP 2408
- Recommended: a routed IPv6 `/64` (check with
  `ip -6 addr show scope global`). Each WARP exit then gets its own
  egress `/64` quota block. Without one it still runs, but the daily
  free limit is shared and runs out much faster.
- Read Cloudflare's WARP terms before running:
  https://www.cloudflare.com/application/terms/
  The setup script sets `WARP_ACCEPT_TOS=1` in the generated `.env`.

## Quick start (new server)

```bash
git clone https://github.com/raeef1001/opencode-unlimited-proxy-setup.git
cd opencode-unlimited-proxy-setup
./setup-and-test.sh
```

The script will:

1. Install missing prerequisites on a fresh Debian/Ubuntu server
   (Docker included), create `stack/.env` with a random API key +
   dashboard password (first free ports from 8080/8081), and start
   the gateway.
2. Show this server's public IP and the isolated egress IPs in use.
3. Show the fingerprint the engine sends upstream.
4. Run a free-LLM ping test and show the result.
5. Open OpenCode configured for this gateway automatically if the
   ping passed (its config/cache stay inside this folder; run with
   `NO_OPENCODE=1` to skip the launch).

That is the whole setup: one command on a fresh server, and it goes
to running by itself.

Your API key and dashboard password are in `stack/.env`. Never commit
that file (it is git-ignored).

Manual alternative:

```bash
cp stack/.env.example stack/.env   # edit: WARP_ACCEPT_TOS=1, keys, WARP_SOURCE_IPV6=<your /64>
cd stack && docker compose up -d
```

## Use it

- API: `http://127.0.0.1:8080/v1` (port from `LISTEN_PORT` in `stack/.env`)
- Dashboard: `http://127.0.0.1:8081`
- Live model list (names move — always query this):

```bash
KEY=$(grep '^OPENCODE2API_SERVER_KEYS=' stack/.env | cut -d= -f2-)
curl -s http://127.0.0.1:8080/v1/models -H "Authorization: Bearer $KEY" | jq -r '.data[].id'
```

For OpenAI-compatible clients: base URL `http://127.0.0.1:8080/v1`,
API key = your server key, model = any name from `/v1/models`.

Both listeners bind loopback only, by design. From your own machine,
use an SSH tunnel instead of opening ports to the internet:

```bash
ssh -L 8080:127.0.0.1:8080 -L 8081:127.0.0.1:8081 you@your-server
```

## Stop / remove

```bash
cd stack && docker compose down -v
cd .. && rm -rf opencode-unlimited-proxy-setup   # from the parent folder
```

## If something fails

- **`429 FreeUsageLimitError`** — daily quota for that egress block
  (resets 00:00 UTC). The setup script waits for the pool to warm up
  and tests exits one by one (after each `429` it waits for a
  brand-new `/64` block to register before the next try, and switches
  ping model halfway). If every fresh block from your nearest
  Cloudflare location is burned and registrations pause (`registration
  paused for 1m0s` in the engine log), that location's shared exits
  are full for the day — retry after the 00:00 UTC reset. If it still fails,
  check the pool size in `GET /healthz` (`warp.active`/`standby`) and
  the engine log (`logs/engine.log` in binary mode) for registration
  pauses, then raise `WARP_POOL_SIZE` in `stack/.env` and re-run
  (binary mode restarts the engine to apply it).
- **`403 FreeTierError`** — read the message, not just the code.
  `python3 scripts/gate-probe.py` tells a moved fingerprint gate apart
  from a region block and quota exhaustion.
- **WARP `degraded`/`starting`** in `GET /healthz` — usually blocked
  outbound UDP 2408. Check `docker compose logs` inside `stack/`.
- **`error creating default "bridge" network: operation not permitted`**
  in `logs/dockerd*.log` — the machine is an unprivileged container
  without `NET_ADMIN`. The script retries dockerd with `--bridge=none`
  (this stack needs no bridge: engine and config-init both use host
  networking). If dockerd still cannot start, or layer extraction
  fails with `unshare: operation not permitted`, the script
  automatically falls back to the standalone engine binary
  (no Docker needed).
- **Model not found / `410`** — the name was retired upstream. Query
  `/v1/models` and use a current name.

## What's inside

| File | Purpose |
|---|---|
| `setup-and-test.sh` | One-shot fresh-server setup (auto-installs Docker), IP/fingerprint display, ping test, automatic OpenCode launch |
| `stack/docker-compose.yml` | Generated gateway stack — do not hand-edit; regenerate with `stack/generate-compose.py` |
| `stack/config.json` | Engine config (anonymous free tier, WARP pool) |
| `stack/.env.example` | Every environment variable, documented |
| `scripts/gate-probe.py` | Optional upstream-gate diagnostic (no stack needed) |

## Notes

- **Not unlimited:** quota is metered per egress block (`/64` IPv6,
  `/32` IPv4), reset daily. More distinct blocks = more budget.
- Upstream fingerprints and model names change without notice.
  To upgrade the engine: bump `ENGINE_IMAGE` in
  `stack/generate-compose.py`, run `python3 stack/generate-compose.py`,
  then `docker compose up -d` in `stack/`.
- Rotating egress to multiply a free tier may breach OpenCode's and
  Cloudflare's terms. That decision is yours. No affiliation with
  OpenCode or Cloudflare is claimed.

MIT license — see `LICENSE` and `NOTICE`.
