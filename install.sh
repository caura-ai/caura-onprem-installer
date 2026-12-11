#!/usr/bin/env bash
# Caura Enterprise — on-prem installer.
#
# Usage:
#   curl -sL https://onprem.caura.ai/install.sh | bash          (zero-config)
#   ./install.sh                                                 (zero-config)
#   ./install.sh --config /etc/memclaw/install.conf --non-interactive  (silent)
#   ./install.sh --hostname ... --admin-email ... --license ... --non-interactive
#
# Precedence (highest wins): CLI flags > env vars (CAURA_*) > --config file
# > defaults. Neither mode prompts — the one-liner auto-generates secrets
# and hands off to /setup (web wizard or cauractl), silent demands
# everything upfront.
#
# Exit codes: 0 success · 1 preflight fail · 2 missing required input in
# non-interactive mode · 3 docker pull/up failure · 4 license invalid
# · 5 setup/admin creation failed.

set -euo pipefail

# shellcheck disable=SC2034  # VERSION is a script-level marker for ops; not consumed by code
VERSION="1.0.0"

# ── Defaults ────────────────────────────────────────────────────────────────
#
# Every knob below is read under both spellings: the historical one resolves
# first, exactly as it always has, and the CAURA_* name then overrides it WHEN
# IT IS NON-EMPTY. Old names keep working forever (rule 3); nothing here is
# renamed.
#
# FIRST NON-EMPTY, NEVER FIRST DEFINED — and the difference is the whole point.
# These names land in install.conf and .env, files a customer hand-edits, so the
# ordinary half-migrated state is a new name PRESENT AND BLANK beside an old one
# that still holds the value. A first-defined resolution reads that blank as an
# answer; `:-` treats it as absent and falls through, which is the only correct
# reading of a template somebody has started filling in. Several consumers below
# treat an empty value as "skip this" rather than "refuse" — see the notes at
# the embedding-provider auto-flip and the bundle-dir probe — so resolving to ""
# would silently disable a check rather than fail loudly.
#
# Both spellings are written out in full at every site rather than built from a
# shared suffix: the old names have to stay greppable, because grepping for them
# is how this migration is tracked.
# Defaults for these six are NOT applied here — see "Apply defaults" below.
CAURA_HOME="${CAURA_HOME:-${MEMCLAW_HOME:-}}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
CONFIG_FILE=""
AUTH_RATE_LIMIT_RPS="${AUTH_RATE_LIMIT_RPS:-}"
AUTH_RATE_LIMIT_BURST="${AUTH_RATE_LIMIT_BURST:-}"
NON_INTERACTIVE="false"
OFFLINE="${MEMCLAW_OFFLINE:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
OFFLINE="${CAURA_OFFLINE:-$OFFLINE}"
SKIP_ADMIN="${MEMCLAW_SKIP_ADMIN:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
SKIP_ADMIN="${CAURA_SKIP_ADMIN:-$SKIP_ADMIN}"

HOSTNAME="${MEMCLAW_HOSTNAME:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
HOSTNAME="${CAURA_HOSTNAME:-$HOSTNAME}"
ADMIN_EMAIL="${MEMCLAW_ADMIN_EMAIL:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
ADMIN_EMAIL="${CAURA_ADMIN_EMAIL:-$ADMIN_EMAIL}"
ADMIN_PASSWORD="${MEMCLAW_ADMIN_PASSWORD:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
ADMIN_PASSWORD="${CAURA_ADMIN_PASSWORD:-$ADMIN_PASSWORD}"
ADMIN_PASSWORD_FILE="${MEMCLAW_ADMIN_PASSWORD_FILE:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
ADMIN_PASSWORD_FILE="${CAURA_ADMIN_PASSWORD_FILE:-$ADMIN_PASSWORD_FILE}"
LICENSE_PATH="${MEMCLAW_LICENSE:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
LICENSE_PATH="${CAURA_LICENSE:-$LICENSE_PATH}"
LICENSE_URL="${MEMCLAW_LICENSE_URL:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
LICENSE_URL="${CAURA_LICENSE_URL:-$LICENSE_URL}"
JWT_SECRET_FILE="${MEMCLAW_JWT_SECRET_FILE:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
JWT_SECRET_FILE="${CAURA_JWT_SECRET_FILE:-$JWT_SECRET_FILE}"
POSTGRES_PASSWORD_FILE="${MEMCLAW_POSTGRES_PASSWORD_FILE:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
POSTGRES_PASSWORD_FILE="${CAURA_POSTGRES_PASSWORD_FILE:-$POSTGRES_PASSWORD_FILE}"
CORE_ADMIN_API_KEY_FILE="${MEMCLAW_CORE_ADMIN_API_KEY_FILE:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
CORE_ADMIN_API_KEY_FILE="${CAURA_CORE_ADMIN_API_KEY_FILE:-$CORE_ADMIN_API_KEY_FILE}"
OPENAI_API_KEY_FILE="${MEMCLAW_OPENAI_API_KEY_FILE:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
OPENAI_API_KEY_FILE="${CAURA_OPENAI_API_KEY_FILE:-$OPENAI_API_KEY_FILE}"
# External Postgres (blank = use the bundled `postgres` service). Set these
# to point at a managed/external instance (RDS, Cloud SQL, AlloyDB, etc.).
# The external DB must have the pgvector extension available + a user with
# CREATE privileges. See docs/database.md.
POSTGRES_HOST="${MEMCLAW_POSTGRES_HOST:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
POSTGRES_HOST="${CAURA_POSTGRES_HOST:-$POSTGRES_HOST}"
POSTGRES_PORT="${MEMCLAW_POSTGRES_PORT:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
POSTGRES_PORT="${CAURA_POSTGRES_PORT:-$POSTGRES_PORT}"
POSTGRES_USER="${MEMCLAW_POSTGRES_USER:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
POSTGRES_USER="${CAURA_POSTGRES_USER:-$POSTGRES_USER}"
POSTGRES_DB="${MEMCLAW_POSTGRES_DB:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
POSTGRES_DB="${CAURA_POSTGRES_DB:-$POSTGRES_DB}"
POSTGRES_REQUIRE_SSL="${MEMCLAW_POSTGRES_REQUIRE_SSL:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
POSTGRES_REQUIRE_SSL="${CAURA_POSTGRES_REQUIRE_SSL:-$POSTGRES_REQUIRE_SSL}"
LLM_PROVIDER="${MEMCLAW_LLM_PROVIDER:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
LLM_PROVIDER="${CAURA_LLM_PROVIDER:-$LLM_PROVIDER}"
EMAIL_PROVIDER="${MEMCLAW_EMAIL_PROVIDER:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
EMAIL_PROVIDER="${CAURA_EMAIL_PROVIDER:-$EMAIL_PROVIDER}"
EMBEDDING_PROVIDER="${MEMCLAW_EMBEDDING_PROVIDER:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
EMBEDDING_PROVIDER="${CAURA_EMBEDDING_PROVIDER:-$EMBEDDING_PROVIDER}"
CAURA_VERSION="${CAURA_VERSION:-${MEMCLAW_VERSION:-}}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
# The sudo re-exec hands this run's resolved values to the child through the
# environment. A version that was only the built-in default must not arrive
# there looking chosen: the child, as root, decides again whether this host
# already has an install (see "Apply defaults").
[ "${INSTALL_VERSION_DEFAULTED:-}" != true ] || CAURA_VERSION=""

# TLS — four modes:
#   "self-signed" (default!) — we generate a 10y RSA-2048 cert on first
#       install with openssl. Idempotent across re-runs.
#   "byo" — customer passes --tls-cert + --tls-key (corporate CA, etc.).
#   "letsencrypt" — Caddy sidecar handles ACME issuance + renewal. Needs
#       --tls-domain (publicly resolvable FQDN) + --tls-email. Port 80
#       must be reachable from the internet for HTTP-01 challenge.
#   "" (empty) — HTTP-only. Only reachable by passing
#       --acknowledge-insecure; install.sh refuses otherwise.
TLS_MODE="${MEMCLAW_TLS_MODE:-self-signed}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
TLS_MODE="${CAURA_TLS_MODE:-$TLS_MODE}"
TLS_CERT_FILE="${MEMCLAW_TLS_CERT_FILE:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
TLS_CERT_FILE="${CAURA_TLS_CERT_FILE:-$TLS_CERT_FILE}"
TLS_KEY_FILE="${MEMCLAW_TLS_KEY_FILE:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
TLS_KEY_FILE="${CAURA_TLS_KEY_FILE:-$TLS_KEY_FILE}"
TLS_DOMAIN="${MEMCLAW_TLS_DOMAIN:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
TLS_DOMAIN="${CAURA_TLS_DOMAIN:-$TLS_DOMAIN}"
TLS_EMAIL="${MEMCLAW_TLS_EMAIL:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
TLS_EMAIL="${CAURA_TLS_EMAIL:-$TLS_EMAIL}"
ACK_INSECURE="${MEMCLAW_ACK_INSECURE:-false}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
ACK_INSECURE="${CAURA_ACK_INSECURE:-$ACK_INSECURE}"
BIND_ADDRESS="${MEMCLAW_BIND_ADDRESS:-0.0.0.0}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
BIND_ADDRESS="${CAURA_BIND_ADDRESS:-$BIND_ADDRESS}"

