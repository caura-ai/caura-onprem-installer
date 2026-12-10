"""platform-auth-api and platform-storage-api share TOTP_STORAGE_TOKEN.

From the first release after v2.14.0, auth-api records every successful password
sign-in through a platform-storage route that refuses any caller without this
token (X-TOTP-Storage-Token). An install that never set it answers every login
with 503 sign_in_audit_unavailable, which is what onprem-v2.15.0-rc1 did on a
fresh install with an installer that predated this file.
"""

from __future__ import annotations

import re
import subprocess
from pathlib import Path
from typing import Any, Callable

REPO_ROOT = Path(__file__).resolve().parents[1]
INSTALL_SH = (REPO_ROOT / "install.sh").read_text()


def test_auth_and_storage_receive_the_same_token(
    compose_services: Callable[..., dict[str, Any]],
) -> None:
    token = "a1" * 32
    services = compose_services(env={"TOTP_STORAGE_TOKEN": token})
    for name in ("platform-storage-api", "platform-auth-api"):
        assert services[name]["environment"].get("TOTP_STORAGE_TOKEN") == token, name


def _generate(preset: str | None) -> str:
    """Run install.sh's random_hex and its TOTP_STORAGE_TOKEN lines, as written."""
    wanted = (
        r"^random_hex\(\) \{.*\}$",
        r'^TOTP_STORAGE_TOKEN="\$\{TOTP_STORAGE_TOKEN:-\}"$',
        r'^\[ -n "\$\{TOTP_STORAGE_TOKEN:-\}" \] \|\| TOTP_STORAGE_TOKEN=\$\(random_hex 32\)$',
    )
    found: list[str] = []
    for pattern in wanted:
        match = re.search(pattern, INSTALL_SH, re.M)
        assert match, f"install.sh no longer has a line matching {pattern}"
        found.append(match.group(0))
    preset_line = [f"TOTP_STORAGE_TOKEN={preset}"] if preset else []
    script = "\n".join(
        [found[0], *preset_line, found[1], found[2], 'printf %s "$TOTP_STORAGE_TOKEN"']
    )
    proc = subprocess.run(["bash", "-c", script], capture_output=True, text=True, check=True)
    return proc.stdout


def test_install_generates_a_token_long_enough_for_both_services() -> None:
    # Both services refuse a token under 32 characters.
    assert re.fullmatch(r"[0-9a-f]{64}", _generate(None))


def test_install_keeps_a_token_the_operator_supplied() -> None:
    assert _generate("operator-chosen-" + "x" * 32) == "operator-chosen-" + "x" * 32


def test_install_writes_the_token_into_the_env_file() -> None:
    assert re.search(r"^TOTP_STORAGE_TOKEN=\$\{TOTP_STORAGE_TOKEN\}$", INSTALL_SH, re.M)
