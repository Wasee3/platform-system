# platform-system

ArgoCD, Cilium, and the cluster-critical components everything else runs on.
GitOps for the layer where a mistake takes the cluster down rather than
degrading a service.

> **Read this first.** The default configuration brings up a working cluster
> with **no service mesh**. Cilium starts chained behind the AWS VPC CNI, which
> cannot do kube-proxy replacement, and Gateway API requires it. Turning the mesh
> on is a deliberate two-phase cutover —
> [ADR-0004](docs/adr/0004-cilium-two-phase-cutover.md). This is not an
> oversight; it is the only ordering that boots from an empty account without a
> manual step in the middle.

## Where this sits

```
┌──────────────────┐   ┌──────────────────┐   ┌──────────────────┐
│  platform-infra  │   │ platform-system  │   │  platform-apps   │
│                  │   │   (this repo)    │   │                  │
│  VPC, EKS, IAM   │   │  ArgoCD, Cilium  │   │  workloads       │
│  Karpenter IAM   │──▶│  Jaeger, ESO     │──▶│  (OTel demo)     │
│  SSM handoff     │SSM│  OTel Collector  │reg│  Astronomy Shop  │
│                  │   │                  │   │                  │
│  quarterly       │   │  monthly         │   │  hourly          │
│  blast: account  │   │  blast: cluster  │   │  blast: namespace│
└──────────────────┘   └──────────────────┘   └──────────────────┘
                          AppProject:            AppProject:
                          system                 apps
                          cluster-scoped OK      namespaced ONLY
```

Three repositories, split by change rate and blast radius. The reasoning, and
what it costs, is in [ADR-0001](docs/adr/0001-system-apps-repo-split.md).

## The part worth understanding

The split is not organisational tidiness. It is an enforcement boundary.

`platform-apps` is registered under an `AppProject` whose
`clusterResourceWhitelist` is **empty**. A tenant manifest containing a
`ClusterRole`, a CRD, or a `ValidatingWebhookConfiguration` is **rejected by
ArgoCD at sync time** — not flagged in review, refused by the API. The `system`
project holds the permissive settings, and its `sourceRepos` accepts manifests
only from this repository, which is behind CODEOWNERS.

In a single repository that boundary can only be a convention. Here it is a
five-line file, [`projects/apps.yaml`](projects/apps.yaml), and
`scripts/check-invariants.py` fails the build if anyone widens it.

The boundary has now forced a better design twice, which is the strongest thing
that can be said for it:

1. **Namespaces.** A `Namespace` is cluster-scoped, so `platform-apps` cannot
   create the namespace its own workloads run in. Tenant onboarding lands in
   [`system/tenants/`](system/tenants/) — a namespace plus its `ResourceQuota`,
   `LimitRange` and Pod Security labels, reviewed once, here.
2. **The telemetry pipeline.** The OpenTelemetry demo chart ships three
   ClusterRoles — for its bundled collector, Prometheus and Grafana. ArgoCD
   refuses them. A component with cluster-wide read access to every namespace's
   pod metadata is platform infrastructure, so the collector moved here and
   tenants send to it. [ADR-0005](docs/adr/0005-telemetry-pipeline-is-platform.md).

## What gets installed

| Wave | Component | Version | Notes |
|---|---|---|---|
| -200 | root Applications | — | app-of-apps roots |
| -100 | Gateway API CRDs | v1.6.1 | `ServerSideApply` required — they exceed the annotation size limit |
| -90 | Cilium | 1.20.0 | CNI; service mesh in phase 2 only. Prune disabled |
| -60 | ArgoCD | chart 10.3.3 (v3.5.1) | adopts the bootstrap install |
| -50 | External Secrets Operator | 2.9.0 | consumes the SSM handoff |
| -40 | `ClusterSecretStore` + `ExternalSecret`s | — | reads `/platform/dev/*` |
| -35 | Jaeger | 4.12.0 (v2.20.0) | all-in-one, in-memory. Not production |
| -30 | OpenTelemetry Collector | 0.170.0 | shared OTLP gateway; holds the cluster RBAC tenants may not |
| -20 | tenant namespaces | — | quota, limits, Pod Security. Prune off |
| 10 | `platform-apps` registration | — | under the restricted project |

Each wave is a hard dependency, not a preference —
[ADR-0002](docs/adr/0002-app-of-apps-sync-waves.md).

