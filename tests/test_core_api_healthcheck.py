"""core-api has a compose healthcheck, so upgrade.sh's health verify covers it.

upgrade.sh waits for every service in ``SERVICES`` to be healthy before it
declares success, and rolls back otherwise. A service with no healthcheck passes
as soon as its container is running. core-api had none, so "All services
healthy", and the rollback behind it, said nothing about whether core-api
served: caura-test-automation's upgrade canary (run 46646137723) read memories
13-17 s after upgrade.sh recreated core-api and got 502 from the gateway on all
five.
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

# core-api's own bound on its dependency probe (core_api.constants in
# caura-ai/caura). The check must wait longer, so that a slow dependency comes
# back as core-api's 503 rather than as the check timing out.
CORE_API_PROBE_TIMEOUT_S = 12


def _seconds(duration: str) -> float:
    """A compose duration ("15s", "1m30s") in seconds."""
    total = 0.0
    for value, unit in re.findall(r"(\d+(?:\.\d+)?)(ms|s|m|h)", duration):
        total += float(value) * {"ms": 0.001, "s": 1, "m": 60, "h": 3600}[unit]
    return total


def _check(services) -> dict:
    check = services["core-api"].get("healthcheck")
    assert check, (
        "core-api declares no healthcheck; upgrade.sh accepts it once it is running"
    )
    return check


def test_core_api_is_checked_through_its_health_route(compose_services):
    test = _check(compose_services())["test"]

    assert test[:2] == ["CMD", "python"], test  # the image has no curl
    assert "http://localhost:8000/api/v1/health" in test[-1], test


def test_the_check_outlasts_core_apis_own_dependency_probe(compose_services):
    check = _check(compose_services())
    found = re.search(r"timeout=(\d+(?:\.\d+)?)", check["test"][-1])
    assert found, "the urlopen call sets no timeout"
    urlopen_timeout = float(found.group(1))

    assert urlopen_timeout > CORE_API_PROBE_TIMEOUT_S
    assert _seconds(check["timeout"]) > urlopen_timeout
    # core-api served ~13 s after its container started in one canary run,
    # and not yet at 17 s in another.
    assert _seconds(check["start_period"]) >= 30


def test_upgrade_verifies_core_api():
    services = re.search(
        r"^SERVICES=\((.*?)^\)",
        (REPO_ROOT / "upgrade.sh").read_text(),
        re.MULTILINE | re.DOTALL,
    )

    assert services and "core-api" in services.group(1).split()


class _Status(BaseHTTPRequestHandler):
    status = 200

    def do_GET(self):
        self.send_response(self.status)
        self.end_headers()

    def log_message(self, *_args):
        pass


@pytest.mark.parametrize(("status", "healthy"), [(200, True), (503, False)])
def test_the_check_command_fails_on_a_503(compose_services, status, healthy):
    """The command as compose will run it, pointed at a local server instead of core-api."""
    handler = type("Handler", (_Status,), {"status": status})
    server = HTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        code = _check(compose_services())["test"][-1].replace(
            "localhost:8000", f"127.0.0.1:{server.server_port}"
        )
        proc = subprocess.run(
            [sys.executable, "-c", code], capture_output=True, timeout=30, check=False
        )
    finally:
        server.shutdown()

    assert (proc.returncode == 0) is healthy, proc.stderr


@pytest.mark.parametrize(
    "overlays",
    [
        ("docker-compose.embedder.yml",),
        ("docker-compose.airgap.yml", "docker-compose.embedder.airgap.yml"),
    ],
    ids=["embedder", "airgap-embedder"],
)
def test_the_embedder_overlays_keep_core_apis_check(compose_services, overlays):
    """install.sh swaps in the embedder image whenever there is no LLM key.

    It is the core-api image plus sentence-transformers and the BGE weights,
    and core-api loads the model on the first embed, not at boot, so it answers
    /api/v1/health as soon as the slim image does. The overlays must leave the
    check, start_period included, as the base file sets it.
    """
    base = _check(compose_services())
    layered = compose_services(files=("docker-compose.yml", *overlays))

    assert "embedder" in layered["core-api"]["image"]
    assert _check(layered) == base