# ── Helpers ─────────────────────────────────────────────────────────────────
log()   { printf '\033[36m==>\033[0m %s\n' "$*"; }
warn()  { printf '\033[33m!!\033[0m  %s\n' "$*" >&2; }
# "$1", not "$*". Every call site passes the exit code as $2, and "$*" joined it
# into the printed text — "ERROR Unknown flag: --bogus 2". warn() above keeps
# "$*" on purpose: it takes no exit code, and one call passes three separate
# message arguments.
die()   { printf '\033[31mERROR\033[0m %s\n' "$1" >&2; exit "${2:-1}"; }

read_file() { [ -n "${1:-}" ] && [ -f "$1" ] && cat "$1"; }
random_hex() { head -c "$1" /dev/urandom | xxd -p -c "$1"; }

# The images a Dockerfile builds FROM, one per line: the first argument after
# FROM that is not a --flag, skipping `scratch` and earlier stages. airgap-load.sh
# and upgrade.sh carry the same function, and the release reads nginx/Dockerfile
# by the same rule to put the gateway's base in the air-gap tarball.
gateway_bases() {
  awk 'toupper($1) == "FROM" {
      img = ""
      for (i = 2; i <= NF; i++) if ($i !~ /^--/) { img = $i; break }
      if (img != "" && img != "scratch" && !(img in stage) && !(img in seen)) { print img; seen[img] = 1 }
      for (j = i + 1; j < NF; j++) if (toupper($j) == "AS") stage[$(j + 1)] = 1
    }' "$1"
}

# --offline: everything compose will need must already be loaded. The service
# images resolve through the airgap overlay; the upstream bases keep their
# Docker Hub names; and the gateway is built on this host from nginx/Dockerfile,
# so the image that build starts from has to be here too.
check_offline_images() {
  local img missing="" bases
  [ -f nginx/Dockerfile ] || die "--offline: nginx/Dockerfile missing from the bundle, so the gateway can be neither checked nor built. Extract the whole installer bundle and run install.sh from it." 3
  bases=$(gateway_bases nginx/Dockerfile)
  # One image per word, by design.
  # shellcheck disable=SC2086
  for img in pgvector/pgvector:pg16 redis:7-alpine $bases; do
    docker image inspect "$img" >/dev/null 2>&1 || missing="$missing $img"
  done
  [ -z "$missing" ] || die "--offline: upstream base images missing:${missing}. Run airgap-load.sh first. Tarballs up to v2.13.0 do not carry the gateway's base image; docs/install-airgap.md says how to bring it." 3
}

# Image capability, rather than a guessed minimum version. It also guards the
# built-in default: a default that lost the label would stop here, before any
# install file is written. Never bypass this for an old tag or mutable latest.
_check_admin_audit_transport() {
  local version="$1" offline="$2" fetch="${3:-true}" image capability
  if [ "$offline" = "true" ]; then
    image="memclaw-onprem/platform-admin:$version"  # legacy-name-floor: published offline alias retained for existing air-gap bundles
    docker image inspect "$image" >/dev/null 2>&1 \
      || die "--offline: not loaded: $image. Load that release's tarball with airgap-load.sh, or name the release you loaded: install.sh --version <release>, upgrade.sh --to <release>." 3
  else
    image="ghcr.io/caura-ai/caura-onprem-platform-admin:$version"
    if [ "$fetch" = "true" ]; then
      docker pull "$image" >/dev/null \
        || die "Cannot fetch admin image $image. For an air-gap use upgrade.sh --offline --bundle <bundle.tar.gz> --to <version>. No running service has been changed." 3
    fi
  fi
  capability=$(docker image inspect --format '{{ index .Config.Labels "ai.caura.admin-audit-transport" }}' "$image") \
    || die "Cannot inspect admin audit capability on $image. No running service has been changed." 3
  [ "$capability" = "storage-http-inprocess-v1" ] \
    || die "Admin image $image lacks direct audit persistence (ai.caura.admin-audit-transport=storage-http-inprocess-v1). Obtain a paired service release, or use the installer matching the older release. The broker-free stack has not been started. See docs/admin-audit-transport.md." 1
}

# JSON strings for the setup body, without adding a host-side jq dependency.
# Escape every ASCII control byte (Bash strings cannot contain NUL), as well as
# quotes and backslashes, so password-file contents cannot alter the request.
json_string() {
  local value="$1" code char escaped
  value="${value//\\/\\\\}"
  value="${value//\"/\\\"}"
  for ((code=1; code<32; code++)); do
    printf -v char '\\%03o' "$code"
    printf -v char '%b' "$char"
    printf -v escaped '\\u%04x' "$code"
    # Unquoted on purpose: bash 4.2 and older (Amazon Linux 2, CentOS 7) keep
    # the quotes of a quoted replacement in the result, which breaks the JSON.
    # Neither needs quoting: a control byte is no glob character, and an
    # expanded \uXXXX is taken as it is.
    value="${value//$char/$escaped}"
  done
  printf '"%s"' "$value"
}

setup_admin_payload() {
  printf '{"email":%s,"password":%s,"org_name":%s,"license_key":%s,"setup_token":%s}' \
    "$(json_string "$1")" "$(json_string "$2")" \
    "$(json_string "$3")" "$(json_string "$4")" "$(json_string "$5")"
}

validate_setup_password() {
  local password="$1"
  [[ ${#password} -ge 12 && ${#password} -le 256 \
     && "$password" =~ [[:upper:]] && "$password" =~ [[:digit:]] ]] \
    || die "Admin password must be 12–256 characters with an uppercase letter and a digit" 2
}

setup_admin_error_detail() {
  # Validation responses can echo password/license inputs. Show only the
  # server's detail/message fields, never the whole request-bearing response.
  if command -v python3 >/dev/null; then
    python3 -c '
import json
import sys

try:
    detail = json.load(sys.stdin).get("detail")
    if isinstance(detail, str):
        print(detail)
    elif isinstance(detail, list):
        for error in detail:
            if isinstance(error, dict) and isinstance(error.get("msg"), str):
                print(error["msg"])
except (ValueError, AttributeError):
    pass
'
  else
    # Python is optional on the host; do not expose raw validation inputs as a
    # fallback. The status and early policy validation still identify failures.
    printf 'Use the setup wizard for validation details (python3 is unavailable).\n'
  fi
}

# ── Parse CLI flags ────────────────────────────────────────────────────────
usage() {
  sed -n '2,/^$/{s/^# \{0,1\}//;p;}' "$0" | head -n 40
  exit 0
}

while [ $# -gt 0 ]; do
  case "$1" in
    --config)                    CONFIG_FILE="$2";              shift 2 ;;
    --non-interactive|-y)        NON_INTERACTIVE="true";        shift   ;;
    --offline)                   OFFLINE="true";                shift   ;;
    --skip-admin)                SKIP_ADMIN="true";             shift   ;;
    --hostname)                  HOSTNAME="$2";                 shift 2 ;;
    --admin-email)               ADMIN_EMAIL="$2";              shift 2 ;;
    --admin-password)            ADMIN_PASSWORD="$2";           shift 2 ;;
    --admin-password-file)       ADMIN_PASSWORD_FILE="$2";      shift 2 ;;
    --license)                   LICENSE_PATH="$2";             shift 2 ;;
    --license-url)               LICENSE_URL="$2";              shift 2 ;;
    --llm-provider)              LLM_PROVIDER="$2";             shift 2 ;;
    --openai-api-key-file)       OPENAI_API_KEY_FILE="$2";      shift 2 ;;
    --postgres-host)             POSTGRES_HOST="$2";            shift 2 ;;
    --postgres-port)             POSTGRES_PORT="$2";            shift 2 ;;
    --postgres-user)             POSTGRES_USER="$2";            shift 2 ;;
    --postgres-db)               POSTGRES_DB="$2";              shift 2 ;;
    --postgres-require-ssl)      POSTGRES_REQUIRE_SSL="true";   shift   ;;
    --email-provider)            EMAIL_PROVIDER="$2";           shift 2 ;;
    --embedding-provider)        EMBEDDING_PROVIDER="$2";       shift 2 ;;
    --memclaw-home)              CAURA_HOME="$2";               shift 2 ;;  # legacy-name-ok: the flag operators already have in their scripts; rule 3 keeps it working
    --version)                   CAURA_VERSION="$2";            shift 2 ;;
    --tls-self-signed)           TLS_MODE="self-signed";        shift   ;;
    --tls-cert)                  TLS_CERT_FILE="$2"; TLS_MODE="byo"; shift 2 ;;
    --tls-key)                   TLS_KEY_FILE="$2";             shift 2 ;;
    --tls-domain)                TLS_DOMAIN="$2";               shift 2 ;;
    --tls-email)                 TLS_EMAIL="$2";                shift 2 ;;
    --tls-letsencrypt)           TLS_MODE="letsencrypt";        shift   ;;
    --bind-address)              BIND_ADDRESS="$2";             shift 2 ;;
    --acknowledge-insecure|--no-tls|--insecure-http)
        TLS_MODE=""; ACK_INSECURE="true";                       shift   ;;
    -h|--help)                   usage ;;
    *) die "Unknown flag: $1" 2 ;;
  esac
