# Upgrade guide

Upgrades are **tag-driven** and fully reversible. Run `upgrade.sh` with the
target version: it refreshes the installer bundle, pulls the new images,
rebuilds the gateway and restarts. Data stays in Docker named volumes — never
touched by the upgrade.

The gateway is the one part that is not an image you pull. It is built on your
machine from `nginx/`, which ships in the installer bundle (`bundle.tar.gz`)
together with the compose files and `scripts/`. An upgrade that only pulls new
images keeps the old gateway configuration, and a newer release may need the
new one. That is why the manual steps below refresh the bundle too.

> **Operators / Caura-managed fleet:** if the deployment fronts the stack with
> the TLS (Caddy) overlay or runs the scheduler services (`core-operations`,
> `platform-operations`), follow the
> [operator runbook](upgrade-runbook-operator.md) instead — it covers the
> explicit `-f` overlay files, staging-first validation, and the scheduler
> images. The flow below is the minimal customer path.

## Gateway auth rate-limit upgrade notice

Bundles containing the auth limiter enable a shared budget on `/api/auth/` and
`/api/v1/auth/`: the gateway/compose fallback is 100 requests/second per peer IP, burst 200.
Direct TLS fresh installs explicitly write 10/20.
Reverse proxies, NAT and source-address translation may combine all users into
one peer. Before upgrading a busy shared ingress, set `AUTH_RATE_LIMIT_RPS` and
`AUTH_RATE_LIMIT_BURST` in the deployment's `.env` to an appropriate finite
budget (integers 1..99999, without leading zeros). `upgrade.sh` retains these
keys and warns after refreshing a limiter-enabled bundle, before gateway
rebuild/restart. The notice applies to online and offline upgrades; manual
upgrade operators should review these values before `docker compose build`.

`install.sh --tls-letsencrypt` always routes through its Caddy sidecar, so all
clients share one peer budget. For that mode, unspecified settings default to
100/200 from the installer; explicit env/config values still win. HTTP-only fresh installs and existing pre-limiter reruns also use 100/200;
other direct TLS fresh installs use 10/20. A manually applied Let's Encrypt overlay does not run the
installer's default resolution: set an appropriate budget explicitly in `.env`.

For existing installs upgraded by `upgrade.sh`, missing auth-limit keys are
backfilled as `AUTH_RATE_LIMIT_RPS=100` and `AUTH_RATE_LIMIT_BURST=200`, with a
notice showing each added value. Existing keys are preserved, including blank
values (which explicitly select the gateway fallback). Direct TLS fresh installs
keep 10/20. Manual upgrade operators should set an appropriate finite budget in
`.env` before rebuilding, rather than relying on the fresh-install fallback.