## Bootstrap

```bash
aws eks update-kubeconfig --name sandbox-dev --region me-central-1

# The one manual value: External Secrets' own role ARN. It cannot arrive
# through the handoff, because it is the component that reads the handoff.
terraform -chdir=../platform-infra/envs/dev output -raw external_secrets_role_arn
$EDITOR system/external-secrets/values/base.yaml

./bootstrap/bootstrap.sh
kubectl -n argocd get applications -w
```

Everything after that script is a git commit. Full walkthrough and failure modes:
[docs/bootstrap.md](docs/bootstrap.md).

## The handoff

`platform-infra` writes identifiers to SSM; External Secrets reads them and
projects them into Kubernetes. Neither repository touches the other's state.

```
platform-infra ─write─▶ /platform/dev/* ─read─▶ ESO ─▶ Secret ─▶ manifests
```

Exactly one value cannot travel this path: **External Secrets' own role ARN**,
since it is the reader. That is the single manual step above. Every bootstrap has
an irreducible seed; the goal is to have one, and to name it, rather than
discover it during an incident.

## Local checks

```bash
make check      # structural invariants — no network, fastest to fail
make render     # helm template every chart, kustomize build the handoff
make validate   # kubeconform over authored manifests and rendered output
make phase-diff # exactly what the phase 1 -> phase 2 cutover changes
```

`make check` asserts things a comment cannot enforce:

- no Application sourcing the Cilium chart has pruning enabled
- the `apps` project's `clusterResourceWhitelist` is empty
- every Application carries an explicit sync wave
- every Application references a project that exists
- everything under `registrations/` uses the restricted `apps` project
- the argo-cd chart version matches what `bootstrap.sh` installs

Each guards a failure that is otherwise **silent** — the cluster keeps working
and the property you believed you had is simply gone.

## Design decisions

- [ADR-0001](docs/adr/0001-system-apps-repo-split.md) — separate system and
  application repositories, and what the split actually enforces
- [ADR-0002](docs/adr/0002-app-of-apps-sync-waves.md) — app-of-apps with explicit
  sync waves, and the include glob that everyone gets wrong first
- [ADR-0003](docs/adr/0003-argocd-managing-its-own-cni.md) — ArgoCD reconciling
  the network it runs on, and why prune is the only unsafe operation
- [ADR-0004](docs/adr/0004-cilium-two-phase-cutover.md) — the two-phase Cilium
  cutover, why tunnel mode rather than ENI, and the node recycle procedure
- [ADR-0005](docs/adr/0005-telemetry-pipeline-is-platform.md) — why the
  OpenTelemetry Collector is a platform component and not part of the demo that
  ships it

## Status

Written and statically validated:

- all five charts render (182 objects), both kustomizations build
- 22/22 authored manifests pass `kubeconform -strict` against real CRD schemas,
  nothing skipped
- 154/154 schema-known objects in the rendered output valid, 0 invalid
- all 7 structural invariants hold, and each was verified to actually fail when
  violated

**Not applied to a cluster** — that needs `platform-infra` applied first, which
costs roughly $73/month for the EKS control plane before any node capacity. Every
claim above is static; nothing here has been observed running.

### Blocker: there is nowhere for tenant workloads to run

The only capacity in `platform-infra/envs/dev` is the system node group —
2 x m6i.large, tainted `CriticalAddonsOnly`, sized for platform controllers.
Nothing in `platform-apps` tolerates that taint, and the **Karpenter controller
is not installed** (only its IAM exists, in `platform-infra`).

For the guestbook this was one Pending pod. For the Astronomy Shop it is a hard
blocker: 26 containers asking for **2.6 CPU and 3.2 GiB** of requests, with no
node they are permitted to land on. Installing Karpenter — the Helm release plus
a `NodePool` and `EC2NodeClass`, consuming the IAM and SQS queue `platform-infra`
already publishes to SSM — is the next thing this repo needs.

Also not here, and not blocking: cert-manager, Kyverno, Prometheus, Grafana,
Loki, and the AWS Load Balancer Controller.

`platform-apps` holds the OpenTelemetry Astronomy Shop, sourced from the upstream
Helm chart at a pinned version with every bundled backend disabled. It needs
nothing from the service mesh, so it is deployable on a phase-1 cluster — once
there is capacity for it.
