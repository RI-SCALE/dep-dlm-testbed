# DEP DLM — GitOps Deployment

Deploy the DEP DLM data orchestration layer via Argo CD or Flux. Design and
rationale live in [Design-007](../../docs/design/design-doc-007-gitops-blueprint.md);
this is the operational entry point.

## Layout
- `base/` — shared architecture: per-component values
- `environments/<env>/secrets/` — per-env ClusterSecretStore + `testbed-certs`/
  `testbed-secrets` ExternalSecrets (the only Secrets in any environment)
- `argocd/` — per-env ApplicationSet + app-of-apps entrypoints (`.../secrets`
  is the whole synced tree per environment). fts, opa, observability and the
  usage reporter come from OCI (`ghcr.io/ri-scale/charts`);
  `rucio-server`/`rucio-daemons` from the `RI-SCALE/rucio-helm-charts` fork, pinned
  to commit `e69bb89` until the changes are upstream in rucio/helm-charts.
- `flux/` — HelmReleases, sources, ESO, staged entrypoints. Sources:
  `flux-system/gitrepository-dep-dlm-testbed.yaml` (this repo, tracks whatever
  branch is being deployed), `flux-system/gitrepository-rucio-charts-fork.yaml`
  (the Rucio chart fork, pinned to commit `e69bb89`, independent of this repo's
  branch; see `docs/concepts/gitops-branch-development.md` for why these are
  kept in separate files) and the OCI HelmRepositories for the released charts.

`testbed-configs`/`testbed-overrides`/`testbed-scripts`/`testbed-tests` are
**not** Kustomize-generated or GitOps-synced — same as Vault seeding and the
Rucio DB bootstrap, they're rendered once at bootstrap time
(`scripts/render-testbed-configmaps.sh`, via `helm template` against
the umbrella chart — single source of truth with the local/helm-only
deployment path) and applied directly, run automatically by
`init-argocd.sh`/`init-flux.sh` alongside `seed-vault.sh`. This is what
keeps `TOKEN_MODE`/`SCOPE_PROFILE` bootstrap-time flags instead of values
baked into committed manifests, and avoids maintaining two independent
definitions of the same objects that can silently drift apart.

## Component selection
Per environment by presence: which elements the env's ApplicationSet lists (Argo)
or the env kustomization includes (Flux). Sandbox runs everything in-cluster;
staging/production omit the externalised components (Keycloak/XRootD/Teapot/Vault/
PostgreSQL) and point their dependents at external endpoints.

## Quickstart (sandbox)

```bash
make argocd-install                        # or: make flux-install
make argocd-uninstall                      # or: make flux-uninstall
```

Override the tracked ref/repo with `GITOPS_REVISION` / `GITOPS_REPO_URL`, and
the FTS token mode / OIDC scope profile with `TOKEN_MODE` / `SCOPE_PROFILE`
(same variables `make start`/`make init` already use):

```bash
make argocd-install TOKEN_MODE=unmanaged SCOPE_PROFILE=egi-dev
```

`GITOPS_REVISION`/`GITOPS_REPO_URL` only ever override this repo's own
source (the app-of-apps root for Argo, the `dep-dlm-testbed` `GitRepository`
for Flux) — they never affect the chart sources, which stay pinned (OCI
versions, fork commit `e69bb89`) regardless of which branch of this repo
you're deploying.

Staging needs external secrets, DB and IdP; on GCP these are provisioned by
Terraform (`deploy/terraform`) and exercised by the staging workflows.
Production follows the same shape and is packaged in
[dep-dlm-deployment](https://github.com/RI-SCALE/dep-dlm-deployment).