done

# ── Apply config file (lower precedence than CLI/env) ──────────────────────
if [ -n "$CONFIG_FILE" ]; then
  [ -f "$CONFIG_FILE" ] || die "Config file not found: $CONFIG_FILE" 2
  log "Loading $CONFIG_FILE"
  # Shell-style parser: ignores lines starting with # or empty, strips
  # surrounding quotes on values. Intentionally minimal — not a TOML parser.
  #
  # THE FILTER. This `case` is a whitelist: a key it does not name is dropped
  # silently, with no warning and no error. So the two branded keys need their
  # caura_* spellings added HERE as well as wherever the value is used — a
  # reader added downstream alone would accept the new key everywhere and read
  # it nowhere, and the config file would look migrated while behaving as if
  # the line were absent.
  #
  # The two new keys collect into temporaries and resolve after the loop rather
  # than assigning as they are seen. Two reasons, and the second is the one that
  # matters: assigning in-loop makes the answer depend on which spelling appears
  # LOWER in the file, and a blank `caura_home =` sitting below a filled old-name
  # key would then win and blank the value. Resolving afterwards is
  # order-independent and first-non-empty in both directions.
  _conf_caura_home=""
  _conf_memclaw_home=""  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
  _conf_caura_version=""
  _conf_memclaw_version=""  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
  while IFS='=' read -r key raw; do
    key="${key// /}"; raw="${raw#"${raw%%[![:space:]]*}"}"
    # Strip a trailing comment, then the surrounding quotes. A quoted value ends
    # at its closing quote and anything past it is commentary; an unquoted one
    # ends at the first whitespace-preceded '#'.
    #
    # Doing this at all is a fix, not a refinement. The previous form removed
    # only a quote at the very END of the line, so any line carrying a trailing
    # comment kept the comment inside the value — and the install.conf.example
    # this repo ships has always had six of them. A silent install from the
    # shipped template resolved its version to
    # `v1.0.0"                        # pin for reproducibility`
    # and wrote that into .env as the image tag. Same for email_provider,
    # llm_provider, embedding_provider, offline and skip_admin.
    case "$raw" in
      '"'*) raw="${raw#\"}"; raw="${raw%%\"*}" ;;
      *)    raw="${raw%%[[:space:]]#*}"; raw="${raw%"${raw##*[![:space:]]}"}" ;;
    esac
    case "$key" in
      ""|\#*) continue ;;
      auth_rate_limit_rps)         [ -z "$AUTH_RATE_LIMIT_RPS" ]       && AUTH_RATE_LIMIT_RPS="$raw" ;;
      auth_rate_limit_burst)       [ -z "$AUTH_RATE_LIMIT_BURST" ]     && AUTH_RATE_LIMIT_BURST="$raw" ;;
      hostname)                    [ -z "$HOSTNAME" ]                  && HOSTNAME="$raw" ;;
      admin_email)                 [ -z "$ADMIN_EMAIL" ]               && ADMIN_EMAIL="$raw" ;;
      admin_password)              [ -z "$ADMIN_PASSWORD" ]            && ADMIN_PASSWORD="$raw" ;;
      admin_password_file)         [ -z "$ADMIN_PASSWORD_FILE" ]       && ADMIN_PASSWORD_FILE="$raw" ;;
      license)                     [ -z "$LICENSE_PATH" ]              && LICENSE_PATH="$raw" ;;
      license_url)                 [ -z "$LICENSE_URL" ]               && LICENSE_URL="$raw" ;;
      llm_provider)                [ -z "$LLM_PROVIDER" ]              && LLM_PROVIDER="$raw" ;;
      openai_api_key_file)         [ -z "$OPENAI_API_KEY_FILE" ]       && OPENAI_API_KEY_FILE="$raw" ;;
      postgres_host)               [ -z "$POSTGRES_HOST" ]             && POSTGRES_HOST="$raw" ;;
      postgres_port)               [ -z "$POSTGRES_PORT" ]             && POSTGRES_PORT="$raw" ;;
      postgres_user)               [ -z "$POSTGRES_USER" ]             && POSTGRES_USER="$raw" ;;
      postgres_db)                 [ -z "$POSTGRES_DB" ]               && POSTGRES_DB="$raw" ;;
      postgres_require_ssl)        [ -z "$POSTGRES_REQUIRE_SSL" ]      && POSTGRES_REQUIRE_SSL="$raw" ;;
      email_provider)              [ -z "$EMAIL_PROVIDER" ]            && EMAIL_PROVIDER="$raw" ;;
      embedding_provider)          [ -z "$EMBEDDING_PROVIDER" ]        && EMBEDDING_PROVIDER="$raw" ;;
      jwt_secret_file)             [ -z "$JWT_SECRET_FILE" ]           && JWT_SECRET_FILE="$raw" ;;
      postgres_password_file)      [ -z "$POSTGRES_PASSWORD_FILE" ]    && POSTGRES_PASSWORD_FILE="$raw" ;;
      core_admin_api_key_file)     [ -z "$CORE_ADMIN_API_KEY_FILE" ]   && CORE_ADMIN_API_KEY_FILE="$raw" ;;
      memclaw_home)                _conf_memclaw_home="$raw" ;;      # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
      caura_home)                  _conf_caura_home="$raw" ;;
      memclaw_version)             _conf_memclaw_version="$raw" ;;   # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
      caura_version)               _conf_caura_version="$raw" ;;
      offline)                     [ -z "$OFFLINE" ]                   && OFFLINE="$raw" ;;
      skip_admin)                  [ -z "$SKIP_ADMIN" ]                && SKIP_ADMIN="$raw" ;;
    esac
  done < "$CONFIG_FILE"

  # First non-empty of the two spellings, then applied only if it is non-empty.
  # The outer guard is what keeps a blank key from clobbering a value the
  # environment or a CLI flag already supplied: a home key with nothing after
  # the `=` is a half-filled template, not an instruction to install into "".
  _conf_home="${_conf_caura_home:-$_conf_memclaw_home}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
  [ -n "$_conf_home" ] && [ -z "$CAURA_HOME" ] && CAURA_HOME="$_conf_home"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
  _conf_version="${_conf_caura_version:-$_conf_memclaw_version}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
  [ -n "$_conf_version" ] && [ -z "$CAURA_VERSION" ] && CAURA_VERSION="$_conf_version"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
fi

# ── Apply defaults ─────────────────────────────────────────────────────────
#
# Last, so the documented order is the order the code runs in:
#
#     CLI flags  >  environment variables  >  --config file  >  defaults
#
# These six carry a NON-EMPTY default, and that is why they used to sit above
# and why the config file used to beat a flag. The other thirteen keys default
# to "", so `[ -z "$VAR" ]` in the config block reads as "nothing higher set
# this" and the file correctly fills the gap. For these six the same guard was
# never true — the install root already held its default by then — so the arms
# were left unguarded, and an unguarded arm overwrites a flag.
#
# The obvious repair, copying `[ -z "$VAR" ]` onto the remaining arms, silently
# does the opposite: with the default already applied the guard never fires and
# the key stops working from the config file at all.
#
# So the defaults move here instead. Every key is now empty until something
# actually sets it, one guard is correct for all twenty-two, and the config file
# fills only what nothing above it supplied. HOSTNAME has always worked this way
# (its default lands further down, next to the generated secrets); this is that
# pattern applied to the rest.
_EMBEDDING_PROVIDER_CHOSEN="$EMBEDDING_PROVIDER"   # before the default lands
CAURA_HOME="${CAURA_HOME:-/opt/memclaw}"  # legacy-name-floor: floor, and the install root default
# The built-in version is for a fresh install. On a host that already has one
# it would re-pin the stack, which can mean a downgrade onto a database a newer
# release has migrated, so a rerun has to name its version.
INSTALL_VERSION_DEFAULTED=false
if [ -z "$CAURA_VERSION" ]; then
  if [ -e "$CAURA_HOME/.env" ] || [ -L "$CAURA_HOME/.env" ]; then
    die "$CAURA_HOME already has an install. To install it again, pass --version <the version its .env pins>; to change version, use upgrade.sh --to <version>. Nothing has been changed." 2
  fi
  INSTALL_VERSION_DEFAULTED=true
fi
export INSTALL_VERSION_DEFAULTED
CAURA_VERSION="${CAURA_VERSION:-v2.15.0}"
OFFLINE="${OFFLINE:-false}"
SKIP_ADMIN="${SKIP_ADMIN:-false}"
EMAIL_PROVIDER="${EMAIL_PROVIDER:-log}"
EMBEDDING_PROVIDER="${EMBEDDING_PROVIDER:-local}"

