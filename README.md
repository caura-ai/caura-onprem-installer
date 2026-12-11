# Caura Enterprise — On-Prem Deployment

> To protect existing deployments, installed-machine
> identifiers (`/etc/memclaw`, `MEMCLAW_*` vars, the `memclaw` postgres  <!-- legacy-name-floor: lists the frozen installed-machine identifiers -->
> role, the `memclaw-onprem/*` air-gap image tags) are unchanged,  <!-- legacy-name-floor: lists the frozen installed-machine identifiers -->
> permanently: existing installs need nothing.
>
> **Registry image names are the exception, and they have now moved.** The
> compose files pull `ghcr.io/caura-ai/caura-onprem-*`. GHCR has no rename, so
> the `memclaw-*` packages are retained for installs pinned below v2.11.18,  <!-- legacy-name-floor: the retained GHCR packages a pinned install still resolves -->
> which is the first version published under both names. Detail in
> [`docs/env-aliases.md`](docs/env-aliases.md).

Self-hosted Caura Enterprise as a Docker Compose stack. Runs on a
single VM (connected or air-gapped) and is fully managed via a signed
license file issued by Caura.

## Quickstart (connected VM)

The installer defaults to a pinned compatible release (`v2.15.0`) on a fresh
install. To pin another compatible service release, add `--version <release>`;
see [admin audit transport](docs/admin-audit-transport.md). Rerunning it on a
host that already has an install needs `--version`; `upgrade.sh --to` changes
version.

```bash
curl -sL https://onprem.caura.ai/install.sh | bash
```

The installer stands up the stack with sane defaults, then prints the URL
of the first-run wizard where an admin uploads the license and creates the
first user account.

First-admin creation requires possession of the installed signed license.
The wizard, silent installer and `cauractl setup` send the license key in the
admin request body. Update these clients before deploying an auth-api revision
that requires this proof; older clients without it receive 422. A first-admin
password needs at least 12 characters, an uppercase letter and a digit.
License contents are confidential: use HTTPS and keep them out of logs and URLs.
On the host, the license file is readable by local users: complete first-admin
setup promptly and use only hosts with trusted local accounts.

## Quickstart (air-gapped VM)

1. Transfer the release tarball to the VM (any medium — USB, SCP over an
   internal bastion, etc.):
   ```
   memclaw-onprem-<version>.tar.gz
   ```
2. Load the bundled images locally:
   ```
   ./airgap-load.sh
   ```
3. Run the installer in offline mode:
   ```
   ./install.sh --offline --version "$CAURA_RELEASE_VERSION" --license /path/to/license.key
   ```

## Silent / unattended install

Supports every field via CLI flag, env var (`CAURA_*`), or a single
config file:

```bash
./install.sh --config /etc/memclaw/install.conf --non-interactive
```

See `install.conf.example` for the full template.

Every setting also answers to its older `MEMCLAW_*` name — permanently, with no  <!-- legacy-name-ok: teaches the old spelling so a reader recognises it -->
deprecation date, so an existing install needs no change. The one table of both
spellings is [`docs/env-aliases.md`](docs/env-aliases.md).

## Repository layout

```
.
├── docker-compose.yml          # connected stack (pulls from ghcr.io/caura-ai/*)
├── docker-compose.airgap.yml   # overlay: uses locally-loaded images
├── .env.example                # consolidated env template
├── install.conf.example        # silent-install config template
├── install.sh                  # one-liner installer (TBD Phase 5)
├── airgap-load.sh              # docker load < tarball (TBD Phase 4)
├── license/
│   └── README.md               # customer drops license.key here
├── nginx/
│   └── memclaw.conf.template   # SERVER_NAME substituted at container start
├── scripts/
│   ├── backup.sh               # pg_dump + redis BGSAVE
│   ├── restore.sh              # pair to backup.sh
│   ├── set-version.sh          # bump the pinned image tag in an install's .env
│   └── verify/                 # end-to-end smoke scripts
└── docs/
    ├── install.md
    ├── install-airgap.md
    ├── day2-ops.md
    ├── logging.md               # log layout + support-bundle workflow
    ├── upgrade.md
    ├── env-aliases.md            # the one table of old/new env-name pairs
    └── troubleshooting.md
```

## Support

- Issue tracker: contact your Caura representative.
- Status dashboard: `https://ops.caura.ai` (Caura-operated).
- Support bundles: `cauractl support bundle` produces a redacted
  tarball you can email or upload. See [`docs/logging.md`](docs/logging.md).
