# ADR-0003: ArgoCD manages the CNI it runs on

**Status:** Accepted · **Date:** 2026-08-17

## Context

ArgoCD's pods communicate over the pod network. Cilium provides that network.
Putting Cilium under ArgoCD management therefore creates a loop: the thing being
reconciled is a dependency of the thing doing the reconciling.

The alternative is to install Cilium out of band — `helm install` from a runbook
or from Terraform's Helm provider — and leave it outside GitOps entirely. Plenty
of teams do exactly that, precisely to avoid this loop.

## Decision

Cilium is managed by ArgoCD, with two mitigations that are asserted by a test
rather than documented as a convention:

1. `syncPolicy.automated.prune: false`, and no `Prune=true` in `syncOptions`.
2. `scripts/check-invariants.py` fails the build if either is violated.

## Rationale

**The loop is survivable; drift is not.** The failure this ADR guards against is
dramatic and rare. The failure that out-of-band installation guarantees is mild
and constant: nobody knows what Cilium values are actually applied, upgrades
happen by whoever last ran Helm, and the cluster's most important component is
the one piece not described in git.

**`selfHeal` is the reason to do this at all.** A hand-edited Cilium DaemonSet on
a Friday afternoon should not survive the weekend. Without ArgoCD watching it,
that edit is invisible until it causes an incident months later.

**Prune is the only genuinely unsafe operation.** ArgoCD updating the Cilium
DaemonSet is a rolling restart of the agent — disruptive to in-flight connections
for a moment, then fine. ArgoCD *deleting* it removes the CNI from every node.
Pods do not immediately lose networking (existing eBPF programs persist), but no
new pod can be networked, and the recovery path — `helm install` against a
cluster whose pods cannot reach each other — is genuinely difficult.

So the mitigation is narrow and precise: allow reconciliation, forbid deletion.

**Why an executable check rather than a comment.** A comment saying "do not
enable prune here" is read once, by the person who writes it. Six months later
someone standardising sync policies across the repo will flip it, everything will
keep working, and the protection is gone with no signal. The check turns that
into a failed build.

## What is deliberately not done

**No `ignoreDifferences` on the DaemonSet spec.** It would suppress genuine drift
alongside the noise, which defeats `selfHeal`.

**No separate ArgoCD instance for system components.** A second control plane to
manage the first is a real pattern at scale, and here it would be more moving
parts than the problem justifies.

**Cilium is not excluded from `selfHeal`.** The whole value is drift correction.
Turning it off leaves an Application that reports status and does nothing.

## Consequences

**Accepted cost.** A malformed Cilium values commit can degrade cluster
networking within one reconcile loop, with no human approval step. Mitigated by
CODEOWNERS on `system/cilium/`, and by CI rendering the chart on every pull
request so a values error surfaces before merge rather than after.

**Accepted cost.** Removing Cilium is deliberately awkward. Deleting the
Application leaves the DaemonSet running, and cleanup is manual. That is the
intended asymmetry.

**Benefit.** The CNI configuration is in git, versioned, diffable, and reviewed
like everything else.

**Benefit.** The phase 1 → phase 2 cutover (ADR-0004) becomes a reviewable
one-line change to `valueFiles` rather than a runbook of Helm flags.

## Related

The same reasoning applies to ArgoCD's own Application, `system/argocd/app.yaml`
— it reconciles the Deployment it is running in. Prune is off there for the same
reason, with an additional `ignoreDifferences` on `argocd-secret`, whose signing
key the server rotates itself.
