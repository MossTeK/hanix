# HaNix interface sketch

This document records the initial public concepts for the core package. They
are versioned proposals until the implementation tasks validate them; the
portal is not a dependency.

## CLI

The `hanix` command emits human-readable summaries by default and supports a
machine-readable JSON mode. Commands return zero only when the requested
operation completed or produced a valid plan; invalid input, unavailable
dependencies, authorization failures, and uncertain remote outcomes return a
non-zero status without claiming activation.

| Command | Input and output | Privilege and failure behavior |
| --- | --- | --- |
| `fleet init` | Destination and pinned inputs; creates a fleet template | Administrator filesystem access; refuses non-empty destinations |
| `node plan` | Node descriptor and hardware profile; prints evaluated changes | Read-only; evaluation errors identify the invalid descriptor |
| `node enroll` | Target, profile, and explicit authorization; writes a node declaration | Root/installer boundary; never embeds private credentials |
| `deploy plan` | Immutable fleet revision and target; prints staged closure and generation | Read-only remote evaluation/build; network and build errors are explicit |
| `deploy apply` | Previously planned immutable artifact and target | Administrator/root boundary; activates only the exact staged generation |
| `status` | Optional node/application filters; prints observed state | Read-only; stale or unknown state is reported as unknown |

## Daemon roles

The node agent is supervised by systemd, reports local facts and systemd state,
and applies only authorized assignments. A controller is elected separately
from etcd's Raft leader, reads desired and observed state, and writes bounded,
auditable assignments. Neither daemon requires the portal or application
database to start.

## Read-only application directory

The controller may expose `GET /v1/app-directory` on an explicitly configured
private IPv4 listener. The listener is optional, must bind to a private or
loopback address, and must be restricted by the fleet firewall to its approved
Portal consumers; it must not be routed through public ingress. The response
contains registry identity/display metadata only for applications with a
currently unexpired route published by the controller. It omits node addresses,
ports, raw runtime records and secret-bearing fields. An expired or missing
route is omitted, and an unavailable controller projection returns `503` rather
than a stale success. Portal still enforces each user's application grants
before returning records to a browser.

## Private operator move API

The same private listener may expose `POST /v1/operations/move` and
`GET /v1/operations/{operationId}` only when exact private IPv4 clients are
configured. Fleet firewall rules must restrict the listener to Portal server
nodes; the API must never be routed through public ingress. A move request
contains a UUID `operationId`, `instanceId`, eligible `targetNode`, the
authenticated `requestedBy` identity, and `confirmed: true`. The controller
validates the accepted manifest and target observations, then queues the
one-shot request only under its leadership lease. It uses the existing fenced
release and assignment path and never starts or stops units directly. The
response is a safe operation record with `queued`, `waiting`, `moving`,
`activating`, `succeeded` or `failed` state and may include a bounded reason,
target node, and generation. Operation reads return `404` when missing or when
the caller is outside the configured allowlist. Requests have a short lease
and expired requests fail visibly.

## Application record

An application record is a versioned typed declaration containing an instance
identifier, lifecycle and eligibility policy, required systemd units, ports and
readiness checks, resource requirements, dependencies, storage/provider needs,
ingress/VIP policy, and supported SSO capabilities. Unsupported capabilities
are explicit; secrets are references to an out-of-band mechanism and never
values in the record.

## Error model

Errors are categorized as `invalid_input`, `unauthorized`, `unavailable`,
`conflict`, `build_failed`, `activation_failed`, or `uncertain`. Every error
has an operation identifier and safe context suitable for logs; secrets are
redacted. `uncertain` is terminal for the current operation until authoritative
state is inspected, so a timeout never implies that a deployment or ownership
change did not happen.

Stable surface: command names, exit semantics, record categories, and the
separation between agent and controller. Private surface: Python module names,
serialized etcd keys, internal event formats, and controller election details.

## Storage provider boundary

Core consumes provider status and ownership verification through a typed
boundary. Local and ephemeral volumes work without a storage application; shared
and external volumes remain blocked until their declared provider is available
and ownership safety is verified. ZFS and NFS implementation details belong to
provider applications, not the scheduler core.
