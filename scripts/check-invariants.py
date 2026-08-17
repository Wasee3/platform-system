#!/usr/bin/env python3
"""Structural invariants for platform-system.

These are not style checks. Each one guards a failure mode that is silent —
the cluster keeps working and the property you believed you had is simply gone.
A comment cannot catch a regression; this can.

    ./scripts/check-invariants.py
"""

from __future__ import annotations

import sys
from pathlib import Path

import yaml

REPO = Path(__file__).resolve().parent.parent

# Kept in step with bootstrap/bootstrap.sh. The seed install and the
# self-managing Application must render from the same chart version, or ArgoCD's
# first self-reconcile rewrites its own Deployment.
ARGOCD_CHART_VERSION = "10.3.3"

failures: list[str] = []
checks_run = 0


def fail(check: str, detail: str) -> None:
    failures.append(f"{check}: {detail}")


def load_docs(path: Path) -> list[dict]:
    try:
        with path.open() as fh:
            return [d for d in yaml.safe_load_all(fh) if isinstance(d, dict)]
    except yaml.YAMLError as exc:
        fail("yaml", f"{path.relative_to(REPO)} is not valid YAML: {exc}")
        return []


def manifests() -> list[tuple[Path, dict]]:
    """Every Kubernetes manifest in the repo, excluding Helm values files."""
    out = []
    for path in sorted(REPO.rglob("*.yaml")):
        rel = path.relative_to(REPO)
        # values/ holds Helm input, not Kubernetes objects.
        if "values" in rel.parts:
            continue
        # .render/ is chart output, not repo source — checking it would assert
        # invariants against upstream charts we do not author.
        if rel.parts[0] in {".github", "docs", ".render"}:
            continue
        for doc in load_docs(path):
            out.append((path, doc))
    return out


ALL = manifests()
APPS = [(p, d) for p, d in ALL if d.get("kind") == "Application"]
PROJECTS = [(p, d) for p, d in ALL if d.get("kind") == "AppProject"]


def sources_of(app: dict) -> list[dict]:
    spec = app.get("spec", {})
    if "sources" in spec:
        return spec["sources"] or []
    return [spec["source"]] if "source" in spec else []


def check(fn):
    global checks_run
    checks_run += 1
    fn()
    return fn


# --------------------------------------------------------------------------


@check
def cilium_is_never_pruned() -> None:
    """ArgoCD runs on the network Cilium provides.

    A prune that removes the CNI severs ArgoCD's own connectivity, and recovery
    is a manual `helm install` against a cluster whose pods cannot reach each
    other. See docs/adr/0003-argocd-managing-its-own-cni.md.
    """
    for path, app in APPS:
        charts = {s.get("chart") for s in sources_of(app)}
        paths = {s.get("path") for s in sources_of(app)}
        if "cilium" not in charts and not any(
            p and "cilium" in p for p in paths if p
        ):
            continue

        name = app["metadata"]["name"]
        automated = app.get("spec", {}).get("syncPolicy", {}).get("automated", {})
        if automated.get("prune") is True:
            fail(
                "cilium-never-pruned",
                f"{path.relative_to(REPO)}: Application '{name}' has "
                f"syncPolicy.automated.prune=true",
            )

        opts = app.get("spec", {}).get("syncPolicy", {}).get("syncOptions", []) or []
        if "Prune=true" in opts:
            fail(
                "cilium-never-pruned",
                f"{path.relative_to(REPO)}: Application '{name}' has "
                f"'Prune=true' in syncOptions",
            )


@check
def apps_project_forbids_cluster_resources() -> None:
    """The apps AppProject is the enforcement boundary the repo split exists for.

    An empty clusterResourceWhitelist is what makes ArgoCD reject a tenant
    manifest containing a ClusterRole, a CRD, or a webhook configuration. Widen
    it and everything still works — the boundary just stops existing.
    """
    found = False
    for path, proj in PROJECTS:
        if proj["metadata"]["name"] != "apps":
            continue
        found = True
        whitelist = proj.get("spec", {}).get("clusterResourceWhitelist")
        if whitelist:
            fail(
                "apps-project-namespaced-only",
                f"{path.relative_to(REPO)}: clusterResourceWhitelist must be "
                f"empty, got {whitelist!r}",
            )
    if not found:
        fail("apps-project-namespaced-only", "no AppProject named 'apps' found")


