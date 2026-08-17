# ADR-0002: App-of-apps with explicit sync waves

**Status:** Accepted · **Date:** 2026-08-17

## Context

Six Applications have to reach the cluster in a specific order. ArgoCD offers
several ways to express this: sync waves, `ApplicationSet` with generators,
sync phases with hooks, or nothing at all in the hope that retries converge.

"Retries eventually converge" is the tempting option, because ArgoCD does retry
and it often does converge. It is also how bootstraps come to take forty minutes
and fail differently every time.

## Decision

A root Application per source directory, with an explicit
`argocd.argoproj.io/sync-wave` on every child. Waves are negative, spaced by
tens, so a component can be inserted between two others without renumbering.

| Wave | Component | Dependency |
|---|---|---|
| -200 | `root-system`, `root-registrations` | the roots themselves |
| -100 | Gateway API CRDs | Cilium's Gateway controller watches these at startup |
| -90 | Cilium | nothing schedules without a CNI |
| -60 | ArgoCD | adopts the imperative bootstrap install |
| -50 | External Secrets Operator | its CRDs precede any `ExternalSecret` |
| -40 | handoff (`ClusterSecretStore`, `ExternalSecret`s) | needs those CRDs |
| 10 | `platform-apps` registration | workloads come last |

## Rationale

**These are hard dependencies, not preferences.** Each ordering above has a
concrete failure if violated:

- CRDs after Cilium — the Gateway API controller logs a missing-resource error
  and backs off; the `GatewayClass` never reports `Accepted`, and nothing
  indicates why.
- Anything before Cilium — pods stay `Pending` with no CNI, and the Application
  reports `Progressing` until it times out.
- `ClusterSecretStore` before the ESO CRDs — the sync fails with
  `no matches for kind "ClusterSecretStore"`, and ArgoCD retries the whole
  Application rather than the one resource, so the failure repeats on a backoff.

**Waves make the dependency reviewable.** The number is in the manifest next to
the thing it orders. An `ApplicationSet` with a list generator would put the
ordering in a different file from the component, and hooks would put it in
annotations that only run at sync time.

**Explicit beats defaulted.** An Application with no wave annotation lands in
wave 0 — after Cilium, before the registration, which is coincidentally
reasonable and therefore dangerous. `scripts/check-invariants.py` requires the
annotation so the author has to decide rather than inherit.

**Two roots, not one.** `system/` holds per-component directories with values
files alongside Applications; `registrations/` holds flat Application manifests.
One root would need an include glob covering both shapes — expressible, and
unreadable. Two roots each with a simple `directory` spec is clearer.

## The include glob

`root-system` uses `directory.include: '*/app.yaml'`. Without it ArgoCD
recurses into `system/cilium/values/` and tries to apply Helm values as
Kubernetes objects, failing on every one with an unhelpful message about a
missing `kind`. This is the single most common way an app-of-apps repository
breaks on first sync.

## Consequences

**Accepted cost.** Bootstrap is serialised. Components that could install
concurrently do not, and a full bring-up is slower than the theoretical minimum.

**Accepted cost.** A wave number is a global fact spread across files. Inserting
something between waves -90 and -60 means picking -70 and knowing why.

**Benefit.** Bootstrap is deterministic. The same order every time, which means a
failure at a given wave is diagnosable rather than a race.

**Benefit.** `bootstrap.sh` can print the expected sequence, so an operator
watching `kubectl get applications -w` knows whether it is progressing or stuck.
