"""upgrade.sh --offline: upgrading a host that has no internet access.

upgrade.sh could not run offline. It downloaded the bundle, pulled from the
registry, and never chose the air-gap overlay that install.sh --offline had.
So the documented air-gap upgrade was a hand-run subset of it, and that subset
kept the old compose files and the old .env. A host installed from a bundle
older than 2026-09-03 has CORE_STORAGE_SHARED_SECRET in neither, and the
core-api in v2.13.0 (OSS backend-v3.24.1) refuses to start without it.

These run the real upgrade.sh end to end. ``docker`` is a stand-in that passes
``compose config`` through to the real docker compose, so the image check reads
what compose renders, and that records every other call. ``curl`` is a stand-in
too, so a download offline is caught rather than attempted.
"""

from __future__ import annotations

import base64
import fnmatch
import os
import re
import shutil
import subprocess
import sys
import tarfile
from collections.abc import Callable
from pathlib import Path
from typing import Any

import pytest

pytestmark = [pytest.mark.unit]

REPO_ROOT = Path(__file__).resolve().parents[1]

FROM, TO = "v2.13.0", "v2.14.0"
# The namespace docker-compose.airgap.yml names the loaded images under.
OLD_NS = "memclaw-onprem"  # legacy-name-ok: the namespace the air-gap overlay resolves, which these tests check against
SERVICES = [
    "platform-storage",
    "platform-auth",
    "platform-admin",
    "platform-audit",
    "core-storage",
    "core-api",
    "app",
    "core-operations",
]
UPSTREAM = ["pgvector/pgvector:pg16", "redis:7-alpine"]
GATEWAY_BASE = "nginx:1.31-alpine"
# Marks the install's own compose file, so a refresh or a restore shows.
AUGUST = "# from the August bundle"
# A Dockerfile from before the gateway build worked offline, and the base it names.
# A recorded rollback restores that Dockerfile, and then needs that base, not
# GATEWAY_BASE.
OLD_GATEWAY_BASE = "nginx:1.27-alpine"
OLD_DOCKERFILE = f"FROM {OLD_GATEWAY_BASE}\nRUN apk add --no-cache gettext\n"

_FAKE_DOCKER = r"""#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE/calls"
case "$1" in
  info) [ "${FAKE_DOCKER_UNREACHABLE:-no}" != yes ]; exit ;;
  run)
    [ "${FAKE_SETUP_FAIL:-no}" != yes ] || exit 2
    exec python -c 'import os,runpy,sys; from pathlib import Path; ns=runpy.run_path(os.environ["CAURA_HOME"]+"/scripts/setup_token.py"); proof=ns["prepare_token"](Path(os.environ["CAURA_HOME"])/"setup-token",os.getuid(),os.getgid()); sys.stdout.write(proof if "--print" in sys.argv else "")' "$@"
    ;;
  image)
    if [ "${3:-}" = --format ]; then
      case "$*" in *ai.caura.setup-proof*) echo file-v1; exit 0 ;; esac
      if [ "${FAKE_AUDIT_CHANGE:-no}" = yes ] && [ "$(grep -cF 'image inspect --format' "$FAKE/calls")" -gt 1 ]; then
        exit 0
      fi
      [ "${FAKE_AUDIT_CAPABILITY:-yes}" = yes ] && echo storage-http-inprocess-v1
      exit 0
    fi
    [ "$2" = inspect ] && grep -qxF "$3" "$FAKE/loaded"; exit ;;
  pull) [ "${FAKE_PULL:-}" = ok ]; exit ;;
  compose) ;;
  *) exit 0 ;;
esac
args=("$@")
shift
while [ "${1:-}" = -f ]; do shift 2; done
case "${1:-}" in
  config) exec "$REAL_DOCKER" "${args[@]}" ;;
  exec)
    case "$*" in
      *pg_restore*) cat >"$FAKE/restored"; [ "${FAKE_RESTORE_FAIL:-no}" != yes ] || exit 1 ;;
      *pg_isready*) [ "${FAKE_PG_DOWN:-no}" != yes ] || exit 2 ;;
      *psql*)
        sql=$(cat)
        case "$sql" in
          *alembic_version*)
            # The first read is the snapshot's; later ones see the migration.
            printf x >>"$FAKE/marks"
            if [ "$(wc -c <"$FAKE/marks")" -gt 1 ] && [ "${FAKE_SCHEMA_MOVED:-yes}" = yes ]; then
              echo 'public.alembic_version|082'
            else
              echo 'public.alembic_version|061'
            fi ;;
          *RENAME*) printf '%s' "$sql" >"$FAKE/renamed"; [ "${FAKE_RENAME_FAIL:-no}" != yes ] || exit 3 ;;
        esac ;;
      *) printf 'dump' ;;
    esac ;;
  stop) [ "${FAKE_STOP_FAIL:-no}" != yes ] || exit 1 ;;
  up)
    # FAKE_UP_FAIL fails the upgrade's own `up -d`, not the rollback's.
    case "$*" in
      *postgres*) ;;
      *) [ "${FAKE_UP_FAIL:-no}" != yes ] || [ "$(grep -c ' up -d$' "$FAKE/calls")" -gt 1 ] || exit 1 ;;
    esac ;;
  pull) [ "${FAKE_PULL:-}" = ok ] || exit 1 ;;
  ps) printf '{"State":"running","Health":"%s"}\n' "${FAKE_HEALTH:-healthy}" ;;
esac
exit 0
"""

_FAKE_CURL = r"""#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE/curl"
case "$*" in *bundle.tar.gz*) [ -n "${FAKE_BUNDLE:-}" ] && exec cat "$FAKE_BUNDLE" ;; esac
exit 6
"""

