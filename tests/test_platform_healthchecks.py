"""platform-auth, -admin and -audit have compose healthchecks, so upgrade.sh verifies them.

upgrade.sh waits for every service in ``SERVICES`` to be healthy before it
declares success, and rolls back otherwise. A service with no healthcheck passes
as soon as its container is running. core-api got its check for that reason
(test_core_api_healthcheck.py); these three had the same gap. Each serves
``/readyz`` from enterprise's ``common/health.py`` in every image this file can
run.
"""

from __future__ import annotations

import re
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent

# Each image's EXPOSE, the port its CMD binds.
PLATFORM = {
    "platform-auth-api": 8020,
    "platform-admin-api": 8001,
    "platform-audit-api": 8021,
}


def _seconds(duration: str) -> float:
    """A compose duration ("15s", "1m30s") in seconds."""
    total = 0.0
    for value, unit in re.findall(r"(\d+(?:\.\d+)?)(ms|s|m|h)", duration):
        total += float(value) * {"ms": 0.001, "s": 1, "m": 60, "h": 3600}[unit]
    return total


def _check(services, service: str) -> dict:
    check = services[service].get("healthcheck")
    assert check, (
        f"{service} declares no healthcheck; upgrade.sh accepts it once it is running"
    )
    return check


@pytest.mark.parametrize(("service", "port"), PLATFORM.items())
def test_each_platform_service_is_checked_through_readyz(
    compose_services, service, port
):
    test = _check(compose_services(), service)["test"]

    assert test[:2] == ["CMD", "python"], test  # the images have no curl
    assert f"http://localhost:{port}/readyz" in test[-1], test


@pytest.mark.parametrize("service", PLATFORM)
def test_the_check_gives_up_after_the_request_does(compose_services, service):
    check = _check(compose_services(), service)
    found = re.search(r"timeout=(\d+(?:\.\d+)?)", check["test"][-1])
    assert found, "the urlopen call sets no timeout"

    assert _seconds(check["timeout"]) > float(found.group(1))
    assert _seconds(check["start_period"]) >= 30


@pytest.mark.parametrize("service", PLATFORM)
def test_upgrade_verifies_the_service(service):
    services = re.search(
        r"^SERVICES=\((.*?)^\)",
        (REPO_ROOT / "upgrade.sh").read_text(),
        re.MULTILINE | re.DOTALL,
    )

    assert services
    assert service in services.group(1).split()


class _Status(BaseHTTPRequestHandler):
    status = 200

    def do_GET(self):
        self.send_response(self.status)
        self.end_headers()

    def log_message(self, *_args):
        pass


@pytest.mark.parametrize(("status", "healthy"), [(200, True), (503, False)])
@pytest.mark.parametrize(("service", "port"), PLATFORM.items())
def test_the_check_command_fails_on_a_503(
    compose_services, service, port, status, healthy
):
    """The command as compose will run it, pointed at a local server instead."""
    handler = type("Handler", (_Status,), {"status": status})
    server = HTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        code = _check(compose_services(), service)["test"][-1].replace(
            f"localhost:{port}", f"127.0.0.1:{server.server_port}"
        )
        proc = subprocess.run(
            [sys.executable, "-c", code], capture_output=True, timeout=30, check=False
        )
    finally:
        server.shutdown()

    assert (proc.returncode == 0) is healthy, proc.stderr
