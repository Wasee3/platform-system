# ADR-0001: Separate system and application repositories

**Status:** Accepted · **Date:** 2026-08-17

## Context

`platform-infra` already separates cloud infrastructure from everything running
inside the cluster. The question here is whether what runs inside the cluster
should be one repository or two: Cilium, ArgoCD and the External Secrets
Operator alongside tenant workloads, or split.

One repository is simpler and is the common starting point.

## Decision

Two repositories.

- **`platform-system`** — CNI, ArgoCD, CRDs, operators. This repository.
- **`platform-apps`** — tenant workloads.

## Rationale

**Change rates differ by two orders of magnitude.** Cilium is bumped when a
release is worth taking, perhaps monthly. An image tag changes many times a day.
A single repository forces one review process onto both, and it will be wrong
for one of them: either the CNI gets rubber-stamped along with the deploy
traffic, or every deploy waits on someone qualified to review a CNI change.

**Blast radius differs just as sharply.** A bad Cilium values change takes out
cluster networking. A bad Deployment takes out one service in one namespace and
rolls back on its own. These deserve different sync policies, and sync policy is
set per Application — but the *defaults and expectations* are set by which
repository a change lands in.

**The enforcement is real, not conventional.** This is the part that a single
repository cannot reproduce. Two repositories mean two `AppProject`s:

| | `system` | `apps` |
|---|---|---|
| `sourceRepos` | this repo + pinned chart repos | `platform-apps` + named upstreams |
| `destinations` | all namespaces | `demo-guestbook`, `greenlight` |
| `clusterResourceWhitelist` | `*` | **empty** |
| prune | off | on |

An empty `clusterResourceWhitelist` means ArgoCD **rejects at sync time** any
manifest from `platform-apps` containing a `ClusterRole`, a
`CustomResourceDefinition`, a `ValidatingWebhookConfiguration`, a `Namespace`, or
a `PriorityClass`. Not flagged in review — refused by the API.

In a single repository that boundary can only be a directory convention plus a
CODEOWNERS rule, and CODEOWNERS is advisory: it requests a review, it does not
prevent a merge with an approval from someone who did not read carefully.

**`sourceRepos` closes the obvious hole.** Without it, a workload Application
could simply declare `project: system` and inherit cluster-admin-equivalent
permissions. Each entry added to the `apps` list is a deliberate widening — the
Argo CD examples repository is there for the guestbook sample, annotated with
its reasoning, and is acceptable only because that Application pins an exact
commit rather than a branch. Because the `system` project accepts manifests only from this
repository, that escalation requires a commit here, which requires review here.
`scripts/check-invariants.py` asserts that every Application under
`registrations/` uses the `apps` project, so the seam cannot be widened by
accident.

## Consequences

**Accepted cost.** A change spanning layers now needs coordinated pull requests.
Adding a controller that needs a new IAM role touches three repositories:
`platform-infra` for the role, `platform-system` for the Helm release,
`platform-apps` for anything consuming it. This is the real price and it is paid
on every genuinely new capability.

**Accepted cost.** Bootstrap is longer to explain. Someone new has to understand
three repositories before they understand the platform.

**Accepted cost.** Two CI pipelines, two sets of validation tooling.

**Benefit.** An app team cannot grant itself cluster-scoped permissions, and
does not need a platform engineer to deploy.

**Benefit.** The dangerous repository is small enough to review properly. This
one holds roughly thirty files, and every one of them matters.

## Revisit when

The `apps` project needs so many exceptions to `clusterResourceWhitelist` that
it stops being empty. That would mean tenants legitimately need cluster-scoped
resources, and the right answer then is a mechanism that grants them narrowly —
Crossplane compositions or an operator — rather than widening the project and
keeping the shape while losing the property.