_FAKES = {
    "docker": _FAKE_DOCKER,
    "curl": _FAKE_CURL,
    "sudo": '#!/bin/sh\nprintf "%s\\n" "$*" >> "$FAKE/sudo-calls"\nexit 42\n',
    # GNU df's -BG output, which upgrade.sh's disk check parses.
    "df": "#!/bin/sh\nprintf 'Filesystem 1G-blocks Used Available Use%% Mounted\\n"
    "/dev/x 200G 10G 100G 5%% /\\n'\n",
    "sleep": "#!/bin/sh\nexit 0\n",

}


def _release(version: str, *, embedder: bool = False) -> list[str]:
    """The images a release tarball loads for ``version``, under the overlay's names."""
    names = [
        "core-api-embedder" if embedder and n == "core-api" else n for n in SERVICES
    ]
    return [f"{OLD_NS}/{n}:{version}" for n in names]


def _bundle(path: Path, *, without: str = "") -> Path:
    """An installer bundle made from this checkout, laid out as the channel's.

    Its members are named ``./docker-compose.yml`` and so on, as in the
    published bundle.tar.gz.
    """
    files = [
        *sorted(REPO_ROOT.glob("docker-compose*.yml")),
        *sorted(p for p in (REPO_ROOT / "nginx").rglob("*") if p.is_file()),
        REPO_ROOT / "airgap-load.sh",
        REPO_ROOT / ".env.example",
        REPO_ROOT / "scripts/setup-token.sh",
        REPO_ROOT / "scripts/setup_token.py",
    ]
    with tarfile.open(path, "w:gz") as tar:
        for f in files:
            name = str(f.relative_to(REPO_ROOT))
            if name != without:
                tar.add(f, arcname=f"./{name}")
    return path


Run = Callable[..., tuple[subprocess.CompletedProcess[str], dict[str, Any]]]


@pytest.fixture
def upgrade(tmp_path: Path, compose_services, compose_required_env) -> Run:
    """Run upgrade.sh on a host installed offline from an August bundle.

    Its compose files are this checkout's, marked so a refresh shows. Its .env
    has neither shared secret, and its nginx/Dockerfile still installs gettext.
    With ``network``, the download serves the bundle and pulls succeed.
    """
    del compose_services  # requested only to skip when there is no compose
    real_docker = shutil.which("docker")
    assert real_docker
    home = tmp_path / "home"
    (home / "nginx").mkdir(parents=True)
    for f in REPO_ROOT.glob("docker-compose*.yml"):
        shutil.copy(f, home / f.name)
    with (home / "docker-compose.yml").open("a", encoding="utf-8") as fh:
        fh.write(f"{AUGUST}\n")
    (home / "nginx/Dockerfile").write_text(OLD_DOCKERFILE, encoding="utf-8")
    env_lines = {
        k: v
        for k, v in compose_required_env.items()
        if k
        not in (
            "GATEWAY_SHARED_SECRET",
            "CORE_STORAGE_SHARED_SECRET",
            "TOTP_STORAGE_TOKEN",
            "TOTP_ENCRYPTION_KEY",
        )
    }
    env_lines["CAURA_VERSION"] = FROM

    fake = tmp_path / "fake"
    (fake / "bin").mkdir(parents=True)
    for name, body in _FAKES.items():
        (fake / "bin" / name).write_text(body, encoding="utf-8")
        (fake / "bin" / name).chmod(0o755)
    bundle = _bundle(tmp_path / "bundle.tar.gz")

    def run(
        *args: str,
        loaded: list[str] | None = None,
        offline_install: bool = True,
        extra_env: dict[str, str] | None = None,
        network: bool = False,
        healthy: bool = True,
        audit_capability: bool = True,
        changed_capability: bool = False,
        existing_auth_limiter: bool = False,
        via: str = "file",
        setup_prepare_failure: bool = False,
        unreadable_env: bool = False,
        docker_unreachable: bool = False,
        symlink_env: bool = False,
        stop_failure: bool = False,
        restore_failure: bool = False,
        rename_failure: bool = False,
        postgres_down: bool = False,
        schema_moved: bool = True,
        up_failure: bool = False,
    ) -> tuple[subprocess.CompletedProcess[str], dict[str, Any]]:
        if existing_auth_limiter:
            # Pre-refresh snapshot must recognize a limiter already in use.
            shutil.copy(REPO_ROOT / "nginx/memclaw.conf.template", home / "nginx/memclaw.conf.template")  # legacy-name-ok: shipped filename
        lines = {**env_lines, **(extra_env or {})}
        (home / ".env").write_text(
            "".join(f"{k}={v}\n" for k, v in lines.items()), encoding="utf-8"
        )
        if unreadable_env:
            (home / ".env").chmod(0)
        if symlink_env:
            (home / ".env").rename(home / "operator.env")
            (home / ".env").symlink_to(home / "operator.env")
        (home / "install.state.json").write_text(
            f'{{\n  "version": "{FROM}",\n  "offline": {str(offline_install).lower()}\n}}\n',
            encoding="utf-8",
        )
        (fake / "loaded").write_text(
            "".join(f"{i}\n" for i in (loaded or [])), encoding="utf-8"
        )
        for log in ("calls", "curl", "restored", "renamed", "marks"):
            (fake / log).write_text("", encoding="utf-8")
        script = str(REPO_ROOT / "upgrade.sh")
        bash = {
            "file": ["bash", script],
            # Read off stdin, as under `curl ... | sudo bash -s --`.
            "stdin": ["bash", "-s", "--"],
            # Read from a pipe bash can name, /dev/fd/N, which is not a file.
            "fd": ["bash", "-c", 'bash <(cat "$0") "$@"', script],
        }[via]
        proc = subprocess.run(
            [*bash, "--yes", *args],
            input=Path(script).read_text(encoding="utf-8") if via == "stdin" else None,
            cwd=tmp_path,
            capture_output=True,
            text=True,
            env={
                "PATH": f"{fake / 'bin'}{os.pathsep}{os.environ['PATH']}",
                "HOME": os.environ.get("HOME", str(tmp_path)),
                **{k: os.environ[k] for k in ("DOCKER_CONFIG",) if k in os.environ},
                "CAURA_HOME": str(home),
                "REAL_DOCKER": real_docker,
                "FAKE_SETUP_FAIL": "yes" if setup_prepare_failure else "no",
                "FAKE_DOCKER_UNREACHABLE": "yes" if docker_unreachable else "no",
                "FAKE": str(fake),
                **({"FAKE_BUNDLE": str(bundle), "FAKE_PULL": "ok"} if network else {}),
                **({} if healthy else {"FAKE_HEALTH": "unhealthy"}),
                "FAKE_AUDIT_CAPABILITY": "yes" if audit_capability else "no",
                "FAKE_AUDIT_CHANGE": "yes" if changed_capability else "no",
                "FAKE_STOP_FAIL": "yes" if stop_failure else "no",
                "FAKE_RESTORE_FAIL": "yes" if restore_failure else "no",
                "FAKE_RENAME_FAIL": "yes" if rename_failure else "no",
                "FAKE_PG_DOWN": "yes" if postgres_down else "no",
                "FAKE_SCHEMA_MOVED": "yes" if schema_moved else "no",
                "FAKE_UP_FAIL": "yes" if up_failure else "no",
            },
            check=False,
        )
        if unreadable_env:
            (home / ".env").chmod(0o600)
        env_after = dict(
            ln.split("=", 1)
            for ln in (home / ".env").read_text(encoding="utf-8").splitlines()
            if "=" in ln
        )
        return proc, {
            "calls": (fake / "calls").read_text(encoding="utf-8").splitlines(),
            "curl": (fake / "curl").read_text(encoding="utf-8").splitlines(),
            "env": env_after,
            "restored": (fake / "restored").read_text(encoding="utf-8"),
            "renamed": (fake / "renamed").read_text(encoding="utf-8"),
            "home": home,
            "bundle": bundle,
        }

    return run


