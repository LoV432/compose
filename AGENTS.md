# compose — repo index

Docker Compose stacks for the home server `freight-arch` (domain `monib.xyz`). Replaces the older `LoV432/home-server-dockers` repo.

## Layout on the host
- Repo checkout: `~/dockers/compose`. Several stacks mount paths from inside it, e.g. `traefik/config`, `traefik/error-pages`, `filebrowser/config`, `traefik/authelia/config`.
- Persistent data: `~/dockers/dockers_data/<stack>/...`
- App backups: `~/dockers/dockers_backup/<stack>/...`
- Mounts: media at `/mnt/media`, netboot at `/mnt/netboot`, paperless at `/mnt/paperless`, CS2 at `/mnt/cs2`.
- **Each stack reads its own `.env`** (gitignored via `*.env*`). It holds secrets and the router name/hostname variables used in labels (`SERVICE`/`HOST`, or prefixed forms such as `SONARR_SERVICE`/`SONARR_HOST`). Hostnames are therefore not in the repo.

## Conventions
- Formatting: Prettier (`.prettierrc`: single quotes, 2-space indent). Labels are single-quoted.
- Web services join the external `traefik_proxy` network (10.0.10.0/24, created by `traefik/`). Labels use entrypoint `websecure`, certresolver `production` (Let's Encrypt DNS-01 via Cloudflare) and the wildcard `*.monib.xyz`.
- `middlewares=authelia@docker` adds SSO. The middleware is defined on the **traefik** container's labels (`/api/authz/forward-auth`), not on authelia.
- Internet-facing routes add entrypoint `websecure-public` (:4434), which always runs the `crowdsec-bar` bouncer. Both public entrypoints trust `X-Forwarded-*` only from Cloudflare IP ranges. Public routes: authelia, emby, jellyfin, yt-download, n8n, openspeedtest.
- A priority-1 `catchall` router (`error-pages` nginx container) returns a custom 404 for any host with no matching router, on both entrypoints.
- **File-provider config `traefik/config/dynamic_traefik.yaml` is a Go template.** Hostnames and backend URLs come from `{{ env "X_HOST" }}`/`{{ env "X_URL" }}`, loaded into the traefik container from the gitignored `traefik/routes.env`. To add a LAN/remote route, add a router and service in the template and the two variables in `routes.env`. Template edits hot-reload; `routes.env` changes need `docker compose up -d traefik`. A missing variable fails silently (empty `Host()`).
- PUID 1000. Emby and Jellyfin use PGID 100.
- Watchtower was removed (2026-01-19). Updates are manual.

## LAN (from scripts, extra_hosts, routes)
Docker host 192.168.1.30 (was .22) · OpenWrt router 192.168.1.1 · dumb APs .101/.102 · Pi-hole .23 · sing-box .24 · DB/Redis host for paperless .31 · Proxmox .20.

## Networks
| Network | Subnet | Defined in | Static IPs |
|---|---|---|---|
| traefik_proxy | 10.0.10.0/24 | traefik | traefik .254 |
| arr-apps | 10.0.20.0/28 | arr | sonarr .2, qbit .3, radarr .5, flaresolverr .6, jellyseerr .7, prowlarr .8, decluttarr .9 |
| cs2 | 10.0.50.0/24 | cs2 | linuxgsm .2, dashboard .3, mysql .4 |

## Stacks
| Dir | Services (image) | Auth | Notes |
|---|---|---|---|
| traefik | traefik:v3.8.3, crowdsec, authelia, traefik-log-agent + traefik-log-dashboard, error-pages (nginx) | dashboards behind authelia | Host ports 80, 443, 8000 (web-public, redirects to :443), 4434 (websecure-public + CrowdSec), 8001 (`web-pxe`, plain HTTP for netboot). Static config `config/traefik.yaml` is loaded through the `XDG_CONFIG_HOME=/config` trick (repo dir mounted at `/config`); certs and logs live in `dockers_data/traefik/config`. CrowdSec bouncer plugin v1.8.1 with AppSec and a custom ban page `config/ban.html`. Authelia config is split: `traefik/authelia/config/configuration.yml` (generic settings, committed) plus `private.yml` (access rules, domains, hosts, OIDC clients, all secrets; gitignored). Both are loaded and deep-merged via `X_AUTHELIA_CONFIG`; a key must not be defined in both files. Its DB and Redis are external (192.168.1.31). |
| arr | sonarr, radarr, prowlarr, flaresolverr, qbit (`11notes/qbittorrent:5.2`, read-only, theme dir), jellyseerr (`seerr-team/seerr`), decluttarr | *arr behind authelia; qbit uses `cors-allow-www-self@file` | qbit host port 50272. Decluttarr (Sonarr + Radarr) removes failed downloads and imports, and searches for missing items. |
| emby | jellyfin (linuxserver jellyfin:latest); commented out: emby (linuxserver emby:latest), cronemby (local build) | public | All in one `compose.yaml`; uncomment the emby/cronemby blocks to bring them back. Both media servers use /dev/dri. The jellyfin service also defines an `emby-redirect` router that sends `emby.monib.xyz` to jellyfin. The Emby router is longer, so it wins whenever Emby is running. `cronemby` = FastAPI license-validation stub plus intro-scan trigger; its `src/` and `cert/` are gitignored, and it uses a custom TLS cert (`embyCrack` in traefik.yaml). |
| cs2 | linuxgsm (`gameservermanagers/gameserver:cs2`), lov432/cs2-dashboard, mysql | dashboard behind authelia | Game port 27015 tcp/udp, MySQL 3306 on host. `dashboard-config/config.toml` is gitignored. `restartCron` restarts the server when 0 players. |
| homer | b4bz/homer | authelia | Dashboard on `${HOST}`. Apex `monib.xyz` redirects through `redirect-www@file`. |
| netboot | boot-server (`lov432/netboot-boot-server:${MENU_VERSION}`), netbootxyz | UI behind authelia | TFTP 69/udp on boot-server. Boot and assets hosts are reachable over HTTPS and over plain HTTP on `web-pxe` :8001. |
| paperless | paperless-ngx | app login | Postgres and Redis on 192.168.1.31. Media and consume folders in `/mnt/paperless`. OCR eng+urd. |
| n8n | n8n | app login (public) | Webhooks at `https://${HOST_N8N}/`. |
| openspeedtest | openspeedtest/latest | authelia (public) | |
| filebrowser | filebrowser/filebrowser | app login | Exposes `/mnt/media`, `/mnt/netboot`, `/mnt/paperless`, `~/dockers`. |
| openwrtstats | lov432/openwrt-stats:tshark-tshark | authelia | PBR, presence and live per-device capture (tcpdump over SSH on the router). |
| mitm | mitmproxy (wireguard mode) | web password | Host 8081 and 51820/udp. Data dir gitignored. |
| portainer | portainer-ce | (none on the label) | Backend over HTTPS :9443. |
| vaultwarden | vaultwarden/server | app login | Push enabled. Stopped and started around backups. |
| yt-download | metube | public + authelia | Uses a cookies file. |
| cloudflared | cloudflared | — | `TOKEN` from .env. |
| postgres | postgres:16, redis | — | Host ports 5432 and 6379. |
| ventscape-scrapper | lov432/ventscapescrapper | — | `SYS_ADMIN` cap (headless browser). |
| solarmaxapi | lov432/solarmaxapi | — | Solar inverter poller with Discord data and health webhooks. Reads the inverter's WiFi dongle over Modbus TCP (`MODBUS_HOST` in `.env`, read-only); the cloud login is used to map unknown fault bits, logged to `dockers_data/solarmaxapi/fault-mapping.jsonl`. Also lets the SolarTouch app connect over the LAN (`APP_BRIDGE`, host networking, ports 502/tcp and 48899/udp; read-only unless `APP_ALLOW_WRITES=true`). Dashboard on host port 8095 (`DASHBOARD_PORT`, 0 turns it off, no login), routed by labels with `loadbalancer.server.url` because of host networking: energy flow over Modbus, graphs from the cloud. |

## Scripts
- `backup-cron.sh`: restic backup to `rclone:gdrive-backup:restic-backups`. Reads `~/.restic.env`. On Wed and Sat it also pulls OpenWrt sysupgrade backups (router + 2 APs) over SSH; the Pi-hole teleporter step is commented out. It always copies the sing-box config. Vaultwarden is stopped during the backup. Retention: 14 daily, 24 monthly. Any failure posts to Discord.
- `docker-update.sh`: interactive updater. Lists all running containers with their update status (registry digest vs running image), then runs `docker compose pull && docker compose up -d` for the selected services, using the compose file from each container's labels. Needs `jq` and `curl`. Uses the login saved in `~/.docker/config.json` for higher Docker Hub limits (credential helpers are not supported).
- `docker-down.sh`: runs `docker-compose down` on every `*.yaml` up to 2 levels below the current directory.

## Known issues (as of 2026-12-08)
- `postgres`: the official `redis` image ignores `REDIS_PASSWORD`/`REDIS_USER` env vars (it needs `--requirepass` or an ACL file). Redis may be **unauthenticated on host port 6379**.
- `openwrtstats` extra_hosts still point at 192.168.1.22, while arr now uses .30 for the Docker host.
- `traefik-log-agent` reads `/logs/traefik.log`, but `traefik.yaml` logs to stdout, so the error-log view stays empty.
- `cloudflared` has no `restart:` policy.
- `docker-down.sh` and `cs2/restartCron` use legacy `docker-compose`.
- Traefik's file provider watches `/config`, which also contains the static `traefik.yaml`.
- `backup-cron.sh` disables SSH host-key checking.