# Re-export the resolved values so sudo -E preserves them into the child.
# The child re-parses "$@" anyway (which is the primary mechanism), but
# this makes the handoff robust against wrappers that sanitise argv
# (some CI runners, IDE terminals).
export MEMCLAW_HOME="$CAURA_HOME" MEMCLAW_VERSION="$CAURA_VERSION"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
export MEMCLAW_OFFLINE="$OFFLINE" MEMCLAW_SKIP_ADMIN="$SKIP_ADMIN"
export MEMCLAW_HOSTNAME="$HOSTNAME" MEMCLAW_ADMIN_EMAIL="$ADMIN_EMAIL"
export MEMCLAW_ADMIN_PASSWORD="$ADMIN_PASSWORD" MEMCLAW_ADMIN_PASSWORD_FILE="$ADMIN_PASSWORD_FILE"
export MEMCLAW_LICENSE="$LICENSE_PATH" MEMCLAW_LICENSE_URL="$LICENSE_URL"
# And the same resolved values under the CAURA_* spelling, so the two agree in
# the child. Without this the handoff silently inverts the documented
# precedence: a CAURA_* value inherited through `sudo -E` still holds whatever
# the caller's environment had, while its old-name twin carries the value a
# CLI flag or the config file just resolved — and the child, reading the new
# name first, would take the stale one. Only reachable when argv IS sanitised
# (otherwise the child re-parses the flag and corrects itself), which is exactly
# the case this export block exists for.
export CAURA_HOME="$CAURA_HOME" CAURA_VERSION="$CAURA_VERSION"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
export CAURA_OFFLINE="$OFFLINE" CAURA_SKIP_ADMIN="$SKIP_ADMIN"
export CAURA_HOSTNAME="$HOSTNAME" CAURA_ADMIN_EMAIL="$ADMIN_EMAIL"
export CAURA_ADMIN_PASSWORD="$ADMIN_PASSWORD" CAURA_ADMIN_PASSWORD_FILE="$ADMIN_PASSWORD_FILE"
export CAURA_LICENSE="$LICENSE_PATH" CAURA_LICENSE_URL="$LICENSE_URL"

# Only operator inputs cross sudo; defaults are resolved by the final writer.
export AUTH_RATE_LIMIT_RPS AUTH_RATE_LIMIT_BURST

# ── Preflight ──────────────────────────────────────────────────────────────
log "Preflight checks"
command -v docker >/dev/null || die "Docker ≥ 24 required (not found on PATH)" 1

# CLI on PATH isn't enough — we need to actually reach dockerd. When the user
# isn't root and not in the docker group, re-exec via sudo rather than failing.
if ! docker info >/dev/null 2>&1; then
  # Detect stdin mode (e.g. `curl | bash`): $0 is the shell binary rather
  # than a readable script file. We can't `exec sudo -E bash "$0"` in that
  # case — that tries to execute the bash binary as a script. Tell the user
  # to prefix with sudo instead of attempting a broken re-exec.
  if [ ! -f "$0" ] || ! [ -r "$0" ]; then
    die "Cannot reach Docker daemon, and install.sh is running via stdin (curl|bash) — can't self-sudo. Re-run as: curl -sL https://onprem.caura.ai/install.sh | sudo bash" 1
  fi
  if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null; then
    warn "Cannot reach Docker daemon as $(whoami). Re-executing via sudo."
    # -E preserves the full env; argv is still passed so child re-parses
    # CLI flags too — belt + suspenders for the handoff.
    exec sudo -E bash "$0" "$@"
  fi
  die "Cannot reach Docker daemon. Either run as root, add yourself to the docker group (and re-login), or install sudo." 1
fi

# ── Resolve auth limits after privilege handoff ────────────────────────────
# Preserve saved numeric tuning on a rerun without sourcing deployment secrets.
# Explicit environment/config inputs win; only these two keys may be read.
_existing_auth_limit() {
  local _key="$1" _explicit="$2" _saved=""
  if [ -n "$_explicit" ]; then
    printf '%s' "$_explicit"
    return
  fi
  case "$_key" in
    AUTH_RATE_LIMIT_RPS|AUTH_RATE_LIMIT_BURST) ;;
    *) return 1 ;;
  esac
  if [ -f "$CAURA_HOME/.env" ]; then
    if [ ! -r "$CAURA_HOME/.env" ]; then
      echo "FATAL: cannot preserve auth limits from existing deployment .env; rerun with permission to read it." >&2
      return 1
    fi
    _saved="$(grep -E "^[[:space:]]*(export[[:space:]]+)?${_key}[[:space:]]*=" "$CAURA_HOME/.env" | tail -1 | cut -d= -f2- || true)"
    _saved="${_saved#"${_saved%%[![:space:]]*}"}"
    case "$_saved" in
      \"*) _saved="${_saved#\"}"; _saved="${_saved%%\"*}" ;;
      \'*) _saved="${_saved#\'}"; _saved="${_saved%%\'*}" ;;
      *) _saved="${_saved%%[[:space:]]#*}"; _saved="${_saved%"${_saved##*[![:space:]]}"}" ;;
    esac
    if [ -n "$_saved" ]; then
      log "Preserving $_key from the existing deployment configuration" >&2
    fi
  fi
  printf '%s' "$_saved"
}
AUTH_RATE_LIMIT_RPS="$(_existing_auth_limit AUTH_RATE_LIMIT_RPS "$AUTH_RATE_LIMIT_RPS")" || exit 1
AUTH_RATE_LIMIT_BURST="$(_existing_auth_limit AUTH_RATE_LIMIT_BURST "$AUTH_RATE_LIMIT_BURST")" || exit 1

# Caddy/HTTP proxy modes and pre-limiter reruns use a conservative shared budget.
_auth_default_rps=10
_auth_default_burst=20
if [ "$TLS_MODE" = "letsencrypt" ] || [ -z "$TLS_MODE" ] || [ -f "$CAURA_HOME/.env" ]; then
  _auth_default_rps=100
  _auth_default_burst=200
fi
AUTH_RATE_LIMIT_RPS="${AUTH_RATE_LIMIT_RPS:-$_auth_default_rps}"
AUTH_RATE_LIMIT_BURST="${AUTH_RATE_LIMIT_BURST:-$_auth_default_burst}"
validate_auth_limit() {
    case "$2" in
        [1-9]|[1-9][0-9]|[1-9][0-9][0-9]|[1-9][0-9][0-9][0-9]|[1-9][0-9][0-9][0-9][0-9]) ;;
        *)
            echo "FATAL: $1 must be an integer from 1 to 99999 (no leading zeros)." >&2
            exit 1
            ;;
    esac
}
validate_auth_limit AUTH_RATE_LIMIT_RPS "$AUTH_RATE_LIMIT_RPS"
validate_auth_limit AUTH_RATE_LIMIT_BURST "$AUTH_RATE_LIMIT_BURST"
export AUTH_RATE_LIMIT_RPS AUTH_RATE_LIMIT_BURST
# ── Auth limits resolved ───────────────────────────────────────────────────

docker compose version >/dev/null 2>&1 || die "docker compose v2 required" 1

# Version gate runs after the dockerd check so it always has a real answer.
DOCKER_MAJOR=$(docker version --format '{{.Server.Version}}' 2>/dev/null | cut -d. -f1 || echo 0)
[ "${DOCKER_MAJOR:-0}" -ge 24 ] || warn "Docker version < 24 detected (got '${DOCKER_MAJOR}') — proceed at your own risk"

# RAM + disk (best effort; skip on non-Linux)
if [ -r /proc/meminfo ]; then
  KB=$(awk '/MemTotal/{print $2}' /proc/meminfo)
  GB=$(( KB / 1024 / 1024 ))
  [ "$GB" -ge 7 ] || warn "Only ${GB}G RAM detected (8G recommended)"
fi
DISK_GB=$(df -BG "$PWD" | awk 'NR==2 {sub("G","",$4); print $4}')
[ "${DISK_GB:-0}" -ge 40 ] || warn "Only ${DISK_GB}G free (50G recommended)"

# ── Silent-mode input validation ────────────────────────────────────────────
if [ "$NON_INTERACTIVE" = "true" ]; then
  missing=""
  [ -z "$HOSTNAME" ]                           && missing="$missing hostname"
  [ -z "$LICENSE_PATH$LICENSE_URL" ]            && missing="$missing license"
  if [ "$SKIP_ADMIN" != "true" ]; then
    [ -z "$ADMIN_EMAIL" ] && missing="$missing admin_email"
    [ -z "$ADMIN_PASSWORD$ADMIN_PASSWORD_FILE" ] && missing="$missing admin_password"
  fi
  [ -z "$missing" ] || die "Non-interactive mode missing required fields:${missing}" 2
  if [ "$SKIP_ADMIN" != "true" ]; then
    ADMIN_PASSWORD_RESOLVED="$ADMIN_PASSWORD"
    if [ -z "$ADMIN_PASSWORD_RESOLVED" ] && [ -n "$ADMIN_PASSWORD_FILE" ]; then
      ADMIN_PASSWORD_RESOLVED=$(read_file "$ADMIN_PASSWORD_FILE" || true)
    fi
    validate_setup_password "$ADMIN_PASSWORD_RESOLVED"
  fi
fi

# ── Resolve / generate secrets ──────────────────────────────────────────────
HOSTNAME="${HOSTNAME:-caura.local}"

JWT_SECRET=$(read_file "$JWT_SECRET_FILE" || true)
[ -n "${JWT_SECRET:-}" ] || JWT_SECRET=$(random_hex 32)