def _compose_calls(calls: list[str], verb: str) -> list[str]:
    return [c for c in calls if c.startswith("compose ") and f" {verb}" in c]


OFFLINE = ("--offline", "--bundle", "bundle.tar.gz", "--to", TO)
EVERYTHING = [*_release(TO), *UPSTREAM, GATEWAY_BASE]


# -- the upgrade itself --------------------------------------------------------


def test_an_august_host_upgrades_with_nothing_from_the_network(upgrade: Run):
    proc, r = upgrade(*OFFLINE, loaded=EVERYTHING)
    assert proc.returncode == 0, proc.stderr
    assert r["curl"] == [], "an offline upgrade downloaded something"
    assert not _compose_calls(r["calls"], "pull"), "an offline upgrade pulled"
    # The stack is built and started from the loaded images, not the registry's.
    build = _compose_calls(r["calls"], "build --no-cache gateway")
    up = _compose_calls(r["calls"], "up -d")
    assert build and up
    for call in (*build, *up):
        assert "-f docker-compose.airgap.yml" in call, call
    assert r["calls"].index(build[0]) < r["calls"].index(up[0])


def test_the_upgrade_brings_the_bundle_and_the_secrets_the_release_needs(
    upgrade: Run,
):
    proc, r = upgrade(*OFFLINE, loaded=EVERYTHING)
    assert proc.returncode == 0, proc.stderr
    home = r["home"]
    for name in ("docker-compose.yml", "docker-compose.airgap.yml", "nginx/Dockerfile"):
        assert (home / name).read_bytes() == (REPO_ROOT / name).read_bytes(), (
            f"{name} was not refreshed from the bundle"
        )
    assert r["env"]["CAURA_VERSION"] == TO
    # Without these core-api refuses to start, and an August .env has neither.
    assert r["env"].get("CORE_STORAGE_SHARED_SECRET")
    assert r["env"].get("GATEWAY_SHARED_SECRET")
    # Without this no one can sign in with a password, and no .env before it has it.
    assert len(r["env"].get("TOTP_STORAGE_TOKEN", "")) >= 32
    # And auth will not start with that token set unless it also has this key, which it
    # decodes as padded base64 of 32 bytes.
    key = r["env"].get("TOTP_ENCRYPTION_KEY", "")
    assert len(base64.b64decode(key, altchars=b"-_", validate=True)) == 32, key


@pytest.mark.parametrize("offline", [False, True], ids=["connected", "offline"])
def test_setup_preparation_failure_restores_before_restart(upgrade: Run, offline):
    proc, result = upgrade(
        *(OFFLINE if offline else ("--to", TO)), loaded=EVERYTHING,
        offline_install=offline, network=not offline, setup_prepare_failure=True,
    )
    assert proc.returncode == 2
    assert "setup_proof_unavailable" in proc.stderr
    assert "No service was restarted" in proc.stderr
    assert result["env"]["CAURA_VERSION"] == FROM
    assert "SETUP_TOKEN" not in result["env"]
    assert AUGUST in (result["home"] / "docker-compose.yml").read_text()
    assert not _compose_calls(result["calls"], "up -d")
    assert not _compose_calls(result["calls"], "build --no-cache gateway")