@check
def every_application_has_a_sync_wave() -> None:
    """Ordering here is a hard dependency chain, not a preference.

    An Application with no wave lands in wave 0 — after Cilium but before
    anything that expects it, which is exactly the wrong place for most things.
    Making it explicit forces the author to decide.
    """
    for path, app in APPS:
        annotations = app.get("metadata", {}).get("annotations") or {}
        if "argocd.argoproj.io/sync-wave" not in annotations:
            fail(
                "sync-wave-required",
                f"{path.relative_to(REPO)}: Application "
                f"'{app['metadata']['name']}' has no sync-wave annotation",
            )


@check
def applications_reference_a_defined_project() -> None:
    """A typo'd project name is accepted by git and rejected by the cluster."""
    defined = {p["metadata"]["name"] for _, p in PROJECTS}
    for path, app in APPS:
        project = app.get("spec", {}).get("project")
        if project not in defined:
            fail(
                "project-must-exist",
                f"{path.relative_to(REPO)}: Application "
                f"'{app['metadata']['name']}' references project '{project}', "
                f"defined projects are {sorted(defined)}",
            )


@check
def registrations_use_the_restricted_project() -> None:
    """registrations/ is the seam to the workload repo.

    Anything reached through it must run under 'apps'. A registration that says
    project: system hands tenant manifests cluster-admin-equivalent permissions,
    which is the precise thing the two-repo split prevents.
    """
    for path, app in APPS:
        if path.relative_to(REPO).parts[0] != "registrations":
            continue
        project = app.get("spec", {}).get("project")
        if project != "apps":
            fail(
                "registrations-are-restricted",
                f"{path.relative_to(REPO)}: Application "
                f"'{app['metadata']['name']}' must use project 'apps', "
                f"got '{project}'",
            )


@check
def argocd_chart_version_matches_bootstrap() -> None:
    """The seed script and the self-managing Application must agree.

    If they drift, ArgoCD's first self-reconcile rewrites its own Deployment and
    restarts mid-sync — recoverable, alarming, and entirely avoidable.
    """
    for path, app in APPS:
        for source in sources_of(app):
            if source.get("chart") != "argo-cd":
                continue
            rev = source.get("targetRevision")
            if rev != ARGOCD_CHART_VERSION:
                fail(
                    "argocd-version-pinned",
                    f"{path.relative_to(REPO)}: argo-cd chart is {rev}, but "
                    f"bootstrap.sh installs {ARGOCD_CHART_VERSION}",
                )


@check
def helm_applications_have_a_values_ref() -> None:
    """Multi-source Applications need a source with `ref` for $values to resolve.

    Without it the valueFiles paths silently resolve to nothing and the chart
    installs with its defaults — which for Cilium means no Hubble, no cluster
    name, and the wrong CNI mode.
    """
    for path, app in APPS:
        sources = sources_of(app)
        if len(sources) < 2:
            continue
        uses_values_ref = any(
            any(vf.startswith("$values") for vf in (s.get("helm", {}).get("valueFiles") or []))
            for s in sources
        )
        has_ref = any(s.get("ref") == "values" for s in sources)
        if uses_values_ref and not has_ref:
            fail(
                "values-ref-declared",
                f"{path.relative_to(REPO)}: Application "
                f"'{app['metadata']['name']}' uses $values but no source "
                f"declares ref: values",
            )


# --------------------------------------------------------------------------

if __name__ == "__main__":
    print(f"checked {len(ALL)} manifests ({len(APPS)} Applications, "
          f"{len(PROJECTS)} AppProjects) against {checks_run} invariants")

    if failures:
        print(f"\n{len(failures)} violation(s):\n", file=sys.stderr)
        for f in failures:
            print(f"  ✗ {f}", file=sys.stderr)
        sys.exit(1)

    print("all invariants hold")