POSTGRES_PASSWORD=$(read_file "$POSTGRES_PASSWORD_FILE" || true)
[ -n "${POSTGRES_PASSWORD:-}" ] || POSTGRES_PASSWORD=$(random_hex 16)

CORE_ADMIN_API_KEY=$(read_file "$CORE_ADMIN_API_KEY_FILE" || true)
[ -n "${CORE_ADMIN_API_KEY:-}" ] || CORE_ADMIN_API_KEY="mc_admin_$(random_hex 24)"

# Fernet key for core-api settings encryption. Required when
# ENVIRONMENT=production; no sensible default. Generate one if the
# caller didn't supply it.
if [ -z "${SETTINGS_ENCRYPTION_KEY:-}" ]; then
  if command -v python3 >/dev/null; then
    SETTINGS_ENCRYPTION_KEY=$(python3 -c 'from cryptography.fernet import Fernet; print(Fernet.generate_key().decode())' 2>/dev/null || true)
  fi
  # Fallback: 32 random bytes base64url (same shape as Fernet)
  [ -n "${SETTINGS_ENCRYPTION_KEY:-}" ] || SETTINGS_ENCRYPTION_KEY=$(head -c 32 /dev/urandom | base64 | tr '+/' '-_' | tr -d '=')
fi

# Perimeter secret for the gateway -> core-api/admin-api header-trust hop.
# Required in production from backend-2.28.0 (OSS caura#802) — core-api will
# not start without it; the gateway injects it as X-Gateway-Secret and core-api
# compares it. 64 hex chars; generate one if the caller did not supply it.
GATEWAY_SHARED_SECRET="${GATEWAY_SHARED_SECRET:-}"
[ -n "${GATEWAY_SHARED_SECRET:-}" ] || GATEWAY_SHARED_SECRET=$(random_hex 32)

# Storage-auth perimeter for the core-api -> core-storage-api hop. Required from
# backend-2.46.0 — core-api will not start without it; core-storage-api compares
# the same value. 64 hex chars; generate one if the caller did not supply it.
CORE_STORAGE_SHARED_SECRET="${CORE_STORAGE_SHARED_SECRET:-}"
[ -n "${CORE_STORAGE_SHARED_SECRET:-}" ] || CORE_STORAGE_SHARED_SECRET=$(random_hex 32)

# platform-auth-api's two TOTP secrets. Without both, no one can sign in with a
# password from the first release after v2.14.0.
#
# TOTP_STORAGE_TOKEN is auth's caller proof to platform-storage-api
# (X-TOTP-Storage-Token). Storage refuses its audited auth routes without it:
# sign-in, failed attempts, logout, password change and recovery, sign-up and
# TOTP. Both services need it, at least 32 characters.
#
# TOTP_ENCRYPTION_KEY wraps the TOTP seeds, and only auth reads it. Once the
# token is set, auth encrypts any plaintext seeds at startup and will not start
# without a valid key. It is base64 of 32 bytes WITH its "=" padding: auth
# rejects the 43-character unpadded form. Losing it locks out every user
# enrolled in 2FA, so it is kept with the rest of .env.
#
# Each is generated unless the operator supplied one. A supplied value that the
# services would refuse stops the install here, before any file is written.
_prepare_totp_secrets() {
  if [ -z "${TOTP_STORAGE_TOKEN:-}" ]; then
    TOTP_STORAGE_TOKEN=$(random_hex 32)
  elif [ "${#TOTP_STORAGE_TOKEN}" -lt 32 ]; then
    die "TOTP_STORAGE_TOKEN must be at least 32 characters; this one has ${#TOTP_STORAGE_TOKEN}. Unset it to have one generated." 2
  fi
  if [ -z "${TOTP_ENCRYPTION_KEY:-}" ]; then
    TOTP_ENCRYPTION_KEY=$(head -c 32 /dev/urandom | base64 | tr '+/' '-_' | tr -d '\n')
  elif ! [[ "$TOTP_ENCRYPTION_KEY" =~ ^[A-Za-z0-9_+/-]{43}=$ ]]; then
    die "TOTP_ENCRYPTION_KEY must be base64 of 32 bytes: 44 characters, the last one '='. Unset it to have one generated." 2
  fi
}
_prepare_totp_secrets

OPENAI_API_KEY=$(read_file "$OPENAI_API_KEY_FILE" || true)

# Auto-flip the default EMBEDDING_PROVIDER=local to "openai" when the
# customer provides an OpenAI key without an explicit --embedding-provider.
# Otherwise the slim core-api image boots with provider="local" but no
# sentence-transformers installed, so every write throws ImportError and
# semantic search returns zero hits. The fatter embedder image is only
# engaged when we're actually using local — see LOCAL_EMBEDDINGS below.
#
# The third test asks "did the operator pick a provider themselves?", and it now
# asks it of every source rather than of the environment alone.
# _EMBEDDING_PROVIDER_CHOSEN is the value as it stood immediately before the
# default was applied, so it is non-empty exactly when an env var, a
# --embedding-provider flag or an install.conf key supplied one.
#
# Testing the environment was too narrow in two directions. It read an explicit
# CAURA_EMBEDDING_PROVIDER=local as unset, which the dual-read fixed; it also
# ignored --embedding-provider and the config file entirely, so an operator who
# asked for local embeddings on the command line and happened to supply an
# OpenAI key had that choice overwritten and their key spent.
if [ -n "${OPENAI_API_KEY:-}" ] \
   && [ "${EMBEDDING_PROVIDER}" = "local" ] \
   && [ -z "$_EMBEDDING_PROVIDER_CHOSEN" ]; then
  EMBEDDING_PROVIDER="openai"
  log "OPENAI_API_KEY provided; setting EMBEDDING_PROVIDER=openai (override with --embedding-provider)."
fi

ADMIN_PASSWORD_RESOLVED="${ADMIN_PASSWORD_RESOLVED:-$ADMIN_PASSWORD}"
if [ -z "$ADMIN_PASSWORD_RESOLVED" ] && [ -n "$ADMIN_PASSWORD_FILE" ]; then
  ADMIN_PASSWORD_RESOLVED=$(read_file "$ADMIN_PASSWORD_FILE" || true)
fi

# ── Stage install root ─────────────────────────────────────────────────────
_check_admin_audit_transport "$CAURA_VERSION" "$OFFLINE"

mkdir -p "$CAURA_HOME"/{license,nginx,scripts,backups}

# License dir is writable by the container user so the first-run wizard's
# POST /api/setup/license can drop license.key into the mount. Install.sh
# runs as root (via the sudo re-exec), so the dir is root-owned by
# default; the platform-auth-api container runs as appuser (UID 1000).
# Without world-write the setup POST 500s with EACCES.
#
# Sticky bit (1777, like /tmp): the dir has to be world-writable for appuser
# to create license.key, but the sticky bit stops any *other* local user from
# unlinking a file they don't own. That closes an unlink+symlink race against
# the root-owned temp file install.sh stages here on a --license install — in
# a plain 0777 dir, directory write permission alone lets any user rm root's
# temp and plant a symlink before the write lands. appuser still fully manages
# the files it owns.
#
# License authenticity is protected by the RS256 signature in the file —
# world-write on the dir only lets the container *write* the file; anything
# placed there still has to verify against the public key baked into the
# image. Same rationale as the logs dir below.
chmod 1777 "$CAURA_HOME/license"

# Log sink directories — bind-mounted into each container at
# /var/log/memclaw/<service>/. The containers run as `appuser` (non-root,
# UID assigned by useradd — typically 1000 on Debian slim), so the host
# dir must be writable by them. 0777 keeps the install portable across
# whatever UID a future base-image rebuild settles on. The logs are
# customer-facing anyway (grepped from support bundles), not secrets.
for svc in platform-storage-api platform-auth-api platform-admin-api \
           platform-audit-api core-storage-api core-api gateway; do
  mkdir -p "$CAURA_HOME/logs/$svc"
  chmod 0777 "$CAURA_HOME/logs/$svc"
done

# Copy compose + scripts + docs from the bundle dir (wherever install.sh
# lives). Three modes:
#   1. An explicit bundle-directory override — use that.
#   2. install.sh is a real file adjacent to compose files (git clone path).
#   3. Stdin mode (curl|sudo bash) or standalone file with no adjacent
#      bundle — fetch the bundle tarball from onprem.caura.ai and extract.
SRC_DIR=""
# Resolved to one variable first, so the -n probe and the use below cannot
# disagree about which spelling won. An empty value here means "fall through to
# mode 2/3" rather than "refuse", so blank must read as absent: a blank
# CAURA_BUNDLE_DIR beside a real old-name value has to keep using the real one,
# not quietly send an air-gapped install off to fetch a tarball it has no
# network for.
BUNDLE_DIR="${MEMCLAW_BUNDLE_DIR:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
BUNDLE_DIR="${CAURA_BUNDLE_DIR:-$BUNDLE_DIR}"
if [ -n "$BUNDLE_DIR" ] && [ -f "$BUNDLE_DIR/docker-compose.yml" ]; then
  SRC_DIR="$BUNDLE_DIR"
