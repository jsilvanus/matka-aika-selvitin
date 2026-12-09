# matka-aika-selvitin

Self-hosted **Valhalla** routing & isochrone service for **Finland** (OSM + GTFS public transit), fronted by **Traefik** (automatic Let's Encrypt HTTPS) and a lightweight **Bearer-token** `forwardAuth` sidecar.

## Architecture & Compose Stack Modes

The stack supports two modes via `COMPOSE_PROFILES` in `.env` (so `docker compose up -d` and `scripts/update-valhalla.sh` work identically in both):

1. **Nginx-only mode (`COMPOSE_PROFILES=` empty, default)**
   - Runs only **`valhalla`** (`ghcr.io/gis-ops/docker-valhalla/valhalla:latest`) bound to `127.0.0.1:8002:8002`.
   - Host **Nginx** terminates TLS and enforces Bearer-token auth on `/isochrone` using the example config in [nginx/valhalla.conf](nginx/valhalla.conf).

2. **Traefik mode (`COMPOSE_PROFILES=traefik`)**
   - Runs **Traefik (`traefik:v3`)** + **`auth`** ([auth/server.py](auth/server.py)) + **`valhalla`**.
   - Traefik terminates TLS on `:443` (with HTTP→HTTPS redirect on `:80`) and routes:
     - `POST /isochrone` → `auth` (`forwardAuth`, `hmac.compare_digest` on `Authorization: Bearer <token>`, returns `401` if invalid) → `valhalla:8002`
     - `GET /status` → `valhalla:8002` (unauthenticated health check)

## Initial VPS Setup

1. Clone this repository on your Linux VPS and configure `.env`:
   ```bash
   cp .env.example .env
   # Generate a strong Bearer token:
   openssl rand -hex 32
   # Edit .env with your domain, ACME email, and token
   ```

2. Ensure scripts are executable and create the Traefik ACME directory:
   ```bash
   chmod +x scripts/update-valhalla.sh scripts/verify.sh
   mkdir -p traefik/letsencrypt logs
   ```

3. Run the initial tile build & stack startup (builds in staging, verifies `auto` + `multimodal`, swaps in, and starts Traefik + Auth + Valhalla):
   ```bash
   ./scripts/update-valhalla.sh
   ```

4. Verify the public HTTPS endpoint:
   ```bash
   ./scripts/verify.sh
   ```

## Weekly Cron Job (Zero/Low-Downtime Rebuild)

`scripts/update-valhalla.sh` downloads fresh OSM + GTFS data into `staging/`, builds and tests the new tiles in a temporary `valhalla-staging` container while the live `valhalla` container continues serving requests, and swaps the tile directories with only a brief container restart.

Install a weekly cron job (e.g. Sundays at 03:00):
```bash
crontab -e
```
Add:
```cron
0 3 * * 0 /path/to/matka-aika-selvitin/scripts/update-valhalla.sh >> /path/to/matka-aika-selvitin/logs/update.log 2>&1
```

## Building Tiles on GitHub Actions (for small servers)

Building Finland with transit needs about 10 GB of RAM (peak ~9 GB with 2 threads) and 70–90 minutes, which a small VPS can't do. The workflow [`.github/workflows/build-tiles.yml`](.github/workflows/build-tiles.yml) runs [`scripts/build-tiles.sh`](scripts/build-tiles.sh) on a GitHub runner every Sunday at 01:00 UTC (or on demand from the Actions tab), and uploads the serving files with rsync into `/opt/matka/incoming-tiles/tiles-<run id>/`, writing a `READY` marker last. Use this instead of the cron job above.

The SSH key can only upload. Its `authorized_keys` line on the server is:
```
command="/usr/bin/rrsync -wo /opt/matka/incoming-tiles",restrict ssh-ed25519 AAAA... github-tiles
```
On the server, the systemd path unit in [`deploy/systemd`](deploy/systemd) notices the `READY` marker and runs [`scripts/install-incoming.sh`](scripts/install-incoming.sh), which calls [`scripts/install-tiles.sh`](scripts/install-tiles.sh) to swap the tiles in (rolling back if Valhalla doesn't come up healthy) and removes the upload. Install the units once:
```bash
sudo cp deploy/systemd/matka-tiles.* /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now matka-tiles.path
```
The units assume the checkout is at `/home/deploy/deploy/matka-aika-selvitin` and runs as user `deploy` (which needs Docker access and write access to `/opt/matka/incoming-tiles`); edit them if yours differ.

Secrets live in the `production` environment: `DIGITRANSIT_SUBSCRIPTION_KEY`, `SSH_PRIVATE_KEY`, `VM_HOST`, `VM_USER`, and optionally `DEPLOY_KNOWN_HOSTS` (output of `ssh-keyscan <host>`; without it the host key is accepted on first connect). Set the variable `DEPLOY_PORT` if SSH isn't on port 22.

To install tiles built elsewhere by hand, copy `valhalla_tiles.tar`, `valhalla.json`, `admins.sqlite`, `timezones.sqlite` (and `default_speeds.json`) to a directory on the server and run `./scripts/install-tiles.sh <dir>`.

Notes:
- Tiles are built and served with `ghcr.io/valhalla/valhalla-scripted:3.9.3` (`VALHALLA_IMAGE`). Serve with the same version that built them. The older `gis-ops` image (Valhalla 3.5.1) crashes while connecting the Digitransit feeds.
- [`scripts/fetch-gtfs.sh`](scripts/fetch-gtfs.sh) skips the `Viro` and `flixbus` feeds and removes stops outside Finland (e.g. Tallinn ferry terminals), since Valhalla can't connect stops that fall outside the OSM extract.
- The `valhalla` service in `docker-compose.yml` is serve-only; it never builds tiles itself.

## Transitioning from Fintraffic to Digitransit v3

When you are ready to switch GTFS feeds from Fintraffic (FINAP) to Digitransit Routing Data v3:

1. Register a free subscription key at Digitransit and update `.env`:
   ```env
   GTFS_PROVIDER=digitransit
   DIGITRANSIT_SUBSCRIPTION_KEY=your-digitransit-key
   DIGITRANSIT_GTFS_URLS=https://api.digitransit.fi/routing-data/v3/finland/router-finland.zip
   ```
2. Run `./scripts/update-valhalla.sh` to rebuild and swap in the Digitransit GTFS tiles.

## Wiring Into Kirkon tapahtumat

Set in the Kirkon tapahtumat `.env`:
```env
ISOCHRONE_PROVIDER=valhalla
VALHALLA_URL=https://valhalla.example.com
VALHALLA_BEARER_TOKEN=your-secret-token
```

Then test end-to-end:
```bash
curl "https://your-app.example/api/isochrone.php?lat=60.17&lng=24.94&minutes=30&mode=transit&departure_time=2026-12-09T10:00"
```