@pytest.mark.parametrize("kind", ["symlink", "directory"])
def test_invalid_proof_path_restores_before_restart(upgrade: Run, tmp_path, kind):
    path = tmp_path / "home/setup-token"
    external = tmp_path / "operator-file"
    external.write_text("keep this file")
    if kind == "symlink":
        path.symlink_to(external)
    else:
        path.mkdir()
    proc, result = upgrade(*OFFLINE, loaded=EVERYTHING)
    assert proc.returncode == 2
    assert result["env"]["CAURA_VERSION"] == FROM
    assert AUGUST in (result["home"] / "docker-compose.yml").read_text()
    assert not _compose_calls(result["calls"], "up -d")
    assert external.read_text() == "keep this file"


def test_forward_host_proof_keeps_environment_access(upgrade: Run, tmp_path):
    env = tmp_path / "home/.env"
    env.write_text("old settings")
    env.chmod(0o640)
    original = env.stat()
    proc, result = upgrade(*OFFLINE, loaded=EVERYTHING)
    assert proc.returncode == 0, proc.stderr
    current = env.stat()
    assert (current.st_mode, current.st_uid, current.st_gid) == (
        original.st_mode, original.st_uid, original.st_gid
    )
    assert "SETUP_TOKEN" not in result["env"]
    token = result["home"] / "setup-token"
    assert token.stat().st_mode & 0o777 == 0o600
    assert token.read_text().strip() not in proc.stdout + proc.stderr


def test_partial_host_proof_bundle_is_refused_before_backup(upgrade: Run, tmp_path):
    _bundle(tmp_path / "partial.tar.gz", without="scripts/setup-token.sh")
    proc, result = upgrade(
        "--offline", "--bundle", "partial.tar.gz", "--to", TO, loaded=EVERYTHING
    )
    assert proc.returncode == 3
    assert "scripts/setup-token.sh" in proc.stderr
    assert not any("pg_dump" in call for call in result["calls"])
    assert not (result["home"] / ".compose-pre-upgrade").exists()
    assert result["env"]["CAURA_VERSION"] == FROM
    assert AUGUST in (result["home"] / "docker-compose.yml").read_text()


@pytest.mark.skipif(os.geteuid() == 0, reason="root does not re-exec via sudo")
def test_private_environment_keeps_docker_sudo_reexec(upgrade: Run, tmp_path):
    proc, result = upgrade(
        *OFFLINE, loaded=EVERYTHING, unreadable_env=True, docker_unreachable=True
    )
    assert proc.returncode == 42  # only the fake sudo runs; never elevate in tests
    assert "Re-executing via sudo" in proc.stderr
    assert "-E bash" in (tmp_path / "fake/sudo-calls").read_text()
    assert result["env"]["CAURA_VERSION"] == FROM


@pytest.mark.parametrize("style", ["plain", "spaces", "export"])
def test_upgrade_retains_auth_tuning_and_warns_about_shared_ingress(upgrade: Run, style):
    keys = ["AUTH_RATE_LIMIT_RPS", "AUTH_RATE_LIMIT_BURST"]
    if style == "spaces":
        keys = [f" {key} " for key in keys]
    elif style == "export":
        keys = [f"export {key}" for key in keys]
    tuning = dict(zip(keys, ["75", "90"]))
    proc, result = upgrade(*OFFLINE, loaded=EVERYTHING, extra_env=tuning)
    assert proc.returncode == 0, proc.stderr
    assert {key: result["env"][key] for key in tuning} == tuning
    assert sum("AUTH_RATE_LIMIT_" in key for key in result["env"]) == 2
    assert "per-peer-IP budget" in proc.stderr
    assert "AUTH_RATE_LIMIT_RPS / AUTH_RATE_LIMIT_BURST" in proc.stderr
    assert "existing values are retained" in proc.stderr


def test_upgrade_backfills_conservative_missing_auth_limits(upgrade: Run):
    proc, result = upgrade(*OFFLINE, loaded=EVERYTHING)
    assert proc.returncode == 0, proc.stderr
    assert result["env"]["AUTH_RATE_LIMIT_RPS"] == "100"
    assert result["env"]["AUTH_RATE_LIMIT_BURST"] == "200"
    assert "wrote AUTH_RATE_LIMIT_RPS=100" in proc.stderr
    assert "wrote AUTH_RATE_LIMIT_BURST=200" in proc.stderr


def test_upgrade_preserves_explicit_blank_auth_defaults(upgrade: Run):
    tuning = {"AUTH_RATE_LIMIT_RPS": "", "AUTH_RATE_LIMIT_BURST": ""}
    proc, result = upgrade(*OFFLINE, loaded=EVERYTHING, extra_env=tuning)
    assert proc.returncode == 0, proc.stderr
    assert {key: result["env"][key] for key in tuning} == tuning
    assert "wrote AUTH_RATE_LIMIT" not in proc.stderr


@pytest.mark.parametrize("key", ["AUTH_RATE_LIMIT_RPS", "AUTH_RATE_LIMIT_BURST"])
@pytest.mark.parametrize("value", ["0", "1.5", "01", "100000"])
def test_invalid_upgrade_auth_limit_stops_before_build_or_restart(upgrade: Run, key, value):
    proc, result = upgrade(*OFFLINE, loaded=EVERYTHING, extra_env={key: value})
    assert proc.returncode != 0
    assert f"Invalid {key} in deployment .env" in proc.stderr
    assert "invalid_auth_rate_limit" in proc.stderr
    assert not _compose_calls(result["calls"], "up -d")
    assert not _compose_calls(result["calls"], "build")
    assert result["env"]["CAURA_VERSION"] == FROM


