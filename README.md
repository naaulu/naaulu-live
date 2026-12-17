# Naaulu Live

Real-time rainfall estimation pipeline for countries. Runs in a Podman container, generates 5-minute, hourly, and daily rainfall plots, and deploys them to SFTP targets.

## Architecture

```
Host cron (1-59/5) → daily background container naaulu-5min-<YYYYMMDD>, floor(now) to 23:55
  └── estimate  → 5-min rainfall; naaulu waits T+100 s per frame
Host cron → podman run (ephemeral 1-59/5 min container, waits for the frame)
  ├── combine   (hourly/daily) → hourly/daily accumulations
  ├── plot      (after the frame arrives + hourly/daily) → PNG maps
  └── deploy    (every run) → SFTP figures               → SFTP_TARGETS
                           → SFTP NetCDF tiles (opt.)    → SFTP_TARGETS_DATA
```

## Prerequisites

- A Debian 13 (Trixie) server, 4 GB RAM or more (plus the 2 G swapfile from [Install](#install) at 4 GB or less)
- SFTP credentials for each delivery target

## Reference deployment (crius)

What actually runs in production — the examples below match it.

| | |
|---|---|
| Country / product | `bel` / `eider`, buffer `35km` |
| Resolutions | 1 km base, 2 km hourly and daily |
| Gauge overlay | `bel bel_spw bel_vmm` |
| Schedule | `1-59/5` for both the loop and the tick — :01, :06, … :56 |
| Housekeeping | rotate `04:07`, image/container prune `04:17` |
| Log | `~/.local/share/naaulu-live-bel.log` — country-suffixed, set on both cron lines and on the rotate line |
| Volumes | `naaulu-cache-bel` → `/root/.cache/naaulu`, `naaulu-archive-bel` → `/root/.local/share/naaulu` |
| Delivery | figures **and** NetCDF tiles, key-based SSH via a read-only deploy-key mount |

> **Note:** hostnames, credentials, remote paths and key filenames stay out of this file — the repository is public. They live in the crontab on the box.

## Install

```bash
sudo apt update
sudo apt install -y podman
sudo loginctl enable-linger $(whoami)
mkdir -p ~/.local/share
podman volume create naaulu-archive-bel
podman volume create naaulu-cache-bel
podman pull git.naaulu.org/naaulu/naaulu-live:latest
```

> **Note:** `latest` is built for linux/amd64.

> **Note:** `loginctl enable-linger` gives cron jobs access to the container runtime directory.

> **Note:** `~/.local/share` holds the cron log.

> **Note:** Swap for boxes at 4 GB RAM or less:
>
> ```bash
> sudo fallocate -l 2G /swapfile && sudo chmod 600 /swapfile
> sudo mkswap /swapfile && sudo swapon /swapfile
> echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
> ```

### Testing image (`next`)

Pushes to the `next` branch build `git.naaulu.org/naaulu/naaulu-live:next`. The build passes `NAAULU_BRANCH=next`, so the image clones `naaulu`'s `next` branch:

```bash
podman pull git.naaulu.org/naaulu/naaulu-live:next
```

Run it like the commands below with the `:next` tag. Publishing = merge `next` into `main` in both `naaulu` and `naaulu-live`, which rebuilds `:latest`.

### Baked boundary data

Province lines and city labels come from a cached OpenStreetMap extract (Geofabrik Postpass), prefetched at image build time. Runtime reads it from disk.

- `--build-arg NAAULU_BOUNDARIES=EST,BEL` selects the countries (comma-separated ISO3 codes). Default: every European country naaulu supports (46) — ≈ 460 MB unpacked, ~133 MB compressed per pull, ~15 minutes of Postpass queries at build.
- The build runs `prefetch_boundaries.py` and fails if a tier cannot be filled.
- The pristine copy sits at `/opt/naaulu-boundaries`, outside the volume path `/root/.cache/naaulu`.
- On every container start `entrypoint.sh` seeds `/root/.cache/naaulu/boundaries` from that copy with `cp -u`: no-op when the volume matches the image, upgrade when it does not.
- A tier still missing at runtime (country added without a rebuild, deleted file) is filled by naaulu on demand, or drawn as a gap when `NAAULU_BOUNDARIES_OFFLINE=1` is exported.
- `run.sh prefetch-boundaries` warms a country manually at any time.

## Run

One-off run:

```bash
podman run --rm \
  -v naaulu-cache-bel:/root/.cache/naaulu \
  -v naaulu-archive-bel:/root/.local/share/naaulu \
  -e SFTP_TARGETS="<sftp-username>:<sftp-host>:<sftp-password>:<remote-path>" \
  -e NAAULU_COUNTRY=bel \
  -e NAAULU_NETWORK="bel bel_spw bel_vmm" \
  -e KNMI_API_KEY="<key>" \
  git.naaulu.org/naaulu/naaulu-live:latest /opt/naaulu-live/run.sh
```

Cron (`crontab -e`) — the loop line plus one line per run:

```cron
# background estimate: every 5 min, one container per day, floor(now)→23:55,
# each frame waits T+100 s
1-59/5 * * * * NAAULU_LIVE_LOG="$HOME/.local/share/naaulu-live-bel.log" "$HOME/naaulu-live-loop.sh"

# compute + transfer + housekeeping
1-59/5 * * * * flock -n "$HOME/.local/share/naaulu-live.lock" timeout --kill-after=30 20m podman run --rm --pull=newer -v naaulu-cache-bel:/root/.cache/naaulu -v naaulu-archive-bel:/root/.local/share/naaulu -v /home/<user>/.ssh/<deploy-key>:/root/.ssh/id_ed25519:ro -e SFTP_TARGETS="<sftp-username>:<sftp-host>:<sftp-password>:<remote-path>" -e SFTP_TARGETS_DATA="<sftp-username>:<sftp-host>:<sftp-password>:<data-remote-path>" -e NAAULU_COUNTRY=bel -e NAAULU_NETWORK="bel bel_spw bel_vmm" git.naaulu.org/naaulu/naaulu-live:latest /opt/naaulu-live/run.sh >> ~/.local/share/naaulu-live-bel.log 2>&1
```

**Not used by the reference deployment.** Optionally split the tick into two lines, one per concern: compute and transfer.

```cron
# compute: plots + housekeeping (download pruning, the daily archive clean).
# No SFTP credentials, no transfer.
1-59/5 * * * * flock -n "$HOME/.local/share/naaulu-live.lock" timeout --kill-after=30 20m podman run --rm --pull=newer -v naaulu-cache-bel:/root/.cache/naaulu -v naaulu-archive-bel:/root/.local/share/naaulu -e NAAULU_COUNTRY=bel -e NAAULU_NETWORK="bel bel_spw bel_vmm" git.naaulu.org/naaulu/naaulu-live:latest /opt/naaulu-live/run.sh compute >> ~/.local/share/naaulu-live-bel.log 2>&1

# transfer: SFTP only, 3 minutes after the compute tick. Own timeout, own
# exit status.
3/5 * * * * flock -n "$HOME/.local/share/naaulu-live.lock" timeout --kill-after=30 20m podman run --rm --pull=newer -v naaulu-archive-bel:/root/.local/share/naaulu -e SFTP_TARGETS="<sftp-username>:<sftp-host>:<sftp-password>:<remote-path>" -e NAAULU_COUNTRY=bel git.naaulu.org/naaulu/naaulu-live:latest /opt/naaulu-live/run.sh deploy >> ~/.local/share/naaulu-live-bel.log 2>&1
```

| Invocation | Steps |
|---|---|
| `run.sh` | compute, transfer, housekeeping |
| `run.sh compute` | compute, housekeeping |
| `run.sh deploy` | transfer |

The transfer line needs only the archive volume and `NAAULU_COUNTRY` / `NAAULU_PRODUCT`. `config.sh` requires `SFTP_TARGETS` only for `run.sh` and `run.sh deploy`.

Staging is newest-timestamp-only: a transfer that runs before a plot finishes finds nothing new, and the next tick sends that frame.

> **Install — and re-install after every `loop.sh` change:** `install -m 755 loop.sh "$HOME/naaulu-live-loop.sh" && install -m 755 rotate-log.sh "$HOME/naaulu-live-rotate.sh"`. The installed file is a copy, not a symlink. The loop script holds the container name, volume names and launch flags; the cron line above sets only `NAAULU_LIVE_LOG`, so country, product and volumes come from its defaults (override them on the cron line). It passes `--delay 100`; an image predating that flag exits instead of starting.

> **Note:** The tick container is unnamed — do not add `--name`. A run waits up to `FRAME_WAIT_SECONDS` (300 s) for the frame and can outlast the 5-minute tick, so a later tick overlaps it; guard against that with `flock -n $HOME/.local/share/naaulu-live.lock` in front of `timeout` (a tick that finds the lock held exits without running). The loop container is named `naaulu-5min-<YYYYMMDD>` (one per day), launched from `floor(now)` to 23:55. One silent for `NAAULU_ESTIMATE_STALE_SECONDS` (600 s) is killed and relaunched; containers from other days are reaped.

> **Note:** The `timeout` wrapper caps a run at 20 m. `deploy.sh` sets `ServerAliveInterval` and `ConnectTimeout` per session; `timeout` is the outer ceiling.

### The estimate container must match the tick

`naaulu-5min-<YYYYMMDD>` and the tick are two separate `podman run`s sharing the two volumes, and must agree on **both** the mounts and the image. A mismatch raises no error: `wait_for_frame` and `deploy.sh` read products the estimate wrote elsewhere, so you get `WARNING: no 5-min frame` and `Precip tiles staged: 0` while every other line looks healthy.

**The estimate picks up new mounts or a new image only when restarted** — it runs from `floor(now)` until 23:55 otherwise, and `loop.sh` never restarts a healthy container. After a change to either, run `podman rm -f naaulu-5min-$(date -u +%Y%m%d)`; `loop.sh` relaunches it on the next tick. The gap costs those frames: naaulu never backfills.

> **Note:** the tick pulls `:latest` itself through `--pull=newer` as soon as CI publishes, so pause the cron lines *before* pushing if the switch has to be atomic.

### Housekeeping

Two daily jobs. Add them alongside the cron lines above:

```cron
7  4 * * * "$HOME/naaulu-live-rotate.sh" "$HOME/.local/share/naaulu-live-bel.log" 5
17 4 * * * podman image prune -f && podman container prune -f
```

- **Log** — rotated daily, **5 days retained** by default (the active file plus `.1`…`.4`; pass another count as the rotator's second argument). The active file is truncated, never renamed: every tick opens it with `>>`, so a rename would send later appends to the stale inode. The estimate container writes its own per-day log (`naaulu-estimate-<YYYYMMDD>.log`), pruned to **7 days**.
- **Containers** — the daily loop container exits after its last frame (23:55); `loop.sh` relaunches it from `floor(now)`. `container prune -f` removes STOPPED containers.
- **Images** — CI passes `CACHEBUST`, so each build is a new ~1 GB image and the previous one becomes `<none>`. `prune -f` drops untagged, unreferenced images only: never `:latest`, never an image in use.

## Configuration

| Variable | Default | Description |
|---|---|---|
| `NAAULU_COUNTRY` | `bel` | Country code |
| `NAAULU_NETWORK` | `bel` | Gauge network(s) for plot overlay, space-separated (e.g. `bel bel_spw bel_vmm`) |
| `NAAULU_PRODUCT` | `eider` | Estimation method |
| `NAAULU_BUFFER` | `35km` | AOI buffer for `estimate` (`0km` = none) |
| `NAAULU_RESOLUTION_BASE` | `1km` | 5-min resolution |
| `NAAULU_RESOLUTION_COMBINED` | `2km` | Hourly/daily resolution |
| `NAAULU_CACHE` | `~/.cache/naaulu` | Cache root: radar, gauge, downloads, boundaries |
| `NAAULU_ARCHIVE` | `~/.local/share/naaulu` | Output root: precip, figures, verification |
| `FRAME_WAIT_SECONDS` | `300` | Seconds a tick waits for the background estimate's 5-minute frame before skipping the plot |
| `NAAULU_ESTIMATE_STALE_SECONDS` | `600` | Seconds without estimate output before `loop.sh` kills the daily container (set on the loop cron line) |
| `NAAULU_LIVE_LOG` | `~/.local/share/naaulu-live.log` | Tick log. The reference deployment overrides it to `naaulu-live-bel.log`; the tick redirect and the rotate line must name the same file |
| `KNMI_API_KEY` | (empty) | KNMI Open Data API key for the `nld` gauges; empty = the shared anonymous key |
| `SFTP_TARGETS` | (required) | SFTP targets as `user:host:password:path[:port[:options]]` (space-separated for multiple; port defaults to 22; options: `optional` = a failed target never fails the run — see [Delivery](#delivery)) |
| `SFTP_TARGETS_DATA` | (empty) | Like `SFTP_TARGETS`, but receives the NetCDF tiles. Empty = skip. See [Precip data deploy](#precip-data-deploy-netcdf) |
| `RETENTION_DOWNLOAD_MINUTES` | `15` | Minutes to keep raw downloaded radar files |
| `DEPLOY_PARALLEL` | `16` | SFTP targets deployed concurrently per run. Set via environment or `.env`. |

> **Note:** `RETENTION_DOWNLOAD_MINUTES` lives in `config.sh` (assigned after it sources `.env`), so `.env` cannot override it.

## Delivery

Every target is deployed with **two SFTP connections** (a retry adds one):

1. one `cd` + `ls -l` of the remote directory — parsed once into a name → size map;
2. one batch carrying the changed uploads plus a trailing `ls -l` that verifies them.

**No index file is written.** The deploy reads the target through its SFTP directory listing (`ls -l`), which every SFTP server provides. A directory read over HTTP additionally needs an HTTP listing: `autoindex on; autoindex_format json` (nginx), `Options +Indexes` (Apache), or generated index files such as `countries.json` + `<code>.json`.

**A target can be marked `optional`** — `user:host:password:path:22:optional`. The run exits 0 when an optional target fails; the failure is still reported as `OPTIONAL target failed - ignored, the run continues`, after its `ERROR:` lines. A non-optional target failing makes the run exit 1.

**Deployment only ever adds to a target.** Only the newest timestamp the archive holds is staged; nothing already delivered is deleted. Pruning a target is the customer's task. A legacy 6th field in the target spec is accepted and ignored.

**No cross-run backfill.** A file a target missed is retried inside the run that produced it, up to twice; later ticks stage only their own frame. A target unreachable for an hour shows that hour as a gap.

What this means as a consumer:

- **Files appear atomically.** Data is uploaded as `<name>.part` and renamed into place: a final name in the target directory is always a complete file.
- **No changes, no second connection.** When nothing is new, the run logs `Nothing to deliver` and skips the batch.
- **Targets run in parallel** (`DEPLOY_PARALLEL`, default 16). Each target's transcript is replayed as soon as that target finishes, in completion order.
- Interrupted uploads (`<name>.part`) are swept in the next batch by any run that is not about to rewrite them.
- The listing uses `cd` + `ls -l`, never `ls -l <dir>/`: OpenSSH's sftp prefixes path arguments with the directory (`www/x.png`).

### Benchmarking

`./bench.sh [-n targets] [-p parallel] [-k]` runs `deploy.sh` against a throwaway local SFTP server (rootless `sshd` on `127.0.0.1:2290`) through five phases — cold delivery, one steady tick, a no-change run, a debris sweep and a failure pair — asserting the exact upload, local-staging and `.part` counts after each. It reads your `~/.ssh/*.pub` keys and removes any `known_hosts` entry it created. `DEPLOY=/path/to/other/deploy.sh` points it at another version.

## Precip data deploy (NetCDF)

Every run stages the gridded precipitation tiles (NetCDF) held in `$HOME/.local/share/naaulu/precip` and, if `SFTP_TARGETS_DATA` is set, publishes them to their own SFTP targets. **Off by default**; the [reference deployment](#reference-deployment-crius) has it enabled.

### Enabling it

Add `-e SFTP_TARGETS_DATA="<sftp-username>:<sftp-host>:<sftp-password>:<data-remote-path>[:<port>[:<options>]]"` to the `podman run` command and cron line above. Same `user:host:password:path[:port[:options]]` format as `SFTP_TARGETS` (empty password = SSH keys, port defaults to 22), space-separated for multiple targets.

The two deploys are independent: leaving `SFTP_TARGETS_DATA` unset skips only the data half.

### What gets uploaded

Everything under `$HOME/.local/share/naaulu/precip` matching `*.<duration>.<resolution>.<product>.nc` — only the newest timestamp of each duration:

```
20260923160500.E004_E005.N052_N053.pt5m.1km.eider.nc
└── time ─────┘ └── lon ──┘ └── lat ──┘ └dur┘ └res┘ └─ product
```

- **Flat layout** — tiles land directly in `<data-remote-path>`, no subdirectories.
- **Last timestamp only** — the newest tile of each duration is staged; older tiles are not re-sent. Nothing is deleted from the data target.
- **Incremental uploads** — files are size-compared against the remote listing, so only tiles a target does not already have transfer.
- **No index file** — nothing writes `<country>.json` (see [Delivery](#delivery)).

### Caveats

- A missing remote path is created one level at a time; if that fails the target aborts without uploading.
- Nothing is deleted from the target. The only `rm` a data run issues is against an interrupted `<name>.nc.part` of its own.

## Troubleshooting

```bash
tail -50 ~/.local/share/naaulu-live-bel.log
```

**No log file?** `~/.local/share` is missing — `mkdir -p ~/.local/share`.

Deploy lines:

| Message | Meaning |
|---|---|
| `SFTP_TARGETS_DATA not set - skipping precip tiles` | data deploy disabled — expected until you set the variable |
| `Precip tiles staged: N` | tiles staged for the newest timestamp of each duration, before upload |
| `Precip tiles staged: 0` | estimate and tick disagree on mounts or image — see [below](#the-estimate-container-must-match-the-tick) |
| `Deployed: N new, M unchanged` | `N` transferred, `M` already matched the remote |
| `Sweeping N interrupted upload(s)` | stale `<name>.part` from a previous run was removed (never a delivered file) |
| `NOTE: N target(s) carry a legacy retention field` | the retired per-target retention value was found and ignored |
| `Some deployments FAILED!` | size mismatch after retries — check the `FAILED:` lines above |
| `Nothing to deliver: no new files, no stale .part.` | second connection skipped — expected whenever nothing changed |
| `OPTIONAL target failed - ignored, the run continues` | a target marked `optional` failed — read the `ERROR:` lines above it; the run itself still succeeded |

Other symptoms:

- **Figures every 10 minutes instead of every 5** — `grep "Pipeline done" <log>` and check the gaps: ~600 s means a run overrunning the 5-minute tick.
- **`WARNING: no 5-min frame` throughout** — the background loop is not producing: `podman ps | grep naaulu-5min`. Nothing running >5 min = the cron line or `loop.sh` missing; container running but its `naaulu-estimate-*.log` silent >600 s = `loop.sh` not running; `unrecognized arguments` = image older than `estimate --delay`. otherwise the estimate and the tick disagree — see [below](#the-estimate-container-must-match-the-tick).
- **A tick (`run.sh`) container still running hours later** — a wedged transfer. `podman top <id>` confirms it, `podman rm -f <id>` removes it; check the cron line still carries `timeout`.
- **Log or `/` filling up** — the two daily jobs in [Housekeeping](#housekeeping); `podman system df` reports reclaimable image space.

## Data sources

The figures and tiles published here are derived works: radar from EUMETNET
OPERA, FMI, NOAA and the Bureau of Meteorology, rain gauges from the national
services, boundaries from OpenStreetMap (© OpenStreetMap contributors, ODbL,
fetched through Geofabrik Postpass into a local cache) and Natural Earth.
Keep the **© naaulu** credit when republishing them — the per-provider
licences are listed in naaulu's
[Data sources](https://git.naaulu.org/naaulu/naaulu/-/blob/main/README.md#data-sources).

## License

This project is licensed under the GNU Affero General Public License v3.0 (AGPL-3.0).