elif [ -f "$0" ] && [ -r "$0" ]; then
  candidate=$(dirname "$(realpath "$0")")
  [ -f "$candidate/docker-compose.yml" ] && SRC_DIR="$candidate"
fi

if [ -z "$SRC_DIR" ]; then
  BUNDLE_URL="${MEMCLAW_BUNDLE_URL:-https://onprem.caura.ai/bundle.tar.gz}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
  BUNDLE_URL="${CAURA_BUNDLE_URL:-$BUNDLE_URL}"
  log "No adjacent bundle found; fetching $BUNDLE_URL"
  SRC_DIR=$(mktemp -d)
  curl -fsSL "$BUNDLE_URL" | tar -xz -C "$SRC_DIR" \
    || die "Failed to fetch/extract $BUNDLE_URL" 3
  # Allow the tarball to either include a top-level dir or not — normalize
  # by walking the first level of subdirectories and adopting the first one
  # that carries docker-compose.yml. The previous form (``[ -d "$SRC_DIR"/* ]``)
  # was an SC2144 trap: ``-d`` only inspects the first glob expansion, and
  # if the glob matched multiple files the test silently became undefined.
  if [ ! -f "$SRC_DIR/docker-compose.yml" ]; then
    for inner in "$SRC_DIR"/*/; do
      if [ -d "$inner" ] && [ -f "$inner/docker-compose.yml" ]; then
        SRC_DIR="${inner%/}"
        break
      fi
    done
  fi
  [ -f "$SRC_DIR/docker-compose.yml" ] || die "bundle missing docker-compose.yml after extract" 3
fi

# Validate the matching helper before copying bundle files or materializing a
# license. An older/partial bundle cannot provision the new setup capability.
for setup_helper in setup-token.sh setup_token.py; do
  if [ ! -f "$SRC_DIR/scripts/$setup_helper" ] || [ ! -r "$SRC_DIR/scripts/$setup_helper" ]; then
    die "Installer bundle is incomplete or mismatched: missing scripts/$setup_helper. Download a matching bundle." 3
  fi
done

for f in docker-compose.yml docker-compose.airgap.yml \
         docker-compose.embedder.yml docker-compose.embedder.airgap.yml \
         docker-compose.tls-letsencrypt.yml \
         .env.example install.conf.example; do
  [ -f "$SRC_DIR/$f" ] && cp -f "$SRC_DIR/$f" "$CAURA_HOME/"
done
for d in nginx scripts docs license; do
  [ -d "$SRC_DIR/$d" ] && cp -Rf "$SRC_DIR/$d" "$CAURA_HOME/"
done

# ── Materialize TLS certs ──────────────────────────────────────────────────
# Three paths land cert.pem + key.pem in the install root's tls/ directory, which is
# bind-mounted into the gateway container at /etc/nginx/tls/. The nginx
# entrypoint detects them and renders the TLS template instead of HTTP.
mkdir -p "$CAURA_HOME/tls"
chmod 0755 "$CAURA_HOME/tls"

case "$TLS_MODE" in
  byo)
    [ -n "$TLS_CERT_FILE" ] && [ -n "$TLS_KEY_FILE" ] \
      || die "--tls-cert requires --tls-key (and vice versa)" 2
    [ -f "$TLS_CERT_FILE" ] || die "--tls-cert: file not found: $TLS_CERT_FILE" 2
    [ -f "$TLS_KEY_FILE" ]  || die "--tls-key: file not found: $TLS_KEY_FILE" 2
    cp -f "$TLS_CERT_FILE" "$CAURA_HOME/tls/cert.pem"
    cp -f "$TLS_KEY_FILE"  "$CAURA_HOME/tls/key.pem"
    chmod 0644 "$CAURA_HOME/tls/cert.pem"
    chmod 0600 "$CAURA_HOME/tls/key.pem"
    log "TLS: bring-your-own cert installed."
    ;;
  letsencrypt)
    [ -n "$TLS_DOMAIN" ] || die "--tls-letsencrypt requires --tls-domain (publicly-resolvable FQDN)" 2
    [ -n "$TLS_EMAIL" ]  || die "--tls-letsencrypt requires --tls-email (used by the CA for renewal/expiry notices)" 2
    case "$TLS_DOMAIN" in
      localhost|127.*|10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[0-1].*|*.local|*.internal)
        die "Let's Encrypt requires a publicly-resolvable domain — '$TLS_DOMAIN' is private. Use --tls-self-signed for private networks." 2
        ;;
    esac
    log "TLS: Let's Encrypt via Caddy sidecar (domain=$TLS_DOMAIN, email=$TLS_EMAIL)"
    mkdir -p "$CAURA_HOME/caddy"
    # Caddyfile — Caddy autodetects the domain at the top of the block,
    # provisions a cert via ACME HTTP-01, renews automatically. The
    # `tls` line gives ACME the contact email. reverse_proxy points at
    # the gateway service inside the docker network (which now listens
    # only on 80 internally — host port mapping is dropped by the
    # tls-letsencrypt overlay).
    cat > "$CAURA_HOME/caddy/Caddyfile" <<EOF
{
    email $TLS_EMAIL
    # Comment out for production — uncomment to test against the LE
    # staging endpoint (no rate limit; certs are not browser-trusted).
    # acme_ca https://acme-staging-v02.api.letsencrypt.org/directory
}

$TLS_DOMAIN {
    encode zstd gzip
    reverse_proxy gateway:80 {
        header_up Host {host}
        header_up X-Real-IP {remote}
        header_up X-Forwarded-For {remote}
        header_up X-Forwarded-Proto {scheme}
    }
}
EOF
    chmod 0644 "$CAURA_HOME/caddy/Caddyfile"
    # Make sure no stale cert remains in the install root's tls/ directory — it would confuse the
    # gateway entrypoint into serving its own TLS instead of plain HTTP.
    rm -f "$CAURA_HOME/tls/cert.pem" "$CAURA_HOME/tls/key.pem"
    ;;
  self-signed)
    if [ ! -f "$CAURA_HOME/tls/cert.pem" ] || [ ! -f "$CAURA_HOME/tls/key.pem" ]; then
      command -v openssl >/dev/null || die "--tls-self-signed requires openssl on the host" 1
      cn="${TLS_DOMAIN:-${HOSTNAME:-caura.local}}"
      log "TLS: generating self-signed cert for CN=$cn (10 years, RSA-2048)"
      # SAN list covers the hostname plus localhost + the bind IP so
      # local probes / k8s liveness checks don't trip cert mismatches.
      _san="DNS:$cn,DNS:localhost,IP:127.0.0.1"
      openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
        -subj "/CN=$cn/O=Caura On-Prem" \
        -addext "subjectAltName=$_san" \
        -keyout "$CAURA_HOME/tls/key.pem" \
        -out    "$CAURA_HOME/tls/cert.pem" \
        2>/dev/null \
        || die "openssl failed to generate self-signed cert" 1
      chmod 0644 "$CAURA_HOME/tls/cert.pem"
      chmod 0600 "$CAURA_HOME/tls/key.pem"
    else
      log "TLS: reusing existing self-signed cert at $CAURA_HOME/tls/"
    fi
    ;;
  "")
    : # HTTP-only; checked below
    ;;
  *)
    die "Unknown --tls-mode: $TLS_MODE (valid: self-signed, byo)" 2
    ;;
esac

# If the customer explicitly opted into HTTP (--no-tls / --insecure-http
# / --acknowledge-insecure), warn about the implications but proceed —
# they've made an informed choice. The default path is TLS, so reaching
# this branch always means a deliberate opt-out.
if [ -z "$TLS_MODE" ]; then
  if [ "$ACK_INSECURE" != "true" ]; then
    # Should be impossible (--no-tls is the only way to clear TLS_MODE),
    # but defensive: treat as a misconfiguration rather than silently
    # downgrading the customer's stack.
    die "TLS disabled but --acknowledge-insecure not set. Re-run install.sh without flags to use the self-signed default, or pass --no-tls to opt out explicitly." 1
  fi
  warn "TLS disabled (--no-tls). API keys will traverse plaintext on $BIND_ADDRESS:${HTTP_PORT:-80}."
  warn "Suitable only for: behind your own TLS terminator, fully isolated"
  warn "private networks, or local development. Production deployments"
  warn "should use --tls-self-signed (default) or --tls-cert/--tls-key."
fi

# ── Materialize license ─────────────────────────────────────────────────────
# license/ is world-writable so the first-run wizard's POST /setup/license can
# drop a key as appuser — which also lets an untrusted local user plant, or
# race in, a symlink at license/license.key. Since this installer runs as root,
# a naive cp/curl/chmod could be redirected through such a link to clobber or
# expose an arbitrary file. So when we materialize a key we stage it into a
# root-owned temp file, set its mode there, then rename it into place:
# rename(2) replaces the directory entry without following a destination
# symlink, and the temp can't be unlink+swapped from under us because the dir
# carries the sticky bit (1777, set at creation) — so only root can remove the
# root-owned temp. No check-then-use window for either step. platform-auth-api
# reads license.key as appuser (UID 1000), hence 0644; the RS256 signature, not
# file perms, is the authenticity boundary (as with the 0644 cert.pem).
#
# We deliberately do NOT chmod an already-present license.key: every writer
# leaves it readable already (this path stages 0644 as root; the wizard's
# POST /setup/license writes it appuser-owned), so there's nothing to repair —
# and chmod-ing an existing name in this world-writable dir would reintroduce a
# symlink TOCTOU for no benefit. A legacy key with bad perms is fixed by
# re-running with --license (or --license-url), which re-materializes safely.
if [ -n "$LICENSE_PATH" ] || [ -n "$LICENSE_URL" ]; then
  license_tmp=$(mktemp "$CAURA_HOME/license/.license.XXXXXX") \
    || die "Could not create a temp file in license/" 4
  # The trap removes the staged temp on every exit path — a die (which calls
  # exit), normal completion, or a signal — so the guards below just die.
  # Cleared after the rename so a later unrelated exit won't rm the installed key.
  trap 'rm -f "$license_tmp"' EXIT INT TERM HUP
  if [ -n "$LICENSE_PATH" ]; then
    [ -f "$LICENSE_PATH" ] || die "License file not found: $LICENSE_PATH" 4
    cp -f "$LICENSE_PATH" "$license_tmp" \
      || die "Could not read license file: $LICENSE_PATH" 4
  else
    log "Fetching license from $LICENSE_URL"
    curl -fsSL "$LICENSE_URL" -o "$license_tmp" \
      || die "Could not fetch license from $LICENSE_URL" 4
  fi
  chmod 0644 "$license_tmp" \
    || die "Could not set permissions on staged license" 4
  mv -f "$license_tmp" "$CAURA_HOME/license/license.key" \
    || die "Could not install license/license.key" 4
  trap - EXIT INT TERM HUP
fi

# Advisory only — chmod on an existing name here is TOCTOU (chmod follows symlinks).
# Warn so operators can diagnose EACCES in platform-auth-api without guessing.
if [ -f "$CAURA_HOME/license/license.key" ]; then
  key_mode=$(stat -c '%a' "$CAURA_HOME/license/license.key" 2>/dev/null || true)
  case "$key_mode" in
    *4|*5|*6|*7) ;;
    *) warn "license/license.key exists but is not world-readable (mode $key_mode)." \
            "platform-auth-api (appuser/UID 1000) may fail with EACCES." \
            "Re-run install.sh with --license <path> to re-materialize it safely." ;;
  esac
fi

# ── Write .env ──────────────────────────────────────────────────────────────
# The token stays outside the writable license volume, private to the host
# operator. Reuse it on a rerun instead of changing a pending setup's proof.
# shellcheck source=scripts/setup-token.sh
source "$CAURA_HOME/scripts/setup-token.sh"
stage_setup_token_file "$CAURA_HOME/setup-token"
# Resolved here rather than in the heredoc below, which is the one place the
# two-line idiom used everywhere else cannot go: every line inside that heredoc
# is written verbatim into the customer's .env, so a second read — or the
# exemption comment marking one — would land in their file as text. The keys the
# heredoc writes are unchanged; only the value this one resolves is.
MEMCLAW_OPS_VERSION="${CAURA_OPS_VERSION:-${MEMCLAW_OPS_VERSION:-}}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
cat > "$CAURA_HOME/.env" <<EOF
# Rendered by install.sh $(date -u +%Y-%m-%dT%H:%M:%SZ). Do not edit while
# the stack is running — rerun ./install.sh --version ${CAURA_VERSION} to regenerate.
MEMCLAW_VERSION=${MEMCLAW_VERSION}
# Image tag for the core-operations scheduler sidecar. Normally tracks the core
# version; a separate knob so the sidecar can roll out on a release the core
# stack hasn't moved to yet (phased on-prem parity).
MEMCLAW_OPS_VERSION=${MEMCLAW_OPS_VERSION:-${MEMCLAW_VERSION}}
PUBLIC_HOSTNAME=${HOSTNAME}
AUTH_RATE_LIMIT_RPS=${AUTH_RATE_LIMIT_RPS}
AUTH_RATE_LIMIT_BURST=${AUTH_RATE_LIMIT_BURST}
JWT_SECRET=${JWT_SECRET}
POSTGRES_PASSWORD=${POSTGRES_PASSWORD}
CORE_ADMIN_API_KEY=${CORE_ADMIN_API_KEY}
# Database target. Blank host = bundled postgres service (default).
# Set POSTGRES_HOST to use an external instance (must have pgvector +
# a CREATE-capable user; see docs/database.md).
POSTGRES_HOST=${POSTGRES_HOST}
POSTGRES_PORT=${POSTGRES_PORT}
POSTGRES_USER=${POSTGRES_USER}
POSTGRES_DB=${POSTGRES_DB}
POSTGRES_REQUIRE_SSL=${POSTGRES_REQUIRE_SSL}
SETTINGS_ENCRYPTION_KEY=${SETTINGS_ENCRYPTION_KEY}
GATEWAY_SHARED_SECRET=${GATEWAY_SHARED_SECRET}
CORE_STORAGE_SHARED_SECRET=${CORE_STORAGE_SHARED_SECRET}
TOTP_STORAGE_TOKEN=${TOTP_STORAGE_TOKEN}
TOTP_ENCRYPTION_KEY=${TOTP_ENCRYPTION_KEY}
EMBEDDING_PROVIDER=${EMBEDDING_PROVIDER}
OPENAI_API_KEY=${OPENAI_API_KEY}
EMAIL_PROVIDER=${EMAIL_PROVIDER}
# Gateway bind / ports — consumed by docker-compose.yml.
# BIND_ADDRESS=0.0.0.0 = listen on all interfaces (default).
# BIND_ADDRESS=127.0.0.1 = loopback only (use when fronted by another proxy).
BIND_ADDRESS=${BIND_ADDRESS}
HTTP_PORT=80
HTTPS_PORT=443
# TLS mode signal — read by upgrade.sh and cauractl to know whether
# to re-apply overlays on docker compose up -d. Possible values:
# self-signed, byo, letsencrypt, "" (HTTP-only).
MEMCLAW_TLS_MODE=${TLS_MODE}
MEMCLAW_TLS_DOMAIN=${TLS_DOMAIN}
MEMCLAW_TLS_EMAIL=${TLS_EMAIL}
EOF

# Capture install state for later reruns / cauractl upgrade
cat > "$CAURA_HOME/install.state.json" <<EOF
{
  "version": "${CAURA_VERSION}",
  "hostname": "${HOSTNAME}",
  "installed_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "offline": ${OFFLINE},
  "jwt_secret_generated": $([ -z "$JWT_SECRET_FILE" ] && echo true || echo false),
  "postgres_password_generated": $([ -z "$POSTGRES_PASSWORD_FILE" ] && echo true || echo false)
}
EOF

# ── Pull + bring up the stack ──────────────────────────────────────────────
# Decide whether to engage local embeddings. Auto-opt-in when the customer
# has neither an LLM key nor a PLATFORM_EMBEDDING_* override — otherwise
# the slim core-api image 503s on every recall.
LOCAL_EMBEDDINGS="${MEMCLAW_LOCAL_EMBEDDINGS:-}"  # legacy-name-ok: dual-read of the old spelling, which rule 3 keeps working
LOCAL_EMBEDDINGS="${CAURA_LOCAL_EMBEDDINGS:-$LOCAL_EMBEDDINGS}"
if [ -z "$LOCAL_EMBEDDINGS" ]; then
  if [ -z "${OPENAI_API_KEY:-}" ] && [ -z "${PLATFORM_EMBEDDING_API_KEY:-}" ] \
      && [ -z "${ANTHROPIC_API_KEY:-}" ] && [ "${EMBEDDING_PROVIDER}" = "local" ]; then
    LOCAL_EMBEDDINGS="true"
    log "No LLM API key detected — enabling local embeddings (sentence-transformers + BGE)."
  else
    LOCAL_EMBEDDINGS="false"
  fi
fi

cd "$CAURA_HOME"
COMPOSE_FILES=(-f docker-compose.yml)

# Let's Encrypt overlay: must come BEFORE airgap/embedder overlays so its
# `gateway: ports: []` empty-list override wins over the base file's port
# mapping (compose merges by index — last-wins for the ports list).
if [ "$TLS_MODE" = "letsencrypt" ]; then
  [ -f docker-compose.tls-letsencrypt.yml ] || die "letsencrypt: docker-compose.tls-letsencrypt.yml missing in bundle" 3
  COMPOSE_FILES+=(-f docker-compose.tls-letsencrypt.yml)
fi

if [ "$OFFLINE" = "true" ]; then
  [ -f docker-compose.airgap.yml ] || die "docker-compose.airgap.yml missing — load the tarball first" 3
  COMPOSE_FILES+=(-f docker-compose.airgap.yml)
  # Verify the airgap tarball was loaded — the override swaps service images
  # to the offline image namespace, but upstream bases (postgres, redis)
  # stay on their Docker Hub names and must be loaded locally too, as must
  # the gateway's base.
  check_offline_images
  if [ "$LOCAL_EMBEDDINGS" = "true" ]; then
    [ -f docker-compose.embedder.airgap.yml ] || die "--offline + local embeddings: docker-compose.embedder.airgap.yml missing" 3
    COMPOSE_FILES+=(-f docker-compose.embedder.airgap.yml)
    docker image inspect "memclaw-onprem/core-api-embedder:${MEMCLAW_VERSION}" >/dev/null 2>&1 \
      || die "--offline + local embeddings: memclaw-onprem/core-api-embedder:${MEMCLAW_VERSION} not loaded. Re-run airgap-load.sh with a tarball that includes the embedder variant." 3
  fi
else
  if [ "$LOCAL_EMBEDDINGS" = "true" ]; then
    [ -f docker-compose.embedder.yml ] || die "local embeddings: docker-compose.embedder.yml missing" 3
    COMPOSE_FILES+=(-f docker-compose.embedder.yml)
  fi
  log "Pulling images (ghcr.io/caura-ai/caura-onprem-*:${CAURA_VERSION})"
  # --ignore-buildable skips services with a `build:` section (gateway is
  # built locally from ./nginx/). Available in compose v2.22+ — ships with
  # Docker 24+ which we already require. Fall back without the flag on
  # older installs, tolerating the gateway pull 404.
  if docker compose "${COMPOSE_FILES[@]}" pull --ignore-buildable 2>/dev/null; then
    :
  else
    warn "compose pull --ignore-buildable unsupported or errored; retrying with plain pull (gateway fetch failure expected, will build locally)"
    docker compose "${COMPOSE_FILES[@]}" pull || true
  fi
fi

# Inspect again after compose pull, including mutable tags, without repulling.
_check_admin_audit_transport "$CAURA_VERSION" "$OFFLINE" false

# Force-rebuild the gateway from the (possibly-updated) bundled
# nginx/Dockerfile. `docker compose up -d` alone would reuse a cached
# memclaw-onprem/gateway:latest from a previous install, so a customer
# running an install.sh that carries a newer nginx.conf.template would
# silently keep the old gateway. `build --no-cache gateway` is the
# cheap guarantee — ~15-30s on this small image, and bulletproofs
# every on-prem update.
log "Rebuilding gateway image from bundled nginx config"
docker compose "${COMPOSE_FILES[@]}" build --no-cache gateway \
  || die "gateway build failed" 3

# The selected auth image supplies its actual appuser UID/GID. A short-lived,
# network-disabled helper owns only the separate proof file, never .env.
_setup_image=$(resolve_setup_auth_image "${COMPOSE_FILES[@]}") \
  || die "Cannot resolve the auth image for host proof. No service was restarted." 2
SETUP_TOKEN=$(prepare_setup_token_for_auth "$CAURA_HOME/setup-token" "$_setup_image" --print) \
  || die "Cannot prepare host proof for the selected auth image." 2

log "Starting the stack"
docker compose "${COMPOSE_FILES[@]}" up -d || die "docker compose up failed" 3

# ── Wait for /setup/status to come up ──────────────────────────────────────
URL="https://${HOSTNAME}"
# Fall back to http when no TLS cert is mounted yet
if ! curl -sk --connect-timeout 2 "$URL/healthz" >/dev/null 2>&1; then
  URL="http://localhost"
fi

log "Waiting for services (this can take ≤5 min on a cold start)"
# ``-f`` is required — without it a 502 from the still-booting
# platform-auth-api breaks the loop early and the next request races in.
# ``--connect-timeout``/``--max-time`` cap each poll so a server that
# accepts the TCP connection but then stalls on the response (the exact
# 2026-05-26 failure mode) can't block a single poll forever. The loop
# is bounded by a 300s WALL-CLOCK deadline, not a fixed attempt count,
# so slow individual polls can't push total wait past the budget —
# anything beyond 5 min is a real failure, not a slow boot. The previous
# 180s ceiling was hit on a GitHub Actions runner (cold image pull +
# alembic migration + first-boot JWT secret generation stacked up).
SETUP_READY="false"
setup_deadline=$(( $(date +%s) + 300 ))
while [ "$(date +%s)" -lt "$setup_deadline" ]; do
  if curl -sfk --connect-timeout 3 --max-time 5 "$URL/api/setup/status" >/dev/null 2>&1; then
    SETUP_READY="true"
    break
  fi
  # Clamp the trailing sleep to the time actually left: the loop
  # condition is only checked at the top, so an iteration starting just
  # under the deadline could otherwise run curl (≤5s) + sleep 3 and
  # overshoot the 300s budget by up to 8s.
  remaining=$(( setup_deadline - $(date +%s) ))
  [ "$remaining" -gt 0 ] || break
  sleep "$(( remaining < 3 ? remaining : 3 ))"
done
if [ "$SETUP_READY" != "true" ]; then
  # The wait loop only ever sees pass/fail via ``-f``; on timeout we
  # don't know WHY (routing 404 vs gateway 502 vs TLS redirect vs a
  # 5xx from the handler). The 2026-05-26 nightly proved this is not a
  # slow-boot problem — every container was "Up 5 min" yet /setup/status
  # never returned 200. Dump enough to diagnose from the captured
  # install stdout next time instead of guessing: the exact HTTP status
  # of one more probe, plus the two services in the request path.
  warn "/setup/status never returned 200 within 5 min — capturing diagnostics"
  # ``--connect-timeout``/``--max-time`` matter MORE here than in the
  # poll loop: this runs in the known-bad state, so an unbounded probe
  # against a server that accepts TCP but stalls would hang the whole
  # installer in the error path. Cap it hard. ``2>/dev/null`` (not
  # ``2>&1``) keeps curl's own error text out of ${probe} — on a
  # timeout that text is newline-appended and the second line would
  # print without warn's ``!! `` prefix. http_code=000 already signals
  # the failure; the curl error still reaches the terminal's stderr.
  probe=$(curl -sk --connect-timeout 5 --max-time 10 -o /dev/null \
    -w 'http_code=%{http_code} effective_url=%{url_effective} redirect_url=%{redirect_url}' \
    "$URL/api/setup/status" 2>/dev/null || true)
  warn "  last probe via ${URL}: ${probe}"
  if docker compose version >/dev/null 2>&1; then
    warn "  --- docker compose logs (gateway, platform-auth-api, last 60 lines) ---"
    # ``>&2`` keeps the log dump on the same stream as the warn lines
    # above — so a plain ``./install.sh > log`` (no 2>&1) still captures
    # the whole diagnostic block together, not just the indented logs.
    docker compose "${COMPOSE_FILES[@]}" logs --tail=60 --no-color \
      gateway platform-auth-api 2>&1 | sed 's/^/  /' >&2 || true
  fi
  die "/setup/status never returned 200 within 5 min — see diagnostics above" 5
fi

# ── Silent-mode: complete /setup/admin ──────────────────────────────────────
if [ "$SKIP_ADMIN" != "true" ] && [ "$NON_INTERACTIVE" = "true" ]; then
  [ -n "$ADMIN_PASSWORD_RESOLVED" ] || die "admin password not resolved" 2
  ORG_NAME="${HOSTNAME%%.*}"
  # The installed license is readable by local users. This proof assumes a
  # host with trusted local accounts; complete first-admin setup promptly.
  license_proof=$(read_file "$CAURA_HOME/license/license.key") \
    || die "Could not read installed license for setup" 4
  [ -n "$license_proof" ] || die "Installed license is empty" 4
  log "Creating initial admin ${ADMIN_EMAIL}"
  # Stream the proof and password through stdin, not curl's process arguments.
  resp=$(setup_admin_payload \
    "$ADMIN_EMAIL" "$ADMIN_PASSWORD_RESOLVED" "$ORG_NAME" "$license_proof" "$SETUP_TOKEN" \
    | curl -sSk -X POST "$URL/api/setup/admin" \
    -H "Content-Type: application/json" \
    --data-binary @- -w '\n%{http_code}') \
    || die "/setup/admin failed — check logs: docker compose logs platform-auth-api" 5
  unset license_proof
  http_status="${resp##*$'\n'}"
  resp="${resp%$'\n'*}"
  if [[ ! "$http_status" =~ ^2[0-9][0-9]$ ]]; then
    detail=$(printf '%s' "$resp" | setup_admin_error_detail)
    [ -z "$detail" ] || warn "$detail"
    die "/setup/admin rejected the request (HTTP ${http_status})" 5
  fi
  API_KEY=$(echo "$resp" | sed -n 's/.*"api_key":"\([^"]*\)".*/\1/p')
  # Machine-readable result for Ansible
  cat > "$CAURA_HOME/install-result.json" <<EOF
{"url": "${URL}", "admin_email": "${ADMIN_EMAIL}", "api_key": "${API_KEY}"}
EOF
  printf '\n\033[32m=== Caura Install Complete ===\033[0m\n'
  printf 'url:     %s\n' "$URL"
  printf 'admin:   %s\n' "$ADMIN_EMAIL"
  printf 'api_key: %s  (printed once — store it)\n' "$API_KEY"
else
  printf '\n\033[32m=== Caura is running ===\033[0m\n'
  printf 'Visit %s/setup to upload your license and create the first admin.\n' "$URL"
  printf 'The host setup token is in %s/setup-token (operator access only).\n' "$CAURA_HOME"
fi
