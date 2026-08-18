# ADR-0005: The telemetry pipeline is a platform component

**Status:** Accepted · **Date:** 2026-08-18

## Context

`platform-apps` deploys the OpenTelemetry Astronomy Shop, the reference demo for
distributed tracing. Its Helm chart bundles a complete observability stack:
an OpenTelemetry Collector, Jaeger, Prometheus, Grafana and OpenSearch.

Deploying it unchanged from the tenant repository fails. Rendered with defaults
the chart produces **three ClusterRoles and three ClusterRoleBindings**:

```
grafana-clusterrole    dashboard sidecar, discovers ConfigMaps cluster-wide
otel-collector         k8sattributes processor, reads pods and namespaces
prometheus             Kubernetes service discovery
```

The `apps` AppProject has an empty `clusterResourceWhitelist` (ADR-0001), so
ArgoCD rejects all six at sync time and the Application fails.

## Decision

The rejection is correct and is not worked around. The telemetry pipeline moves
into `platform-system`:

- **`system/otel-collector`** (wave -30) — the shared OTLP gateway, with the
  ClusterRole its `k8sattributes` processor needs
- **`system/jaeger`** (wave -35) — the trace backend

`platform-apps` disables every bundled backend and points
`OTEL_COLLECTOR_NAME` at
`otel-collector-opentelemetry-collector.platform-observability.svc.cluster.local`.
With the backends off the chart renders 52 objects and **zero** cluster-scoped
resources, which fits the tenant project cleanly.

## Rationale

**Cluster-wide read access to pod metadata is not a tenant capability.** The
`k8sattributes` processor exists to turn an IP address into a workload name, and
it does that by reading pods, namespaces and nodes across every namespace. A
tenant that can create that ClusterRole can read the metadata of every other
tenant's workloads. The boundary caught precisely the thing it exists to catch.

**A shared gateway is the right shape anyway.** Letting every tenant ship its own
collector means N collectors with N configurations, N sets of cluster RBAC, and
no single place to add sampling, redaction or a new backend. One gateway that
tenants send OTLP to is both safer and less work.

**This is the second time the boundary has forced a better design.** The first
was namespaces: `platform-apps` cannot create the namespace its own workloads run
in, so tenant onboarding — with its quota and Pod Security level — became a
platform review. Both are cases where the constraint produced the arrangement a
platform team would have chosen deliberately.

## Consequences

**Accepted cost.** The demo is no longer self-contained. Someone reading the
upstream chart's documentation and expecting `helm install` behaviour will find
five components missing and a values file explaining where they went.

**Accepted cost.** The `frontend-proxy` still carries `GRAFANA_HOST` and
`JAEGER_HOST` env vars pointing at the now-absent in-namespace services, so its
`/grafana` and `/jaeger` shortcuts return 502. Repointing them at the platform
Jaeger needs a cross-namespace NetworkPolicy allowance that does not exist yet.
The honest position is that the shortcut is broken and Jaeger is reached
directly; pretending otherwise would be worse.

**Accepted cost.** Prometheus and Grafana are simply not installed. Metrics and
logs pipelines are declared in the collector config with empty exporter lists —
dropped explicitly, rather than exported at a backend that does not exist and
filling the logs with retry errors.

**Benefit.** One place to configure sampling, redaction and backends for every
tenant.

**Benefit.** No tenant holds cluster-wide RBAC.

## Known limitation of what was installed

Jaeger runs **all-in-one with in-memory storage**. Collector, query and storage
live in one pod, and every trace is lost when it restarts. That is the right
trade for demonstrating a pipeline and the wrong one the moment anybody depends
on a trace older than the current pod. Production needs the distributed topology
with Cassandra or Elasticsearch behind it — a real capacity decision, not a
values flip.
