"""Read-only projection of registry metadata and fresh active routes."""

import ipaddress
import json
import re
import time
from collections.abc import Callable
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Thread
from typing import Any


def build_app_directory(
    manifest_raw: bytes | None, routes_raw: bytes | None, now: float | None = None
) -> dict[str, object]:
    """Return only registry metadata backed by a fresh controller route."""
    observed_now = time.time() if now is None else now
    try:
        manifest = json.loads(manifest_raw) if manifest_raw else None
        routes_record = json.loads(routes_raw) if routes_raw else None
    except (json.JSONDecodeError, UnicodeDecodeError, TypeError):
        manifest = None
        routes_record = None
    if not isinstance(manifest, dict) or not isinstance(routes_record, dict):
        return {"schemaVersion": 1, "revision": None, "applications": []}
    revision = manifest.get("revision")
    desired = manifest.get("applications")
    active_routes = routes_record.get("routes")
    routes_observed_at = routes_record.get("observedAt")
    if (
        not isinstance(revision, str)
        or not isinstance(desired, list)
        or not isinstance(active_routes, list)
    ):
        return {"schemaVersion": 1, "revision": None, "applications": []}
    if (
        not isinstance(routes_observed_at, (int, float))
        or isinstance(routes_observed_at, bool)
        or routes_observed_at > observed_now + 5
        or observed_now - routes_observed_at > 30
    ):
        return {"schemaVersion": 1, "revision": revision, "applications": []}

    routed: dict[str, dict[str, Any]] = {}
    for route in active_routes:
        if not isinstance(route, dict):
            continue
        instance = route.get("instanceId")
        domain = route.get("domain")
        expires_at = route.get("expiresAt")
        generation = route.get("generation")
        if (
            isinstance(instance, str)
            and isinstance(domain, str)
            and isinstance(expires_at, (int, float))
            and not isinstance(expires_at, bool)
            and expires_at > observed_now
            and isinstance(generation, int)
            and not isinstance(generation, bool)
            and generation > 0
        ):
            routed[instance] = route

    applications = []
    for app in desired:
        if not isinstance(app, dict):
            continue
        instance = app.get("instanceId")
        app_digest = app.get("specDigest")
        route = routed.get(instance) if isinstance(instance, str) else None
        if route is None:
            continue
        if not isinstance(app_digest, str) or route.get("specDigest") != app_digest:
            continue
        app_id = app.get("appId")
        title = app.get("title")
        description = app.get("description")
        icon = app.get("icon")
        version = app.get("version")
        if not all(
            isinstance(value, str) and value
            for value in (instance, app_id, title, version)
        ):
            continue
        record: dict[str, object] = {
            "instanceId": instance,
            "appId": app_id,
            "title": title,
            "version": version,
            "domain": route["domain"],
            "state": "healthy",
            "generation": route["generation"],
        }
        if isinstance(description, str):
            record["description"] = description
        if isinstance(icon, str):
            record["icon"] = icon
        source_revision = app.get("sourceRevision")
        if isinstance(source_revision, str):
            record["sourceRevision"] = source_revision
        applications.append(record)
    applications.sort(key=lambda app: str(app["instanceId"]))
    return {
        "schemaVersion": 1,
        "revision": revision,
        "observedAt": routes_observed_at,
        "applications": applications,
    }


class AppDirectoryServer:
    """Serve safe directory reads and allowlisted controller operations."""

    def __init__(
        self,
        address: str,
        snapshot: Callable[[], dict[str, object]],
        submit_move: Callable[[dict[str, object]], dict[str, object]] | None = None,
        get_operation: Callable[[str], dict[str, object] | None] | None = None,
        allowed_clients: tuple[str, ...] = (),
    ) -> None:
        """Bind the private socket and retain read/control callbacks."""
        self._snapshot = snapshot
        self._submit_move = submit_move
        self._get_operation = get_operation
        validated_clients = []
        for client in allowed_clients:
            try:
                address_value = ipaddress.ip_address(client)
            except ValueError as error:
                raise ValueError("control client must use an IP address") from error
            if address_value.version != 4 or not (
                address_value.is_private or address_value.is_loopback
            ):
                raise ValueError("control client must be private IPv4")
            validated_clients.append(str(address_value))
        self._allowed_clients = frozenset(validated_clients)
        owner = self

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self) -> None:  # noqa: N802
                operation_match = re.fullmatch(
                    r"/v1/operations/([0-9a-f-]{36})", self.path
                )
                if operation_match:
                    if (
                        owner._get_operation is None
                        or self.client_address[0] not in owner._allowed_clients
                    ):
                        self.send_error(404)
                        return
                    result = owner._get_operation(operation_match.group(1))
                    if result is None:
                        self.send_error(404)
                    else:
                        self._json(200, result)
                    return
                if self.path != "/v1/app-directory":
                    self.send_error(404)
                    return
                try:
                    payload = json.dumps(owner._snapshot(), sort_keys=True).encode()
                except Exception:
                    payload = b'{"error":"unavailable"}'
                    self.send_response(503)
                else:
                    self.send_response(200)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Cache-Control", "no-store")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

            def do_POST(self) -> None:  # noqa: N802
                if (
                    self.path != "/v1/operations/move"
                    or owner._submit_move is None
                    or self.client_address[0] not in owner._allowed_clients
                ):
                    self.send_error(404)
                    return
                try:
                    length = int(self.headers.get("Content-Length", "0"))
                    if length < 1 or length > 16_384:
                        raise ValueError("request body size is invalid")
                    payload = json.loads(self.rfile.read(length))
                    if not isinstance(payload, dict):
                        raise ValueError("request body must be an object")
                    result = owner._submit_move(payload)
                except (ValueError, json.JSONDecodeError) as error:
                    self._json(400, {"error": str(error)})
                except RuntimeError as error:
                    self._json(409, {"error": str(error)})
                except Exception:
                    self._json(503, {"error": "controller operation unavailable"})
                else:
                    self._json(202, result)

            def _json(self, status: int, value: dict[str, object]) -> None:
                payload = json.dumps(value, sort_keys=True).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Cache-Control", "no-store")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

            def log_message(self, format: str, *args: object) -> None:
                del format, args

        host, separator, port_text = address.rpartition(":")
        if not separator or not host or not port_text.isdigit():
            raise ValueError("directory bind must use IPv4 address:port")
        try:
            bind_ip = ipaddress.ip_address(host)
        except ValueError as error:
            raise ValueError("directory bind must use an IP address") from error
        if bind_ip.version != 4 or not (bind_ip.is_private or bind_ip.is_loopback):
            raise ValueError("directory bind must use a private IPv4 address")
        port = int(port_text)
        if not 1 <= port <= 65535:
            raise ValueError("directory bind port is invalid")
        self._server = ThreadingHTTPServer((host, port), Handler)
        self._server.daemon_threads = True
        self._thread = Thread(target=self._server.serve_forever, daemon=True)

    def start(self) -> None:
        """Start serving the read-only projection without blocking reconciliation."""
        self._thread.start()

    def close(self) -> None:
        """Stop accepting requests and close the private listening socket."""
        self._server.shutdown()
        self._server.server_close()
        self._thread.join(timeout=5)