def test_later_upgrades_validate_limits_without_repeating_rollout_notice(upgrade: Run):
    proc, result = upgrade(
        *OFFLINE, loaded=EVERYTHING, existing_auth_limiter=True,
        extra_env={"AUTH_RATE_LIMIT_RPS": "75", "AUTH_RATE_LIMIT_BURST": "90"},
    )
    assert proc.returncode == 0, proc.stderr
    assert "Gateway auth rate limiting:" not in proc.stderr
    assert result["env"]["AUTH_RATE_LIMIT_RPS"] == "75"
    proc, result = upgrade(
        *OFFLINE, loaded=EVERYTHING, existing_auth_limiter=True,
        extra_env={"AUTH_RATE_LIMIT_RPS": "0"},
    )
    assert proc.returncode != 0
    assert "invalid_auth_rate_limit" in proc.stderr
    assert not _compose_calls(result["calls"], "up -d")


def test_the_rollback_it_prints_runs_offline_too(upgrade: Run):
    proc, r = upgrade(*OFFLINE, loaded=EVERYTHING)
    assert proc.returncode == 0, proc.stderr
    line = next(ln for ln in proc.stdout.splitlines() if "Rollback:" in ln)
    assert f"upgrade.sh' --offline --bundle '{r['bundle']}' --to {FROM}" in line
    assert "curl" not in line


def test_a_rollback_line_with_no_file_to_name_says_what_to_fill_in(upgrade: Run):
    proc, r = upgrade(*OFFLINE, loaded=EVERYTHING, via="fd")
    assert proc.returncode == 0, proc.stderr
    line = next(ln for ln in proc.stdout.splitlines() if "Rollback:" in ln)
    assert f"'<path to upgrade.sh>' --offline --bundle '{r['bundle']}'" in line
    assert "/dev/fd" not in line


def test_an_offline_run_piped_into_bash_is_told_to_run_the_file(upgrade: Run):
    # Piped, the script re-runs from a copy it downloads, and offline there is
    # nothing to download from.
    proc, r = upgrade(*OFFLINE, loaded=EVERYTHING, via="stdin")
    assert proc.returncode == 2, proc.stderr
    assert "sudo bash ./upgrade.sh --offline" in proc.stderr
    assert r["curl"] == [] and r["calls"] == []


def test_local_embeddings_use_the_air_gap_embedder_overlay(upgrade: Run):
    proc, r = upgrade(
        *OFFLINE,
        loaded=[*_release(TO, embedder=True), *UPSTREAM, GATEWAY_BASE],
        extra_env={"EMBEDDING_PROVIDER": "local"},
    )
    assert proc.returncode == 0, proc.stderr
    for call in _compose_calls(r["calls"], "up -d"):
        assert "-f docker-compose.embedder.airgap.yml" in call
        assert "docker-compose.embedder.yml" not in call


def test_a_missing_air_gap_embedder_overlay_stops_before_anything(
    upgrade: Run, tmp_path: Path
):
    # Only a hand deletion removes it. Going on would start a core-api that
    # cannot embed offline, and nothing would fail.
    overlay = tmp_path / "home/docker-compose.embedder.airgap.yml"
    overlay.unlink()
    loaded = [*_release(TO), *_release(TO, embedder=True), *UPSTREAM, GATEWAY_BASE]
    local = {"EMBEDDING_PROVIDER": "local"}
    proc, r = upgrade(*OFFLINE, loaded=loaded, extra_env=local)
    assert proc.returncode == 1
    assert "docker-compose.embedder.airgap.yml is missing" in proc.stderr
    assert not _compose_calls(r["calls"], "exec"), "it took a backup first"
    assert r["env"]["CAURA_VERSION"] == FROM
    # The command it prints puts the file back, and the upgrade then runs.
    restore = proc.stderr.split("run this again: ", 1)[1].strip()
    subprocess.run(["sh", "-c", restore], check=True)
    assert overlay.read_bytes() == (REPO_ROOT / overlay.name).read_bytes()
    proc, r = upgrade(*OFFLINE, loaded=loaded, extra_env=local)
    assert proc.returncode == 0, proc.stderr
    assert (
        "-f docker-compose.embedder.airgap.yml"
        in _compose_calls(r["calls"], "up -d")[0]
    )


# -- what it refuses -----------------------------------------------------------


def test_a_release_not_yet_loaded_stops_before_anything_restarts(upgrade: Run):
    proc, r = upgrade(*OFFLINE, loaded=[*_release(FROM), *UPSTREAM, GATEWAY_BASE])
    assert proc.returncode == 3
    assert f"{OLD_NS}/platform-admin:{TO}" in proc.stderr
    assert "airgap-load.sh" in proc.stderr
    assert not _compose_calls(r["calls"], "build")
    assert not _compose_calls(r["calls"], "up")
    assert r["env"]["CAURA_VERSION"] == FROM


def test_a_stop_before_restart_puts_the_compose_files_back(upgrade: Run):
    # The stop is made to be run again, and that run snapshots these files.
    proc, r = upgrade(*OFFLINE, loaded=[*_release(FROM), *UPSTREAM, GATEWAY_BASE])
    assert proc.returncode == 3
    assert AUGUST in (r["home"] / "docker-compose.yml").read_text(encoding="utf-8")


def test_a_rollback_after_a_retry_restores_what_the_old_version_ran(upgrade: Run):
    # Stopped once for a release not yet loaded, then run again with it loaded,
    # and that run fails its health wait: the rollback has to put back the
    # compose files the old version was running, not the bundle's.
    proc, _ = upgrade(*OFFLINE, loaded=[*_release(FROM), *UPSTREAM, GATEWAY_BASE])
    assert proc.returncode == 3
    proc, r = upgrade(
        *OFFLINE, "--health-timeout", "1", loaded=EVERYTHING, healthy=False
    )
    assert proc.returncode == 4, proc.stderr
    assert AUGUST in (r["home"] / "docker-compose.yml").read_text(encoding="utf-8")
    assert r["env"]["CAURA_VERSION"] == FROM