A fresh install or rerun of `install.sh` regenerates `.env`: existing nonblank
auth-limit values are preserved unless env/config explicitly overrides them.
For a fresh install, keep the settings
as `auth_rate_limit_rps` / `auth_rate_limit_burst` in `install.conf`, or pass the
uppercase environment variables. Direct TLS fresh installs write 10/20; HTTP-only/Caddy installs and existing
deployment reruns default to 100/200. See [auth rate limiting
and proxy caveats](security.md#auth-request-rate-limiting).

## Gateway base image upgrade notice

The gateway's base image moved from `nginx:1.27-alpine` to
`nginx:1.31-alpine`. A bundle whose `nginx/Dockerfile` starts from the new
one rebuilds the gateway on it during the upgrade.

- **Connected upgrade:** nothing to do. The rebuild pulls the new base.
- **Air-gap upgrade:** the release tarball carries the new base, and
  `airgap-load.sh` loads it with the other images. `upgrade.sh --offline`
  checks that it is loaded and stops before anything restarts if it is not.
- **Rollback:** keep `nginx:1.27-alpine` on the host until you are sure you
  will not go back. Going back to a recorded earlier version restores that
  version's `nginx/Dockerfile`, and offline it stops if that base is no
  longer loaded. `docker image prune` leaves the image in place;
  `docker image prune -a` and `docker rmi` do not.

## Supported upgrade path

**Sequential minor versions only.** v1.0.x → v1.1.x, then v1.1.x → v1.2.x.
Skipping minors (v1.0.x → v1.2.x) is not tested and may leave Alembic
migrations in an inconsistent state.

Patch releases (v1.0.0 → v1.0.1) can always be jumped without
intermediate steps.

## Prerequisites

- Working install (if the current stack is down, fix that first; an
  upgrade won't repair a broken deployment).
- Backup from the last 24h (`./scripts/backup.sh` — see `day2-ops.md`).
- The target release tarball (`memclaw-onprem-<new-version>.tar.gz`) if
  you're air-gapped.

## Connected upgrade

```bash
curl -fsSL https://onprem.caura.ai/upgrade.sh | sudo bash -s -- --to v1.1.0
```

`upgrade.sh` takes a database snapshot first (`--no-backup` skips it), records
the version it is leaving so a rollback is one command, refreshes the bundle,
pulls the images, rebuilds the gateway and waits for health checks, rolling
back on its own if they fail. That rollback stops the stack and, if the new
version migrated the database, renames it aside and restores the snapshot in
its place, because the old version will not run on a migrated database. What
was written after the snapshot stays in the renamed database, which the
rollback names; drop it once you no longer need it. If nothing migrated the
database, it is left as it is. With `--no-backup`, or an external database,
which the snapshot does not cover, it restores nothing and says so.
`--dry-run` shows the plan without changing anything.

### Manual alternative

If you cannot run the script, do what it does:

```bash
cd /opt/memclaw

# 1. Take a safety backup
./scripts/backup.sh

# 2. Refresh the bundle: compose files, the gateway's nginx/, scripts/.
#    .env and your own docker-compose.override.yml are not in it.
curl -fsSL https://onprem.caura.ai/bundle.tar.gz | tar -xz -C .

# 3. Pick the target version
./scripts/set-version.sh v1.1.0

# 4. Pull, rebuild the gateway from the refreshed nginx/, roll
docker compose pull --ignore-buildable
docker compose build gateway
docker compose up -d

# 5. Watch migrations run
docker compose logs -f platform-storage-api
# → look for "alembic upgrade head" and "Application startup complete"
```

> `set-version.sh` ships in the release bundle. On an install that predates it
> the file will not be there — open `.env` and change the version key by hand
> instead. It is `CAURA_VERSION`, or the older `MEMCLAW_VERSION` if your file  <!-- legacy-name-ok: teaches the old spelling so an operator recognises which key their file has -->
> was written before the rename; both are read, and
> [`env-aliases.md`](env-aliases.md) lists every pair.

Migrations auto-run on `platform-storage-api` startup (idempotent — the
runner is safe to re-invoke on restart). Other services won't accept
traffic until storage-api reports healthy.

## Air-gap upgrade

`upgrade.sh --offline` does what a connected upgrade does, from files you
bring to the host instead of downloading them. On a machine with internet
access, fetch these and carry them across:

- the release tarball for the new version, as for an
  [air-gap install](install-airgap.md#prerequisites), with its `.sha256` and
  `.sha256.sigstore.json` beside it: `airgap-load.sh` loads it only after
  [checking that the release built it](install-airgap.md#checking-that-the-release-built-the-tarball);
- the installer bundle, `https://onprem.caura.ai/bundle.tar.gz`: the compose
  files, the gateway's `nginx/`, `scripts/` and `airgap-load.sh`;
- `https://onprem.caura.ai/upgrade.sh`;
- [cosign](install-airgap.md#prerequisites) v3 or later, for the host's
  `PATH`, if it does not have it yet: `airgap-load.sh` needs it to check the
  tarball.

A tarball from before signed releases has no `.sha256.sigstore.json`. That
includes an older release reloaded for a rollback. Load one only if you have
verified it some other way, with `airgap-load.sh --skip-verify`.

Then, on the host:

```bash
# 1. Load the new images alongside the old ones, with the new bundle's loader
mkdir -p bundle && tar -xzf bundle.tar.gz -C bundle
./bundle/airgap-load.sh /path/to/<release-tarball>.tar.gz

# 2. Upgrade
sudo bash ./upgrade.sh --offline --bundle bundle.tar.gz --to v1.1.0
```

`--offline` changes three things. The bundle comes from the file you name.
The stack runs the images you loaded (the air-gap overlay, as `install.sh
--offline` chose). And instead of pulling, the script checks that every image
the new version needs is loaded, including the one the gateway is built from;
if one is missing, it names it and stops before anything restarts. The rest is
as connected: a database snapshot first, the shared secrets newer versions
need added to `.env` if missing, the gateway rebuilt from the new `nginx/`, and
a health wait that, on failure, restores the snapshot and rolls back.

The gateway's base image is in tarballs from the release after v2.13.0; for an
older one, see [the gateway's base image](install-airgap.md#the-gateways-base-image).

Do not upgrade by loading the tarball and running `docker compose up -d`, as
this page used to say. That keeps the old compose files and `.env`. An install
from a bundle older than September 2026 has no `CORE_STORAGE_SHARED_SECRET`,
and the core-api in v2.13.0 refuses to start without it. None from before
December 2026 has `TOTP_STORAGE_TOKEN` or `TOTP_ENCRYPTION_KEY`. From the
release after v2.14.0, no one can sign in with a password without the first,
and platform-auth-api will not start without the second once the first is set.

The old images stay on disk, and a rollback needs them. Once you've verified
the new version, clean them up:

```bash
docker image prune  # removes unreferenced images only
```

## Verify after upgrade

```bash
# Version endpoint reflects the new tag
curl -sf http://caura.acme.com/api/version | jq .version
# → "v1.1.0"

# License still valid
curl -s http://caura.acme.com/api/license/status \
  -H "Authorization: Bearer $JWT" | jq .severity
# → "ok"

# Write a test memory + search for it (round-trip through the full stack)
curl -s -X POST http://caura.acme.com/api/memories \
  -H "X-API-Key: $KEY" -H "Content-Type: application/json" \
  -d '{"tenant_id":"...","agent_id":"...","content":"upgrade-smoke","memory_type":"fact"}'
# → 201

# All containers healthy
docker compose ps
```

## Pending registration keys and fleet tokens

Current releases redeem registration keys only as `cark_…` and fleet join
tokens only as `caft_…`. Releases cut before mid-September 2026 issued them as
`mcrk_…` and `mcft_…`. If you upgrade from one of those, a key or token you
handed out that hasn't been used yet is refused:

- `caura init --registration-key=mcrk_…` fails with `registration_key_invalid`.
- `caura join-fleet mcft_…` fails with `token_not_found`.

Issue a new one after upgrading, the same way you issued the first. Both are
one-shot, so installs that already registered or joined a fleet are
unaffected.

## Rollback (connected)

A rollback is an upgrade toward the older tag, so on a connected install it
goes through `upgrade.sh` either way: both spellings of the pinned version key
move, a snapshot is taken, and the result is health-checked. The success banner
prints the route your host can take, so after a live upgrade you can paste what
it gave you.

**Air-gapped installs have their own section below**: the same script, run
with `--offline`. The routes here download.

**If you keep a copy of `upgrade.sh` in the install root.** Neither an install
nor an upgrade puts one there or updates it. So fetch it (the `curl` line)
before each run this way or the CLI's below, not just the first time: an old
copy runs old upgrade logic. One saved before September 2026, for example, does
not add the `CORE_STORAGE_SHARED_SECRET` that v2.13.0 needs, and one saved
before December 2026 does not add the `TOTP_STORAGE_TOKEN` and
`TOTP_ENCRYPTION_KEY` that password sign-in needs from the release after v2.14.0.

```bash
cd /opt/memclaw
sudo curl -fsSL https://onprem.caura.ai/upgrade.sh -o upgrade.sh
sudo bash ./upgrade.sh --to v1.0.0
```

`bash ./upgrade.sh` rather than `./upgrade.sh`: a copy fetched with `curl -o` is
readable but not executable, and nothing in the install sets the bit.

If you installed somewhere other than the path above, add
`--memclaw-home /your/root`. The script resolves the install root from its  <!-- legacy-name-ok: the install-root flag, named as the script names it -->
environment or that flag and never from the working directory, so the `cd`
above does not tell it where to look — and the banner printed at the end of an
upgrade already includes the flag with your root filled in.

**Otherwise fetch it.** This needs nothing installed and is what the banner
falls back to:

```bash
curl -fsSL https://onprem.caura.ai/upgrade.sh | sudo bash -s -- --to v1.0.0
```

`-f` matters here rather than being habit: without it, an error page from a
broken endpoint is piped into `sudo bash` instead of `curl` failing.

**If the operator CLI is installed**, `memclawctl rollback` is a shorthand for  <!-- legacy-name-floor: the shipped CLI's own command; an install whose CLI predates the alias has only this spelling -->
the first form, and it picks the version for you: it reads the
`.memclaw-prev-version` marker that `upgrade.sh` writes before it changes  <!-- legacy-name-floor: the on-disk marker file upgrade.sh writes -->
anything, then runs the install root's copy of `upgrade.sh`, the one the first
form needs, with `--to <that version>`. Do not prefix it
with `sudo` — `upgrade.sh` elevates itself when it cannot reach the Docker
daemon, whereas `sudo` in front of the CLI looks for the CLI on root's `PATH`,
where a per-user install is not.

The banner does not try to detect the CLI, for that same reason: it prints while
running as root, where a per-user install is invisible.

On a connected install, do not edit the version in `.env` by hand instead —
which older revisions of this page suggested. Going through `upgrade.sh` moves
both spellings of the key, snapshots first and health-checks after; a hand edit
does none of that and can fail silently, as the next section explains.

## Rollback (air-gapped)

A rollback is an offline upgrade toward the older tag, with the bundle you
upgraded with: it runs every release since v2.11.16, the first with an air-gap
tarball. The success banner of the upgrade prints the line with your paths
filled in:

```bash
sudo bash ./upgrade.sh --offline --bundle bundle.tar.gz --to v1.0.0
```

The CLI does the same with `cauractl rollback --offline --bundle bundle.tar.gz`,
once the `upgrade.sh` you upgraded with is copied into the install root.

**It only works if the old images are still loaded.** `docker image prune`
after a successful upgrade is what removes them, so if that has already run,
load the previous release tarball first with `./airgap-load.sh`.

If you cannot run the script, roll back by hand, from the install root:

**1. Find out which spelling of the version key your `.env` actually carries**
— run `grep -nE '^(CAURA|MEMCLAW)_VERSION=' .env`. Do not skip this and reach  <!-- legacy-name-ok: names both spellings of the version key, which is the whole point of the command -->
for a `sed`: a pattern anchored on the spelling the file does *not* have
matches nothing, exits 0 and prints nothing. `up -d` then re-resolves to the
tag already running, every health check passes because nothing changed, and the
rollback reports success without having happened.

**2. Set every line that printed to the old tag.** If both are present they
must agree — the newer spelling is read first, so a half-edited pair resolves
to the stale one.

**3. Roll**, with the overlay that resolves images locally, then **4. verify**
rather than assume:

```bash
docker compose -f docker-compose.yml -f docker-compose.airgap.yml up -d
docker compose ps
curl -sf http://<your-host>/api/version | jq .version
```

Step 4 is not ceremony. The failure mode this procedure has, and that
`upgrade.sh` exists to remove on connected hosts, is reporting success while
running the version you were trying to leave.

**Caveat**: Alembic doesn't auto-downgrade. If the new version shipped a
destructive migration, rollback requires restoring from the backup you
took in step 1:

```bash
./scripts/restore.sh /opt/memclaw/backups/memclaw-backup-<last-good>.tar.gz
```

Caura commits to making minor-version migrations backwards-compatible
within the same major. Cross-major migrations (v1.x → v2.x) will call
this out in the release notes.


## Broker-free release compatibility and rollback

Install/upgrade preflight requires the admin image capability
`ai.caura.admin-audit-transport=storage-http-inprocess-v1`, including for
`latest`. See [admin audit transport](admin-audit-transport.md) for the paired
release requirement and verification. A rollback to the recorded previous
older numeric version restores its version-bound compose/nginx snapshot; it allows an
unlabeled image only when that snapshot restores RabbitMQ. Arbitrary older
targets need the matching older installer. Forward upgrades still require the
capability. The initial check stops before backup or install file changes.
`--dry-run --offline` verifies the loaded image capability without pulling.
Connected dry-run states that compatibility remains unverified until execution. Forward re-upgrades use the supplied/download
bundle; only a recorded numeric downgrade restores the saved snapshot. The
script logs this choice explicitly. Nginx restoration overlays saved files and
preserves files added since the snapshot.

An offline rollback to a compose file that still declares RabbitMQ requires
`rabbitmq:3-management-alpine` to remain loaded locally. Keep that image and its
named volume until the rollback window closes; the new image tarball does not
carry it. Do not add `--remove-orphans` during the upgrade. See
[retired broker artifacts](day2-ops.md#retired-broker-artifacts) for deliberate
container cleanup after verifying the upgrade.

## Host setup proof release

First release an auth image advertising `ai.caura.setup-proof=file-v1`, then
publish the matching installer bundle and CLI. The bundle must include both
`scripts/setup-token.sh` and `scripts/setup_token.py`. Local bundles missing a
required helper are refused before backup or refresh; an unsupported auth image
or failed proof preparation restores the previous version/Compose files before
service restart.

The installer retains a separate private `setup-token` file and mounts it
read-only into auth-api. A network-disabled, non-logging helper prepares only
that file as the auth image's actual appuser UID/GID. No setup proof is added
to `.env`, and its permission/ownership and existing handling are unchanged.
Configuration-managed environment files and non-owner Compose operators do not
need a new environment-file permission policy. Only reading the private proof
for browser/CLI setup requires authorized root/service-owner access.

Dry-run and recorded rollback do not create a new proof. Compatible forward
upgrades backfill missing proof, including incomplete installations. Manual
installs need an explicit file mount and container setting, or the existing
environment-token alternative. Completed installs need no database migration.
See [host proof and first-run clients](setup-host-proof.md).

### Missing setup-token after a manual refresh or restore

The new auth-api mount uses `create_host_path: false`. A direct
`docker compose up -d` with a missing `setup-token` fails with a bind-source
error until the private file exists and is prepared for the auth image's UID.
Automatic installation and forward upgrade handle this, but a same-version
upgrade is a no-op. For a hand-refreshed Compose file, restored tree or deleted
proof, follow [the targeted recovery procedure](troubleshooting.md#missing-setup-token-bind-source)
before retrying Compose. That procedure preserves `.env` and other credentials;
an arbitrary empty file or world-readable token is not a recovery.
