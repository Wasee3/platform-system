# ADR-0004: Two-phase Cilium cutover

**Status:** Accepted · **Date:** 2026-08-17

## Context

The target is Cilium as the sole CNI with `kubeProxyReplacement` enabled, which
is what Gateway API and GAMMA require. Three facts prevent reaching it in one
step:

1. **`platform-infra` ADR-0004** — a node with no CNI never reaches `Ready`, so
   the managed node group creation times out. EKS must bootstrap on the VPC CNI.
2. **Gateway API and GAMMA require `kubeProxyReplacement=true`**, which requires
   the EKS `kube-proxy` addon to be removed.
3. **With kube-proxy gone, Cilium needs `k8sServiceHost`/`k8sServicePort`** to
   reach the API server — it cannot use the `kubernetes.default` ClusterIP,
   because that ClusterIP is a service Cilium has not programmed yet.

There is also a constraint on the starting position: Cilium's own AWS chaining
guide lists **Layer 7 Policy as unsupported in `aws-cni` chaining mode**. So
phase 1 cannot deliver L7 policy either, no matter how it is configured.

## Decision

Two phases, expressed as two values files, cut over deliberately.

| | Phase 1 | Phase 2 |
|---|---|---|
| `platform-infra` `enable_vpc_cni_addon` | `true` | `false` |
| `platform-infra` `enable_kube_proxy_addon` | `true` | `false` |
| `cni.chainingMode` | `aws-cni` | unset |
| `cni.exclusive` | `false` | `true` |
| `kubeProxyReplacement` | `false` | `true` |
| `routingMode` | `native` | `tunnel` (VXLAN) |
| `gatewayAPI.enabled` | `false` | `true` |
| L3/L4 policy + Hubble flows | yes | yes |
| **L7 policy** | **no** (chaining limitation) | yes |
| **Service mesh** | **no** | yes |

The cutover is a one-line change to `valueFiles` in `system/cilium/app.yaml`,
paired with a `platform-infra` change — a reviewable commit in each repository,
not a runbook of Helm flags.

## Why tunnel mode in phase 2, not ENI

ENI mode gives pods routable VPC addresses and is the more production-shaped
choice. It requires Cilium to create and attach ENIs, which needs EC2
permissions on the node or operator identity.

`platform-infra` attaches `AmazonEKS_CNI_Policy` to the node role **only when
`enable_vpc_cni_addon` is true**. Phase 2 sets that to false, dropping exactly
the permissions ENI mode needs. Adopting ENI mode therefore requires a
coordinated IAM change in `platform-infra` first — it is not a values-file edit.

VXLAN needs no AWS permissions and no VPC address per pod. It costs ~50 bytes of
encapsulation per packet and means pods are not directly addressable from
elsewhere in the VPC. Neither matters for this platform, so tunnel mode is the
starting point and ENI mode is a later, deliberate migration.

## The cutover procedure

Ordering is what makes this non-disruptive. Steps 4–6 are the delicate part.

1. **Verify phase 1 is healthy.** `cilium status` reports all agents ready;
   Hubble shows flows.
2. **Set `k8sServiceHost`** in `system/cilium/values/dev-phase2.yaml` from
   `terraform -chdir=envs/dev output -raw cluster_endpoint`, stripping `https://`.
3. **Confirm `PodDisruptionBudget`s exist** for anything that matters. Step 6
   drains nodes; without PDBs it drains them faster than replacements schedule.
4. **In `platform-infra`:** set `enable_vpc_cni_addon = false` and
   `enable_kube_proxy_addon = false`, then apply. The addons are removed.
   Running pods keep their existing networking — the eBPF programs and routes
   already installed do not disappear when the DaemonSet does.
5. **In this repo:** swap `dev-phase1.yaml` for `dev-phase2.yaml` in
   `system/cilium/app.yaml` and merge. ArgoCD rolls the Cilium DaemonSet with
   the new configuration.
6. **Recycle nodes one at a time.** `kubectl drain` a node, let Karpenter or the
   node group replace it, wait for the replacement to be `Ready` and for
   `cilium status` to show the new agent healthy, then move to the next. New
   nodes come up Cilium-only with no VPC CNI config on disk.

Step 6 is the whole reason this is zero-downtime. Doing it in parallel, or
letting the node group roll all nodes at once, is what turns this into an
outage. Same shape as the Flannel → Cilium migration this architecture is
modelled on: the ordering is the technique, not the tooling.

## Verification after cutover

```bash
cilium status --verbose | grep -E 'KubeProxyReplacement|Routing'
#   KubeProxyReplacement:   True
#   Routing:                Network: Tunnel [vxlan]

kubectl get gatewayclass cilium -o jsonpath='{.status.conditions[?(@.type=="Accepted")].status}'
#   True

kubectl -n kube-system get ds aws-node kube-proxy 2>&1
#   Error from server (NotFound) — both gone
```

## Rollback

Reverse steps 5 and 4, then recycle nodes again. Rollback is not instant and not
free: nodes must be recycled a second time, and any `Gateway` or `HTTPRoute`
created while phase 2 was live stops being programmed. Treat the cutover as a
forward-only change scheduled in a window, not as something to try on a Friday.

## Consequences

**Accepted cost.** The default state of this repository is a cluster with no
service mesh. Anyone cloning it and expecting Gateway API to work on first sync
will be confused, which is why it is stated at the top of the README rather than
only here.

**Accepted cost.** Phase 1 has no L7 policy. The HTTP-aware rules that make
`CiliumNetworkPolicy` interesting are a phase 2 capability.

**Benefit.** `terraform apply` on an empty account produces a working cluster
with no manual step in the middle — the property that makes this demonstrable.

**Benefit.** The circular dependency is documented rather than discovered. It is
not obvious from either project's documentation, and diagnosing it from a node
group timeout costs a working day.