FAILED_UPGRADE = (*OFFLINE, "--health-timeout", "1")


def _index(calls: list[str], *words: str, last: bool = False, without: tuple[str, ...] = ()) -> int:
    """Where the first (or last) docker call holding every word, and none of ``without``, is; -1 if none is."""
    found = [
        i
        for i, c in enumerate(calls)
        if all(w in c.split() for w in words) and not any(w in c.split() for w in without)
    ]
    return (found[-1] if last else found[0]) if found else -1


def _stack_up(calls: list[str], last: bool = False) -> int:
    """The whole stack's `up -d`, not the one that starts postgres on its own."""
    return _index(calls, "up", "-d", last=last, without=("postgres",))


def _touched_the_database(calls: list[str]) -> bool:
    return any(_index(calls, w) != -1 for w in ("dropdb", "createdb", "pg_restore")) or any(
        "kept=" in c for c in calls
    )


def test_a_failed_upgrade_restores_the_database_before_the_old_version_starts(upgrade: Run):
    # The new services migrate the database as they start, and the old ones will
    # not run on it: rolling v2.15.0-rc1 back to v2.13.0 without this left
    # platform-storage-api unhealthy and the whole stack down.
    proc, r = upgrade(*FAILED_UPGRADE, loaded=EVERYTHING, healthy=False)
    assert proc.returncode == 4, proc.stderr
    calls = r["calls"]
    rename = next((i for i, c in enumerate(calls) if "kept=" in c), -1)
    steps = [
        _index(calls, "pg_dump"),
        _index(calls, "psql", "-XAt"),  # the snapshot's revisions
        _stack_up(calls),
        _index(calls, "stop", "platform-storage-api"),
        _index(calls, "pg_isready"),
        _index(calls, "psql", "-XAt", last=True),  # the revisions now
        rename,
        _index(calls, "createdb"),
        _index(calls, "pg_restore", "--single-transaction"),
        _stack_up(calls, last=True),
    ]
    assert -1 not in steps and steps == sorted(steps), calls
    assert steps[2] != steps[-1], "the old version was never started again"
    assert "postgres" not in calls[steps[3]].split()
    assert _index(calls, "dropdb") == -1, "the migrated database must be kept, not dropped"
    assert re.search(r"kept=\S+_rolled_back_\d{14}\b", calls[rename])
    assert "ALTER DATABASE" in r["renamed"] and "pg_terminate_backend" in r["renamed"]
    assert r["restored"] == "dump", "pg_restore did not read the backup pg_dump wrote"
    assert "back as the snapshot had it" in proc.stderr
    assert re.search(r"What was written after the snapshot is in \S+_rolled_back_\d{14}", proc.stderr)
    assert "DB schema unchanged" not in proc.stderr
    assert r["env"]["CAURA_VERSION"] == FROM


def test_a_database_nothing_migrated_is_left_with_its_writes(upgrade: Run):
    # Restoring it would throw away what was written since the snapshot, for nothing.
    proc, r = upgrade(*FAILED_UPGRADE, loaded=EVERYTHING, healthy=False, schema_moved=False)
    assert proc.returncode == 4, proc.stderr
    assert not _touched_the_database(r["calls"]), r["calls"]
    assert _stack_up(r["calls"], last=True) > _index(r["calls"], "psql", "-XAt", last=True)
    assert "Nothing had migrated the database" in proc.stderr


@pytest.mark.parametrize("migrated", [True, False])
def test_an_up_that_fails_restores_only_if_something_migrated(upgrade: Run, migrated: bool):
    # `up -d` can fail after some of the new services have started and migrated.
    proc, r = upgrade(*OFFLINE, loaded=EVERYTHING, up_failure=True, schema_moved=migrated)
    assert proc.returncode == 4, proc.stderr
    assert "cause: up_failed" in proc.stderr
    assert (r["restored"] == "dump") is migrated
    assert _touched_the_database(r["calls"]) is migrated


def test_postgres_that_does_not_answer_leaves_the_database_untouched(upgrade: Run):
    # `up -d` may have failed because of postgres itself.
    proc, r = upgrade(*FAILED_UPGRADE, loaded=EVERYTHING, healthy=False, postgres_down=True)
    assert proc.returncode == 5, proc.stderr
    assert _index(r["calls"], "up", "-d", "postgres") != -1, "postgres was never started"
    assert not _touched_the_database(r["calls"]), r["calls"]
    assert _stack_up(r["calls"], last=True) == _stack_up(r["calls"]), "the old version was started"
    assert "postgres is not accepting connections, so the database was left as it is" in proc.stderr
    assert "pg_restore --single-transaction" in proc.stderr


def test_a_failed_rename_leaves_the_database_untouched(upgrade: Run):
    proc, r = upgrade(*FAILED_UPGRADE, loaded=EVERYTHING, healthy=False, rename_failure=True)
    assert proc.returncode == 5, proc.stderr
    assert _index(r["calls"], "createdb") == -1 and _index(r["calls"], "pg_restore") == -1
    assert "Renaming the database aside ALSO failed" in proc.stderr


