"""platform-auth-api's two TOTP secrets: the storage token and the seed key.

From the first release after v2.14.0, auth-api records every successful password
sign-in through a platform-storage route that refuses any caller without
TOTP_STORAGE_TOKEN (X-TOTP-Storage-Token). An install without it answers every
login with 503 sign_in_audit_unavailable, which onprem-v2.15.0-rc1 did on a
fresh install.

Once that token is set, auth encrypts any plaintext TOTP seeds at startup and
refuses to start without TOTP_ENCRYPTION_KEY, base64 of 32 bytes with its
padding. Setting the token alone took auth down on the v2.13.0 -> rc1 upgrade.
"""

from __future__ import annotations

import base64
import re
import subprocess
from pathlib import Path
from typing import Any, Callable

import pytest

REPO_ROOT = Path(__file__).resolve().parents[1]
INSTALL_SH = (REPO_ROOT / "install.sh").read_text()
TOKEN = "a1" * 32
KEY = base64.urlsafe_b64encode(bytes(range(32))).decode()


def _auth_accepts_key(value: str) -> bool:
    """platform-auth-api's own check (services/totp_encryption.py, _key)."""
    try:
        return len(base64.b64decode(value, altchars=b"-_", validate=True)) == 32
    except ValueError:
        return False


def test_auth_and_storage_share_the_token_and_only_auth_holds_the_key(
    compose_services: Callable[..., dict[str, Any]],
) -> None:
    services = compose_services(env={"TOTP_STORAGE_TOKEN": TOKEN, "TOTP_ENCRYPTION_KEY": KEY})
    storage = services["platform-storage-api"]["environment"]
    auth = services["platform-auth-api"]["environment"]
    assert storage["TOTP_STORAGE_TOKEN"] == auth["TOTP_STORAGE_TOKEN"] == TOKEN
    assert auth["TOTP_ENCRYPTION_KEYS__1"] == KEY
    assert not any("ENCRYPTION_KEY" in name for name in storage)


def _prepare(**env: str) -> subprocess.CompletedProcess[str]:
    """Run install.sh's _prepare_totp_secrets as written, with ``env`` preset."""
    found = []
    for pattern in (
        r"^random_hex\(\) \{[^\n]*\}$",  # one line
        r"^_prepare_totp_secrets\(\) \{\n.*?^\}$",
    ):
        match = re.search(pattern, INSTALL_SH, re.M | re.S)
        assert match, f"install.sh no longer has a function matching {pattern}"
        found.append(match.group(0))
    script = "\n".join(
        [
            'die() { echo "$1" >&2; exit "${2:-1}"; }',
            *found,
            *(f"{k}={v!r}" for k, v in env.items()),
            "_prepare_totp_secrets",
            'printf "%s\\n%s" "$TOTP_STORAGE_TOKEN" "$TOTP_ENCRYPTION_KEY"',
        ]
    )
    return subprocess.run(["bash", "-c", script], capture_output=True, text=True, check=False)


def test_install_generates_values_both_services_accept() -> None:
    proc = _prepare()
    assert proc.returncode == 0, proc.stderr
    token, key = proc.stdout.split("\n")
    assert re.fullmatch(r"[0-9a-f]{64}", token)
    assert len(key) == 44 and _auth_accepts_key(key), key


def test_install_keeps_values_the_operator_supplied() -> None:
    proc = _prepare(TOTP_STORAGE_TOKEN=TOKEN, TOTP_ENCRYPTION_KEY=KEY)
    assert proc.returncode == 0, proc.stderr
    assert proc.stdout.split("\n") == [TOKEN, KEY]


def test_install_refuses_a_token_the_services_would_refuse() -> None:
    proc = _prepare(TOTP_STORAGE_TOKEN="x" * 31)
    assert proc.returncode == 2
    assert "TOTP_STORAGE_TOKEN must be at least 32 characters; this one has 31" in proc.stderr


@pytest.mark.parametrize(
    "key",
    [KEY.rstrip("="), KEY[:-2] + "==", "k" * 32, KEY + "A"],
    ids=["unpadded", "31-bytes", "too-short", "too-long"],
)
def test_install_refuses_a_key_auth_would_refuse(key: str) -> None:
    assert not _auth_accepts_key(key)
    proc = _prepare(TOTP_ENCRYPTION_KEY=key)
    assert proc.returncode == 2
    assert "TOTP_ENCRYPTION_KEY must be base64 of 32 bytes" in proc.stderr


def test_install_writes_both_into_the_env_file() -> None:
    for name in ("TOTP_STORAGE_TOKEN", "TOTP_ENCRYPTION_KEY"):
        assert re.search(rf"^{name}=\$\{{{name}\}}$", INSTALL_SH, re.M), name
