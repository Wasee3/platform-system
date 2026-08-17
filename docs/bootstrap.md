# Bootstrap

Bringing a cluster from "EKS exists" to "ArgoCD is reconciling this repository".

## Prerequisites

- `platform-infra/envs/dev` applied, with `enable_vpc_cni_addon = true` and
  `enable_kube_proxy_addon = true` (the defaults — see
  [ADR-0004](adr/0004-cilium-two-phase-cutover.md))
- `kubectl` pointed at the cluster
- `helm` 3.x

## The one manual value

External Secrets projects every other AWS identity into the cluster. Its own
cannot arrive that way — it is the component doing the reading. So it is set by
hand, once:

```bash
terraform -chdir=../platform-infra/envs/dev output -raw external_secrets_role_arn
```

Put that in `system/external-secrets/values/base.yaml`, replacing the
`arn:aws:iam::000000000000:...` placeholder, and commit it. The ARN is not a
secret — it is an identifier that is useless without the OIDC trust relationship
behind it.

`bootstrap.sh` warns if the placeholder is still present and continues anyway:
ArgoCD and Cilium install fine without it, and only External Secrets fails.

## Run it

```bash
./bootstrap/bootstrap.sh
```

What it does, in order:

1. Preflight — `kubectl`, `helm`, a reachable cluster, placeholder warnings
2. Creates the `argocd` namespace
3. Renders ArgoCD from **the same chart and values** that
   `system/argocd/app.yaml` uses, and applies it twice
4. Waits for `argocd-server` and `argocd-repo-server`
5. Applies `projects/` — both AppProjects
6. Applies `bootstrap/root-app.yaml` — the two roots

Then it stops. Everything after is a git commit.

### Why the chart, and not upstream `install.yaml`

If the seed install and the self-managing Application render different manifests,
ArgoCD's first self-reconcile rewrites its own Deployment and restarts mid-sync.
It recovers, but it looks alarming and is entirely avoidable by installing from
the same source. `scripts/check-invariants.py` asserts the two versions match.

### Why it applies twice

The first pass installs the `Application` and `AppProject` CRDs. Custom resources
in the same manifest set fail on that pass because their types do not exist yet.
The second pass, after `kubectl wait --for=condition=Established`, succeeds. This
is why the first `kubectl apply` is followed by `|| true`.

### Why projects before roots

`bootstrap/root-app.yaml` declares `project: system`. An Application referencing
a project that does not exist is rejected outright. The ordering is forced, not
stylistic.

## Watching it converge

```bash
kubectl -n argocd get applications -w
```

Expected order:

```
-200  root-system, root-registrations
-100  gateway-api-crds
 -90  cilium
 -60  argocd            adopts the install bootstrap.sh just made
 -50  external-secrets
 -40  handoff
  10  platform-apps     Missing until that repo exists — expected
```

Access:

```bash
kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' | base64 -d; echo
kubectl -n argocd port-forward svc/argocd-server 8080:80
```

There is no ingress deliberately — until the mesh is up there is no Gateway to
put it behind, and exposing an unauthenticated ArgoCD is worse than a
port-forward.

## Failure modes

**`gateway-api-crds` fails with `metadata.annotations: Too long`**
`ServerSideApply=true` is missing from its `syncOptions`. The Gateway API CRDs
carry OpenAPI schemas exceeding the 262144-byte limit on the annotation that a
client-side apply writes.

**`cilium` syncs but nodes stay `NotReady`**
Check that the VPC CNI is still installed — in phase 1 it is doing the actual
networking. `kubectl -n kube-system get ds aws-node` must exist. If it is gone,
`platform-infra` was applied with `enable_vpc_cni_addon = false` ahead of the
cutover.

**Applications report `ComparisonError: rpc error ... helm template failed`**
Usually the repo server OOMing while rendering. Raise `repoServer.resources.limits.memory`
in `system/argocd/values/base.yaml`.

**Everything is `OutOfSync` on Helm values that look correct**
A multi-source Application is missing the source with `ref: values`, so
`$values/...` paths resolve to nothing and the chart installs with its defaults.
`make check` catches this.

**`handoff` fails with `no matches for kind "ClusterSecretStore"`**
The ESO CRDs are not established yet. It is at a later wave than
`external-secrets` for this reason; if it persists, `external-secrets` itself is
unhealthy.

**`ExternalSecret` reports `SecretSyncedError`**
Either the role ARN placeholder was never replaced, or the IAM trust policy does
not name `system:serviceaccount:external-secrets:external-secrets`. Check
`platform-infra/envs/dev/main.tf`, the `external_secrets_irsa` module block.

**`platform-apps` reports `Missing`**
Correct. That repository does not exist yet.

## After bootstrap

The cluster is running with L3/L4 policy and Hubble flow observability, and **no
service mesh**. To get Gateway API and GAMMA, follow the cutover in
[ADR-0004](adr/0004-cilium-two-phase-cutover.md).
