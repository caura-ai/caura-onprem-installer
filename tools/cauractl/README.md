# cauractl

Release A also installs `cauractl`; both console entries load this same Click
command group, while existing runbooks keep their established default.

Day-2 operations CLI for an on-prem Caura deployment. Talks to the
running stack over HTTP — no direct DB access — so the same tool works
in connected and air-gapped installs.

## Install

On the host, which is the only place it runs today:

```
pipx install ./tools/cauractl      # editable for dev
pip install cauractl               # once published
```

### There is no in-image path yet

This section used to say the CLI was *"shipped inside the app-frontend /
platform-admin-api images"* and could be run with
`docker compose exec platform-admin-api memclawctl <command>`. **Neither image  <!-- legacy-name-floor: quotes the removed instruction verbatim; the shipped CLI's own command -->
contains it**, so that command returns
`exec: "memclawctl": executable file not found in $PATH`. Three independent  <!-- legacy-name-floor: the error string a customer actually sees -->
reasons, none of which a change in this repo can alter:

- Both images are built in `caura-ai/caura-enterprise`. That repository has no
  `tools/` tree at all, and `platform-admin-api/Dockerfile` copies only the
  workspace manifests, its own `src/`, `common/` and its entrypoint — so this
  package is not in the build context.
- `app-frontend` is a `node` build stage serving a static export from
  `nginx:alpine`. It has no Python interpreter, so installing a Python CLI there
  means adding a runtime nothing else in the image uses.
- Neither on-prem repo builds an image that installs it either: `nginx/` is
  `nginx:1.31-alpine` plus the gateway's templates, and `core-api-embedder/`
  layers sentence-transformers onto the core-api image.

Whether an image *should* carry the CLI is an open question for whoever owns
those recipes; it is not answerable from here. Until it is answered, the host
install above is the supported path.

## Commands

| Command | Purpose |
|---|---|
| `cauractl status` | Print `/setup/status` + `/license/status` side-by-side |
| `cauractl setup` | Interactive first-run wizard (CLI alternative to `/setup`) |
| `cauractl create-org --name Acme --slug acme` | Create another org |
| `cauractl create-admin --org acme --email x --password-stdin` | Add an admin to an existing org |
| `cauractl issue-api-key --org acme --label ci` | Mint a tenant API key |
| `cauractl license load /path/to/license.key` | Hot-reload a new license |
| `cauractl license status` | Pretty-print current license + days remaining |
| `cauractl backup --out /backups/` | Wraps scripts/backup.sh |
| `cauractl restore --from <tar.gz>` | Wraps scripts/restore.sh |
| `cauractl upgrade --to <version> [--dry-run] [--no-backup] [-y] [--offline --bundle <bundle.tar.gz>]` | Delegates to `$CAURA_HOME/upgrade.sh` — pre-upgrade pg_dump, pull (with `--offline`, a check that the images are loaded), rolling up, health-stability check, auto-rollback |
| `cauractl rollback [-y] [--offline --bundle <bundle.tar.gz>]` | Roll back to the version recorded in `.memclaw-prev-version` (written by upgrade.sh) |  <!-- legacy-name-floor: the on-disk marker file upgrade.sh writes -->
| `cauractl plugin install-url --fleet-id <id> [--api-url ...] [--api-key ...]` | Print the exact `curl -X POST \| bash` command a customer runs on an OpenClaw VM |
| `cauractl memory export <tenant> --api-key mc_...` | Stream all memories for a tenant to JSONL |
| `cauractl memory import <tenant> --api-key mc_... --file dump.jsonl` | Load a JSONL dump back into a tenant |
| `cauractl api <METHOD> <PATH> [--body file\|-] [--api-key mc_...]` | Generic authenticated passthrough to the running stack |

`upgrade` and `rollback` run the copy of `upgrade.sh` in the install root, and
neither an install nor an upgrade puts one there or updates it. Fetch it before
each run, as [`docs/upgrade.md`](../../docs/upgrade.md#rollback-connected)
shows, since an old copy runs old upgrade logic. On an air-gapped host, copy
there the `upgrade.sh` you brought with the bundle you are using. Both commands exit with
`upgrade.sh`'s exit code.

### Where each command runs

Every command runs on the host. The column that used to sit beside this one
described a `docker compose exec` path that does not exist — see above.

| Command | Needs host access beyond the HTTP API |
|---|---|
| status, license, api, memory export/import | no — HTTP only |
| setup | no — HTTP only, but it prompts interactively |
| backup, restore, upgrade, rollback | **yes** — Docker socket and the install directory |
| plugin install-url | no — prints a command, calls nothing |

That last row is the one that would still matter if an in-image path were ever
built: those four cannot work from inside a service container regardless of
whether the CLI is installed there.

## Authentication

The admin JWT comes from one of two places:

- `--admin-key` on the command line, or
- `CAURA_ADMIN_KEY` — or `MEMCLAW_ADMIN_KEY`, its permanent alias.  <!-- legacy-name-ok: teaches the dual-read spelling cli.py actually reads -->

An empty key is not an error. `_client` attaches an `Authorization` header only
when one is set, so the endpoints that do not need it still work.

`--password-stdin` flows read stdin directly and never echo.

**There is no `login` command and no credentials file.** An earlier version of
this section described a credentials file in the operator's home directory
written by a `login` subcommand, and an "inside the admin container" path using
a service-internal key. None of the three exists: `cli.py` resolves the key
from the flag and those two environment variables and nothing else, and `src/`
contains no `login` command and no reference to a credentials file.

First-run setup also requires the host token provisioned by `install.sh`.
`cauractl setup` reads the install root's `setup-token` file; override its path
with `--setup-token-file` or `SETUP_TOKEN_FILE`. For a manual server using
`SETUP_TOKEN` instead of a mounted file, put the same value in an operator-owned
mode-0600 local file and pass its path with `--setup-token-file`. No default
install-root proof file is required when that flag is supplied. Never pass the
proof itself as an argument. See the complete example in
[host proof](../../docs/setup-host-proof.md).
