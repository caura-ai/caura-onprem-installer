"""app-frontend has a compose healthcheck, and upgrade.sh verifies it.

upgrade.sh waits for every service in ``SERVICES`` to be healthy before it
declares success, and rolls back otherwise. app-frontend was in neither half:
not in ``SERVICES``, and with no healthcheck, so an upgrade passed whether or
not the UI served. The image is nginx on Alpine (enterprise
``frontend/Dockerfile``) listening on IPv4 port 3000, with BusyBox wget and no
python.
"""

from __future__ import annotations

import re
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SERVICE = "app-frontend"


def _seconds(duration: str) -> float:
    """A compose duration ("15s", "1m30s") in seconds."""
    total = 0.0
    for value, unit in re.findall(r"(\d+(?:\.\d+)?)(ms|s|m|h)", duration):
        total += float(value) * {"ms": 0.001, "s": 1, "m": 60, "h": 3600}[unit]
    return total


def _check(services) -> dict:
    check = services[SERVICE].get("healthcheck")
    assert check, (
        f"{SERVICE} declares no healthcheck; upgrade.sh accepts it once it is running"
    )
    return check


def _upgrade_services() -> list[str]:
    found = re.search(
        r"^SERVICES=\((.*?)^\)",
        (REPO_ROOT / "upgrade.sh").read_text(),
        re.MULTILINE | re.DOTALL,
    )
    assert found, "upgrade.sh has no SERVICES list"
    return found.group(1).split()


def test_the_check_fetches_the_app_over_ipv4(compose_services):
    test = _check(compose_services())["test"]

    assert test[:2] == ["CMD", "wget"], test  # the image has no python
    # Not localhost: BusyBox wget resolves it to ::1 and is refused, because the
    # image's nginx listens on IPv4 only.
    assert test[-1] == "http://127.0.0.1:3000/", test


def test_the_check_gives_up_after_the_request_does(compose_services):
    check = _check(compose_services())
    test = check["test"]
    assert "-T" in test, "the wget call sets no timeout"

    assert _seconds(check["timeout"]) > float(test[test.index("-T") + 1])


def test_upgrade_verifies_the_service():
    assert SERVICE in _upgrade_services()


def test_every_service_upgrade_verifies_is_one_compose_runs(compose_services):
    """A name compose does not know is never healthy, so every upgrade would roll back."""
    unknown = set(_upgrade_services()) - set(compose_services())

    assert not unknown, (
        f"upgrade.sh waits on services compose does not define: {sorted(unknown)}"
    )
