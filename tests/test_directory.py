"""Validate the safe registry and controller app-directory projection."""

import json
import socket
import urllib.error
import urllib.request

import pytest

from hanix.directory import AppDirectoryServer, build_app_directory


def _records() -> tuple[bytes, bytes]:
    """Build a desired manifest and controller route snapshot with extra fields."""
    manifest = {
        "revision": "a" * 40,
        "applications": [
            {
                "instanceId": "portal",
                "appId": "hanix.portal",
                "title": "HaNix Portal",
                "description": "Operations portal",
                "icon": "/favicon.svg",
                "version": "1.0.0",
                "sourceRevision": "b" * 40,
                "specDigest": "c" * 64,
                "databasePassword": "must-not-leak",
            },
            {
                "instanceId": "offline",
                "appId": "hanix.offline",
                "title": "Offline app",
                "version": "1.0.0",
            },
        ],
    }
    routes = {
        "observedAt": 100.0,
        "routes": [
            {
                "instanceId": "portal",
                "domain": "portal.example.test",
                "generation": 7,
                "expiresAt": 130.0,
                "specDigest": "c" * 64,
                "address": "192.0.2.10",
                "port": 8080,
                "sso": {"authUrl": "private-config"},
            },
            {
                "instanceId": "offline",
                "domain": "offline.example.test",
                "generation": 2,
                "expiresAt": 99.0,
            },
        ],
    }
    return json.dumps(manifest).encode(), json.dumps(routes).encode()


def test_directory_contains_only_metadata_backed_by_a_fresh_active_route() -> None:
    """Exclude stale routes and all internal or secret-bearing metadata."""
    manifest, routes = _records()

    result = build_app_directory(manifest, routes, now=100.0)

    assert result["revision"] == "a" * 40
    assert result["observedAt"] == 100.0
    assert result["applications"] == [
        {
            "instanceId": "portal",
            "appId": "hanix.portal",
            "title": "HaNix Portal",
            "description": "Operations portal",
            "icon": "/favicon.svg",
            "version": "1.0.0",
            "sourceRevision": "b" * 40,
            "domain": "portal.example.test",
            "state": "healthy",
            "generation": 7,
        }
    ]
    assert "must-not-leak" not in json.dumps(result)
    assert "private-config" not in json.dumps(result)
    assert "192.0.2.10" not in json.dumps(result)


@pytest.mark.parametrize(
    ("manifest", "routes"),
    [(None, b"{}"), (b"{}", None), (b"not-json", b"{}"), (b"[]", b"[]")],
)
def test_missing_or_invalid_runtime_records_fail_closed(
    manifest: bytes | None, routes: bytes | None
) -> None:
    """Return no app records when either controller source is invalid."""
    assert build_app_directory(manifest, routes, now=100.0) == {
        "schemaVersion": 1,
        "revision": None,
        "applications": [],
    }


def test_stale_or_future_controller_route_snapshot_is_empty() -> None:
    """Avoid showing a route when controller reconciliation is stale or skewed."""
    manifest, routes = _records()
    stale = json.loads(routes)
    stale["observedAt"] = 69.0
    future = json.loads(routes)
    future["observedAt"] = 106.0

    for snapshot in (stale, future):
        result = build_app_directory(manifest, json.dumps(snapshot).encode(), now=100.0)
        assert result["applications"] == []


def test_directory_server_serves_only_versioned_json_endpoint() -> None:
    """Serve one versioned no-store endpoint and reject every other path."""
    manifest, routes = _records()
    expected = build_app_directory(manifest, routes, now=100.0)
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    server = AppDirectoryServer(f"127.0.0.1:{port}", lambda: expected)
    server.start()
    try:
        request = urllib.request.Request(f"http://127.0.0.1:{port}/v1/app-directory")
        with urllib.request.urlopen(request, timeout=2) as response:
            assert response.status == 200
            assert response.headers["Cache-Control"] == "no-store"
            assert response.headers["Content-Type"].startswith("application/json")
            assert json.loads(response.read()) == expected
        with pytest.raises(urllib.error.HTTPError) as error:
            urllib.request.urlopen(f"http://127.0.0.1:{port}/other", timeout=2)
        assert error.value.code == 404
    finally:
        server.close()


def test_directory_server_hides_projection_errors() -> None:
    """Return a generic unavailable response without exposing server errors."""
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]

    def fail() -> dict[str, object]:
        raise RuntimeError("private controller detail")

    server = AppDirectoryServer(f"127.0.0.1:{port}", fail)
    server.start()
    try:
        with pytest.raises(urllib.error.HTTPError) as error:
            urllib.request.urlopen(
                f"http://127.0.0.1:{port}/v1/app-directory", timeout=2
            )
        assert error.value.code == 503
        assert error.value.read() == b'{"error":"unavailable"}'
    finally:
        server.close()


def test_controller_operations_require_an_allowlisted_private_client() -> None:
    """Restrict move submission and status reads to exact private peers."""
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    submitted: list[dict[str, object]] = []
    server = AppDirectoryServer(
        f"127.0.0.1:{port}",
        lambda: {},
        lambda payload: submitted.append(payload) or {"state": "queued"},
        lambda _operation_id: {"state": "moving"},
        ("127.0.0.1",),
    )
    server.start()
    try:
        body = json.dumps({"confirmed": True}).encode()
        request = urllib.request.Request(
            f"http://127.0.0.1:{port}/v1/operations/move",
            data=body,
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(request, timeout=2) as response:
            assert response.status == 202
            assert json.loads(response.read()) == {"state": "queued"}
        assert submitted == [{"confirmed": True}]
        with urllib.request.urlopen(
            f"http://127.0.0.1:{port}/v1/operations/00000000-0000-0000-0000-000000000000",
            timeout=2,
        ) as response:
            assert json.loads(response.read()) == {"state": "moving"}
    finally:
        server.close()


@pytest.mark.parametrize("address", ["8.8.8.8", "192.168.2.1/24", "::1"])
def test_controller_operation_allowlist_rejects_non_private_ipv4(address: str) -> None:
    """Reject invalid and public allowlist entries before the listener starts."""
    with pytest.raises(ValueError):
        AppDirectoryServer("127.0.0.1:0", lambda: {}, allowed_clients=(address,))
