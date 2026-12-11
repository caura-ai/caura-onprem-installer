# Install guide — air-gapped

For customer VMs with **no outbound internet**. The tarball bundles every
image needed (Caura services + upstream bases: Postgres/pgvector, Redis, and gateway build bases) so `docker compose` never needs to pull.

> **Local embeddings (`--embedding-provider local`).** A true air-gap
> install needs the bundled embedder image (`memclaw-core-api-embedder`,
> model weights baked in, ~1.5 GB) — it swaps in via
> `docker-compose.embedder.yml` and the installer engages it automatically
> when `EMBEDDING_PROVIDER=local` and no LLM key is set. **Confirm the
> embedder image for your target version is present in the release
> tarball before installing** (`docker images | grep core-api-embedder`,
> tag must match `CAURA_VERSION`). If it's absent, either obtain a
> tarball that includes it from Caura, or run connected with an external
> embedding provider (OpenAI / Anthropic / Gemini). Without an embedder
> image, memory writes still work but semantic recall returns
> `503 Embedding service unavailable`.

Set `CAURA_RELEASE_VERSION` to the compatible release loaded from the paired
tarball; see [admin audit transport](admin-audit-transport.md). Pass it with
`--version`: without it the installer uses its built-in default, `v2.15.0`, and
stops before changing anything if that release's images are not loaded.

## Prerequisites

- Ubuntu 22.04 or equivalent, **Docker ≥ 24**, **docker compose v2**.
- **8 GB RAM**, **50 GB disk**.
- A DNS record for the customer hostname pointing to the VM.
- A TLS cert for that hostname (`cert.pem` + `key.pem`).
- The Caura-issued `license.key` file.
- The release tarball:
  - `memclaw-onprem-<version>.tar.gz` (images, ≈2 GB compressed)
  - Its checksum and that checksum's signature, from the same folder
    (`https://onprem.caura.ai/releases/<version>/`): `<tarball>.sha256` and
    `<tarball>.sha256.sigstore.json`. Keep all three files together.
  - The bundle repo contents (`docker-compose.yml`, `install.sh`, etc. —
    text-only, KB-sized)
