#!/usr/bin/env bash
#
# The irreducible seed.
#
# Installs ArgoCD, then hands it the two root Applications and gets out of the
# way. Everything after this runs is a git commit.
#
# Run once per cluster. Re-running is safe (server-side apply, idempotent), but
# it should never be part of a routine workflow — if this script is being run to
# fix something, the thing to fix is why ArgoCD stopped managing itself.
#
#   ./bootstrap/bootstrap.sh
#
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

ARGOCD_CHART_VERSION="10.3.3"   # must match system/argocd/app.yaml
ARGOCD_NAMESPACE="argocd"
ARGOCD_VALUES="${REPO_ROOT}/system/argocd/values/base.yaml"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!! \033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mxx \033[0m %s\n' "$*" >&2; exit 1; }

# --- Preflight ------------------------------------------------------------

for bin in kubectl helm; do
  command -v "$bin" >/dev/null 2>&1 || die "$bin not found in PATH"
done

kubectl cluster-info >/dev/null 2>&1 \
  || die "no reachable cluster. Run: aws eks update-kubeconfig --name <cluster> --region <region>"

log "Target cluster: $(kubectl config current-context)"

# The seed value that cannot come through the handoff — see
# system/external-secrets/values/base.yaml. Fail here rather than let External
# Secrets install and then fail to authenticate with an opaque AWS error.
if grep -q '000000000000' "${REPO_ROOT}/system/external-secrets/values/base.yaml"; then
  warn "external-secrets role ARN is still the placeholder."
  warn "Set it from: terraform -chdir=../platform-infra/envs/dev output -raw external_secrets_role_arn"
  warn "Continuing — ArgoCD will install, but External Secrets will not authenticate."
fi

# Cilium's phase-2 values carry a placeholder API endpoint. Harmless in phase 1
# (that file is not referenced yet), fatal the moment it is.
if grep -q 'REPLACE-ME' "${REPO_ROOT}/system/cilium/values/dev-phase2.yaml"; then
  warn "cilium dev-phase2.yaml still has a placeholder k8sServiceHost."
  warn "Irrelevant until the phase-2 cutover; see docs/adr/0004-cilium-two-phase-cutover.md"
fi

# --- ArgoCD ---------------------------------------------------------------

log "Adding the argo helm repository"
helm repo add argo https://argoproj.github.io/argo-helm >/dev/null
helm repo update argo >/dev/null

log "Creating namespace ${ARGOCD_NAMESPACE}"
kubectl create namespace "${ARGOCD_NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -

# Rendered from the SAME chart and values that system/argocd/app.yaml uses.
# This matters: if the seed install and the self-managing Application produce
# different manifests, ArgoCD's first self-reconcile rewrites its own
# Deployment and restarts mid-sync for no reason.
log "Rendering ArgoCD ${ARGOCD_CHART_VERSION}"
render() {
  helm template argocd argo/argo-cd \
    --version "${ARGOCD_CHART_VERSION}" \
    --namespace "${ARGOCD_NAMESPACE}" \
    --values "${ARGOCD_VALUES}"
}

# Applied twice by design. The first pass installs the CRDs; custom resources in
# the same manifest set fail on that pass because their types do not exist yet.
# The second pass, after the API server has served the new types, succeeds.
log "Applying ArgoCD (pass 1 of 2 — establishes CRDs)"
render | kubectl apply --server-side --force-conflicts -f - || true

log "Waiting for CRDs to be established"
kubectl wait --for=condition=Established --timeout=120s \
  crd/applications.argoproj.io \
  crd/appprojects.argoproj.io

log "Applying ArgoCD (pass 2 of 2)"
render | kubectl apply --server-side --force-conflicts -f -

log "Waiting for ArgoCD to become available"
kubectl -n "${ARGOCD_NAMESPACE}" rollout status deploy/argocd-server --timeout=300s
kubectl -n "${ARGOCD_NAMESPACE}" rollout status deploy/argocd-repo-server --timeout=300s

# --- Projects, then roots -------------------------------------------------

# Order is forced: root-app.yaml declares `project: system`, and an Application
# referencing a non-existent project is rejected outright.
log "Applying AppProjects"
kubectl apply -f "${REPO_ROOT}/projects/"

log "Applying root Applications"
kubectl apply -f "${REPO_ROOT}/bootstrap/root-app.yaml"

# --- Done -----------------------------------------------------------------

cat <<EOF

$(log "Bootstrap complete.")

ArgoCD is now managing itself and reconciling this repository.

  Watch it converge:
    kubectl -n argocd get applications -w

  Initial admin password:
    kubectl -n argocd get secret argocd-initial-admin-secret \\
      -o jsonpath='{.data.password}' | base64 -d; echo

  Open the UI (no ingress by design — see system/argocd/values/base.yaml):
    kubectl -n argocd port-forward svc/argocd-server 8080:80

Expected order of appearance, by sync wave:
  -200  root-system, root-registrations
  -100  gateway-api-crds
   -90  cilium
   -60  argocd            (adopts the install this script just made)
   -50  external-secrets
   -40  handoff
    10  platform-apps     (Missing until the platform-apps repo exists)

Phase 1 leaves you with a working cluster and NO service mesh. Gateway API is
off until the cutover in docs/adr/0004-cilium-two-phase-cutover.md.
EOF