def test_a_failed_restore_leaves_the_old_version_stopped_with_the_steps(upgrade: Run):
    proc, r = upgrade(*FAILED_UPGRADE, loaded=EVERYTHING, healthy=False, restore_failure=True)
    assert proc.returncode == 5, proc.stderr
    assert _stack_up(r["calls"], last=True) < _index(r["calls"], "pg_restore")
    assert "Restoring the backup ALSO failed" in proc.stderr
    assert re.search(r"the database \S+ left is kept as \S+_rolled_back_\d{14}", proc.stderr)
    assert re.search(r"pg_restore --single-transaction -U \S+ -d \S+ < backups/pre-upgrade-\S+\.pgbin", proc.stderr)


def test_a_service_that_will_not_stop_keeps_the_database_untouched(upgrade: Run):
    # A service still running could migrate the restored database all over again.
    proc, r = upgrade(*FAILED_UPGRADE, loaded=EVERYTHING, healthy=False, stop_failure=True)
    assert proc.returncode == 5, proc.stderr
    assert not _touched_the_database(r["calls"]) and _index(r["calls"], "pg_isready") == -1
    assert _stack_up(r["calls"], last=True) < _index(r["calls"], "stop")
    assert "Stopping the services ALSO failed, so the database was left as it is" in proc.stderr
    assert "Restoring" not in proc.stderr


def test_without_a_backup_the_rollback_says_the_database_was_not_restored(upgrade: Run):
    proc, r = upgrade(*FAILED_UPGRADE, "--no-backup", loaded=EVERYTHING, healthy=False)
    assert proc.returncode == 4, proc.stderr
    assert not _touched_the_database(r["calls"]) and _index(r["calls"], "stop") == -1
    assert "No backup was taken (--no-backup)" in proc.stderr


def test_an_external_database_is_left_to_its_own_backup(upgrade: Run):
    # upgrade.sh's backup is of the bundled postgres, which an external database
    # does not use, so restoring it would put back nothing that matters.
    proc, r = upgrade(
        *FAILED_UPGRADE, loaded=EVERYTHING, healthy=False,
        extra_env={"POSTGRES_HOST": "db.internal.example"},
    )
    assert proc.returncode == 4, proc.stderr
    assert not _touched_the_database(r["calls"]) and _index(r["calls"], "stop") == -1
    assert "external (db.internal.example)" in proc.stderr


def test_a_missing_gateway_base_is_named(upgrade: Run):
    proc, r = upgrade(*OFFLINE, loaded=[*_release(TO), *UPSTREAM])
    assert proc.returncode == 3
    assert GATEWAY_BASE in proc.stderr
    assert "docs/install-airgap.md" in proc.stderr
    assert not _compose_calls(r["calls"], "build")


def test_offline_without_a_bundle_stops_before_anything(upgrade: Run):
    proc, r = upgrade("--offline", "--to", TO, loaded=EVERYTHING)
    assert proc.returncode == 2
    assert "--bundle" in proc.stderr
    assert r["calls"] == [] and r["curl"] == []
    assert r["env"]["CAURA_VERSION"] == FROM


@pytest.mark.parametrize(
    ("make", "message"),
    [
        (lambda p: p.write_bytes(b"<html>not found</html>"), "not a gzipped tarball"),
        (
            lambda p: _bundle(p, without="docker-compose.airgap.yml"),
            "has no docker-compose.airgap.yml",
        ),
        (lambda p: _bundle(p, without="nginx/Dockerfile"), "has no nginx/Dockerfile"),
    ],
    ids=["not-a-tarball", "no-air-gap-overlay", "no-gateway-dockerfile"],
)
def test_a_file_that_is_not_the_bundle_is_refused_before_anything(
    upgrade: Run, tmp_path: Path, make: Callable[[Path], Any], message: str
):
    make(tmp_path / "other.tar.gz")
    proc, r = upgrade(
        "--offline", "--bundle", "other.tar.gz", "--to", TO, loaded=EVERYTHING
    )
    assert proc.returncode == 2
    assert message in proc.stderr
    assert r["calls"] == []
    assert (r["home"] / "nginx/Dockerfile").read_text(
        encoding="utf-8"
    ) == OLD_DOCKERFILE


def test_an_offline_install_upgraded_without_offline_is_told_how(upgrade: Run):
    # No network, as on the air-gapped host: the download fails.
    proc, r = upgrade("--to", TO, loaded=EVERYTHING)
    assert proc.returncode == 3
    assert "upgrade.sh --offline --bundle" in proc.stderr
    # The warning says it stops before these change; hold it to that.
    assert r["env"]["CAURA_VERSION"] == FROM
    assert not _compose_calls(r["calls"], "up")


# -- the connected path is unchanged ---------------------------------------------


def test_a_connected_upgrade_still_downloads_the_bundle_and_pulls(upgrade: Run):
    proc, r = upgrade("--to", TO, offline_install=False, network=True)
    assert proc.returncode == 0, proc.stderr
    assert any("bundle.tar.gz" in c for c in r["curl"])
    assert _compose_calls(r["calls"], "pull")
    assert not any("airgap" in c for c in r["calls"])
    assert "install.sh --offline" not in proc.stderr


def test_a_local_bundle_replaces_the_download_on_a_connected_host(upgrade: Run):
    proc, r = upgrade(
        "--bundle", "bundle.tar.gz", "--to", TO, offline_install=False, network=True
    )
    assert proc.returncode == 0, proc.stderr
    assert r["curl"] == []
    assert _compose_calls(r["calls"], "pull")
    assert (r["home"] / "nginx/Dockerfile").read_bytes() == (
        REPO_ROOT / "nginx/Dockerfile"
    ).read_bytes()


# -- what the image check relies on --------------------------------------------


def test_the_gateway_is_the_only_service_compose_builds(compose_services):
    # The offline check skips the gateway's image by name, because it is built,
    # not loaded. A second built service, or a renamed gateway image, would be
    # reported missing on every offline upgrade.
    services = compose_services()
    built = {name for name, svc in services.items() if "build" in svc}
    assert built == {"gateway"}
    assert fnmatch.fnmatch(services["gateway"]["image"], "*/gateway:*")