- [cosign](https://github.com/sigstore/cosign/releases) v3 or later, on the
  VM's `PATH`. Download it on the connected machine from Sigstore's own
  release page, check it as that page describes, and copy the binary across.

Transfer both to the VM however you prefer (SCP over an internal bastion,
USB, physical media).

## 1. Load the images

```bash
./airgap-load.sh /path/to/memclaw-onprem-<version>.tar.gz
# → Loading images from memclaw-onprem-<version>.tar.gz
# → Loaded images:
#     memclaw-onprem/platform-auth:v1.0.0
#     memclaw-onprem/platform-admin:v1.0.0
#     ...
#     pgvector/pgvector:pg16
#     redis:7-alpine
```

The script auto-detects `memclaw-onprem-*.tar.gz` in the current directory
if you don't pass a path.

### Checking that the release built the tarball

`airgap-load.sh` loads nothing until it has checked the tarball. The release
signs the tarball's checksum with Sigstore's keyless signing, and the script:

1. reads the version from the tarball's name, so keep the published name;
2. runs `cosign verify-blob` on `<tarball>.sha256` with its
   `.sha256.sigstore.json` bundle. The signer must be exactly
   `https://github.com/caura-ai/caura-enterprise/.github/workflows/release-onprem.yml@refs/tags/onprem-<version>`,
   issued by `https://token.actions.githubusercontent.com`. Verification works
   offline: it uses the bundle's transparency-log proof and the Sigstore
   trusted root this bundle ships in `scripts/sigstore/trusted_root.json`,
   never one downloaded with the tarball;
3. compares the tarball's SHA-256 with that signed checksum.

Any failure stops before `docker load` and says which check failed: a
missing file, no cosign, a signature from anything but that release, or a
tarball that does not match. Do not use a tarball that fails.

What this protects, and what it does not: it proves the tarball is the one
the release built, whoever could replace files in the release folder. The
check itself -- `airgap-load.sh` and `scripts/sigstore/trusted_root.json` --
arrives in the installer bundle from `onprem.caura.ai`, and nothing here
verifies that bundle. Fetch the bundle over HTTPS from `onprem.caura.ai` or
get it from Caura by another route you trust, and keep the tarball and its
two files in a directory only you can write, so nothing can swap the
tarball between the check and the load.

The same check by hand, on the connected machine, with `<tarball>` and
`<version>` replaced by the real file name and version:

```bash
cosign verify-blob <tarball>.sha256 \
  --bundle <tarball>.sha256.sigstore.json \
  --certificate-identity "https://github.com/caura-ai/caura-enterprise/.github/workflows/release-onprem.yml@refs/tags/onprem-<version>" \
  --certificate-oidc-issuer "https://token.actions.githubusercontent.com"
echo "$(awk 'NR == 1 { print $1 }' <tarball>.sha256)  <tarball>" | sha256sum -c -
```

Tarballs from before signed releases have no bundle. To load one, or any
tarball you have verified some other way, pass `--skip-verify`:

```bash
./airgap-load.sh --skip-verify /path/to/<tarball>.tar.gz
```

It loads without checking and prints a warning saying so.

### The gateway's base image

The gateway is the one image the VM builds itself, from the bundle's
`nginx/`, and the build needs the image `nginx/Dockerfile` starts from
(`FROM nginx:1.31-alpine`). Tarballs from the release after v2.13.0
carry it. With an older tarball, `airgap-load.sh` warns that it is
missing; bring it over from a machine with internet access. An older
bundle names `nginx:1.27-alpine` instead: set `BASE` below to the image
the warning prints, which is the one your bundle's `nginx/Dockerfile`
names.

```bash
# On the connected machine. BASE must match the FROM line of your
# bundle's nginx/Dockerfile.
BASE=nginx:1.31-alpine
docker pull --platform linux/amd64 "$BASE"
docker save "$BASE" | gzip > gateway-base.tar.gz

# On the VM, after copying the file across
gunzip -c gateway-base.tar.gz | docker load
```

`airgap-load.sh` also removes any gateway image the tarball itself
carried (tarballs up to v2.13.0 did). That image is not the on-prem
gateway and cannot route this stack.

## 2. Run the installer in offline mode

```bash
./install.sh \
  --non-interactive \
  --offline \
  --hostname caura.acme.com \
  --admin-email admin@acme.com \
  --admin-password-file /run/secrets/admin_pw \
  --license /path/to/license.key \
  --embedding-provider local \
  --email-provider log \
  --version "$CAURA_RELEASE_VERSION"
```

The `--offline` flag:
- Skips `docker compose pull` (which would 401 without ghcr credentials)
- Verifies the upstream base images (`pgvector/pgvector:pg16`, `redis:7-alpine`) and the gateway's base image are present
  locally — fails fast if not
- Uses `docker-compose.airgap.yml` overlay so service images resolve to
  `memclaw-onprem/*:<version>` (the locally-loaded tags)

If you're running as a non-root user, `install.sh` auto-re-executes via
`sudo` — add your user to the `docker` group first to avoid the prompt:

```bash
sudo usermod -aG docker $(whoami) && newgrp docker
```

## 3. Bootstrap wizard

Two options, both do the same thing:

**A. Pass all values to install.sh (as above)** — fully unattended.

**B. Pass `--skip-admin` and finish in the browser**:
```bash
./install.sh --non-interactive --offline --hostname ... --license ... --skip-admin
# → Visit https://caura.acme.com/setup
```

The web wizard uploads the license, creates the first admin, and prints
the API key exactly once. It then disappears — re-visiting `/setup`
returns 404 from then on (enforced server-side by the first-run gate in
`platform_auth_api.routers.setup._admin_exists()`).

## 4. Verify

```bash
# Health via the gateway (port 80)
curl -sf http://caura.acme.com/healthz
# → ok

# License status — behind JWT auth, use the admin account you just created
JWT=$(curl -s -X POST http://caura.acme.com/api/auth/user/login \
  -H "Content-Type: application/json" \
  -d '{"email":"admin@acme.com","password":"..."}' \
  | jq -r .access_token)

curl -s http://caura.acme.com/api/license/status \
  -H "Authorization: Bearer $JWT" | jq '.severity, .days_remaining'
# → "ok"
# → 364
```

All 11 containers should be `running`:

```bash
docker compose -f /opt/memclaw/docker-compose.yml \
  -f /opt/memclaw/docker-compose.airgap.yml ps
```

## 5. Phone-home: off by default in air-gap

Air-gap licenses are issued with `phone_home_enabled=false`. The on-prem
stack never attempts to reach `ops.caura.ai` and a `tcpdump` from the VM
during a full smoke run shows zero outbound traffic outside RFC1918.

If your licence needs to be re-issued (expiry approaching, new seat
count), Caura mints a replacement in their ops portal, you transfer the
new `.key` file to the VM and drop it in:

```bash
sudo cp new-license.key /opt/memclaw/license/license.key
# That is the whole action: both services re-verify hourly.
# To take effect now instead, restart the two that hold the license —
# but note a restart refuses to start on an invalid key, whereas the
# hourly loop keeps serving the cached one.
docker compose restart platform-admin-api platform-auth-api
```

## Upgrades

Load the new release tarball with `airgap-load.sh`, then run
`upgrade.sh --offline` with the new installer bundle. The steps are in
[`upgrade.md`](upgrade.md#air-gap-upgrade).