def test_an_unsupported_admin_image_stops_before_backup_or_refresh(upgrade: Run):
    proc, state = upgrade(*OFFLINE, loaded=EVERYTHING, audit_capability=False)
    assert proc.returncode == 1
    assert "lacks direct audit persistence" in proc.stderr
    assert not _compose_calls(state["calls"], "exec")
    assert not _compose_calls(state["calls"], "up")
    assert state["env"]["CAURA_VERSION"] == FROM
    assert AUGUST in (state["home"] / "docker-compose.yml").read_text()


def test_a_changed_tag_after_pull_restores_files_without_restarting(upgrade: Run):
    proc, state = upgrade("--to", TO, "--no-backup", network=True, changed_capability=True)
    assert proc.returncode == 1
    assert "compatibility changed after pull" in proc.stderr
    assert not _compose_calls(state["calls"], "up")
    assert state["env"]["CAURA_VERSION"] == FROM
    assert AUGUST in (state["home"] / "docker-compose.yml").read_text()


def _record_previous_compose(tmp_path: Path, target: str, *, broker: bool = True):
    home = tmp_path / "home"
    snapshot = home / ".compose-pre-upgrade"
    snapshot.mkdir()
    for file in home.glob("docker-compose*.yml"):
        shutil.copyfile(file, snapshot / file.name)
    source = (snapshot / "docker-compose.yml").read_text()
    if broker:
        source = source.replace(
            "  platform-storage-api:\n",
            "  rabbitmq:\n    image: rabbitmq:3-management-alpine\n\n  platform-storage-api:\n",
            1,
        )
    (snapshot / "docker-compose.yml").write_text(source + "# recorded older compose\n")
    shutil.copytree(home / "nginx", snapshot / "nginx")
    (snapshot / ".version").write_text(target + "\n")
    (home / ".memclaw-prev-version").write_text(target + "\n")  # legacy-name-floor: shipped rollback marker
    return snapshot


@pytest.mark.parametrize("offline", [False, True], ids=["connected", "offline"])
@pytest.mark.parametrize(
    "symlink_env",
    [
        False,
        pytest.param(
            True,
            marks=pytest.mark.skipif(
                sys.platform != "linux",
                reason="Linux host rollback uses GNU sed; BSD sed refuses symlink edits",
            ),
        ),
    ],
    ids=["regular-env", "symlink-env"],
)
def test_recorded_rollback_restores_broker_compose_for_unlabeled_old_images(
    upgrade: Run, tmp_path: Path, offline: bool, symlink_env: bool
):
    target = "v2.10.0"
    _record_previous_compose(tmp_path, target)
    args = ["--to", target, "--no-backup"]
    if offline:
        args += ["--offline", "--bundle", "bundle.tar.gz"]
    proc, state = upgrade(
        *args, network=not offline, audit_capability=False,
        symlink_env=symlink_env,
        loaded=[*_release(target), *UPSTREAM, OLD_GATEWAY_BASE, "rabbitmq:3-management-alpine"],
    )
    assert proc.returncode == 0, proc.stderr
    assert state["env"]["CAURA_VERSION"] == target
    restored = (state["home"] / "docker-compose.yml").read_text()
    assert "# recorded older compose" in restored
    assert "  rabbitmq:" in restored
    assert (state["home"] / "nginx/Dockerfile").read_text() == OLD_DOCKERFILE
    assert "image inspect --format" not in "\n".join(state["calls"])
    assert _compose_calls(state["calls"], "up -d")


@pytest.mark.parametrize("defect", ["marker", "snapshot-version", "broker-free"])
def test_snapshot_mismatch_cannot_bypass_forward_capability_check(
    upgrade: Run, tmp_path: Path, defect: str
):
    snapshot = _record_previous_compose(tmp_path, TO, broker=defect != "broker-free")
    if defect == "marker":
        (tmp_path / "home/.memclaw-prev-version").write_text(FROM)  # legacy-name-floor: shipped rollback marker
    elif defect == "snapshot-version":
        (snapshot / ".version").write_text(FROM)
    proc, state = upgrade(*OFFLINE, loaded=EVERYTHING, audit_capability=False)
    assert proc.returncode == 1
    assert "lacks direct audit persistence" in proc.stderr
    assert not _compose_calls(state["calls"], "up")
    assert state["env"]["CAURA_VERSION"] == FROM


def test_forward_reupgrade_uses_the_supplied_bundle_even_with_matching_snapshot(
    upgrade: Run, tmp_path: Path
):
    _record_previous_compose(tmp_path, TO)
    proc, state = upgrade(*OFFLINE, loaded=EVERYTHING)
    assert proc.returncode == 0, proc.stderr
    assert "# recorded older compose" not in (state["home"] / "docker-compose.yml").read_text()
    assert "  rabbitmq:" not in (state["home"] / "docker-compose.yml").read_text()
    assert "image inspect --format" in "\n".join(state["calls"])


@pytest.mark.parametrize("capability", [False, True])
def test_offline_dry_run_checks_loaded_capability_without_changes(upgrade: Run, capability: bool):
    proc, state = upgrade(*OFFLINE, "--dry-run", loaded=EVERYTHING, audit_capability=capability)
    assert proc.returncode == (0 if capability else 1)
    assert not _compose_calls(state["calls"], "exec")
    assert not _compose_calls(state["calls"], "up")
    assert state["env"]["CAURA_VERSION"] == FROM
    assert not any(call.startswith("pull ") for call in state["calls"])
