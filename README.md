# dep-dlm-testbed

Experimental validation environment for the DEP DLM architecture: Rucio, FTS3, XRootD, Teapot WebDAV, Keycloak and OPA, validating OIDC token orchestration, TPC transfers and rule lifecycles end to end. Validated patterns are promoted into production-focused repositories.

Developed within RI-SCALE WP2 (DEP data lifecycle management).

CI covers each supported combination: Compose and Kubernetes; the bundled Keycloak, EGI Check-In and LS AAI; Argo CD and Flux; and a Terraform-provisioned, production-like staging environment on GCP, with optional observability. See [Actions](https://github.com/RI-SCALE/dep-dlm-testbed/actions) for the status of each workflow.

## What's inside

- **Runtimes:** Docker Compose and Kubernetes (`amd64`/`arm64`), GitOps via Argo CD or Flux across sandbox, staging and production
- **Identity:** bundled Keycloak, EGI Check-In and LS AAI / Perun; managed and unmanaged token flows
- **Authorisation:** Rucio delegates permission checks to OPA via a Rego policy package
- **Storage:** XRootD, Teapot WebDAV, S3 (Copernicus Data Space) and public HTTPS sources of research infrastructures (ENES, EBI)
- **Upstream patches:** minimal patches to Rucio, FTS3, gfal2, davix and Teapot for features not yet upstream: patched files in [patches/](./patches/), generated diffs in [diffs/](./diffs/), overview in [docs/patches.md](./docs/patches.md), decisions in [docs/adrs/](./docs/adrs/) and [docs/design/](./docs/design/)

## Quick start

Use the provided [dev container](./.devcontainer/devcontainer.json). It needs [Docker](https://docs.docker.com/engine/install/) and an IDE with dev container support (e.g. [VS Code with the Dev Containers extension](https://marketplace.visualstudio.com/items?itemName=ms-vscode-remote.remote-containers)).

```bash
make certs                  # generate CA and host certificates

export RUNTIME=compose      # compose | k8s (Helm chart)
export TOKEN_MODE=managed   # FTS token mode: managed | unmanaged
export DAEMON_MODE=direct   # direct | daemons
export OBSERVABILITY=0      # 1 adds Prometheus, Grafana, Loki and Alloy

make start                  # start the stack
make init                   # accounts, RSEs, OIDC seed
make test-rucio-transfers
make test-rucio-deletion
make test-authz-personas    # bundled Keycloak only
make stop                   # stop and remove volumes / PVCs
```

## Scenarios

### Authorization

Rucio delegates permission checks to OPA, which evaluates `authz.rego` and the DEP ODRL policies against the token's entitlement claims.

```bash
make test-rego                              # rego unit tests, no stack needed
make test-authz-personas                    # persona tokens against Rucio REST (DIDs, rules, admin action), bundled Keycloak
make ingest-policies                        # reload policies into a running OPA after editing them
make check-claims USER=<e.g. depoperator>   # inspect entitlement/acr claims per Keycloak user
```

Policies live in [configs/opa/](./configs/opa/); `make fetch-odrl-policies` prints the current DEP policies from the WP4 repository (needs `ODRL_CLIENT_SECRET`).

### Observability

`OBSERVABILITY=1` adds Prometheus, Grafana, Loki and Alloy on either runtime, with alerts, two SLOs and a Rucio/FTS overview dashboard. FTS and Rucio database state come from `sql_exporter`; use `DAEMON_MODE=daemons` for per-daemon metrics.

```bash
export OBSERVABILITY=1 DAEMON_MODE=daemons
make start
make init
make test-rucio-transfers
make test-observability     # targets up, Rucio series present, logs in Loki
make obs-open               # open Grafana (k8s: port-forwards until Ctrl-C)
```

![Rucio and FTS overview dashboard](./docs/images/observability-overview.jpg)

On staging and production (GKE), the same telemetry goes to Google Cloud instead:

- **Metrics:** Managed Service for Prometheus scrapes the exporters through PodMonitoring.
- **Logs:** go to Cloud Logging.
- **Dashboard and alerts:** Terraform creates the Cloud Monitoring dashboard (converted from the Grafana JSON) and the alert policies (from `alerts.yml`).

```bash
make test-observability GITOPS_ENV=staging   # targets up and Rucio series in Managed Prometheus, logs in Cloud Logging
```

| Cloud Monitoring dashboard | Logs Explorer |
|---|---|
| ![Cloud Monitoring dashboard](./docs/images/observability-gcp-dashboard.jpg) | ![Cloud Logging Logs Explorer](./docs/images/observability-gcp-logs.jpg) |

Design and metric sources: [design doc 005](./docs/design/design-doc-005-observability.md).

### Copernicus S3 transfers

`test-copernicus-transfers` validates a streamed copy from an S3 source (Copernicus Data Space) to a WebDAV destination. It needs `S3_ACCESS_KEY`/`S3_SECRET_KEY` for the Copernicus endpoint ([how to get them](https://documentation.dataspace.copernicus.eu/APIs/S3.html)) and self-skips at init when they are unset.

Export them **before `make init`**: init creates the S3 RSE and the FTS cloud-storage rows from them and the test reads them back.

```bash
export S3_ACCESS_KEY=... S3_SECRET_KEY=...
make init
make test-copernicus-transfers
```

### Public RI holdings

`test-public-ri-transfers` copies one small public file each from ENES (DKRZ) and EBI into TEAPOT1 and XRD3 via HTTP-TPC pull, using the same endpoints as the CERN RI-SCALE instance. The destinations must trust the sources' public CAs; `make certs` installs them from [certs/public-roots/](./certs/public-roots/). The test skips a source if it's unreachable.

```bash
make test-public-ri-transfers
```

### External identity providers

| Scope profile | Env file | `TOKEN_MODE` |
|---|---|---|
| `egi-dev` (EGI Check-In) | `envs/egi-dev.env` | `unmanaged` — `resource=` is supported on token exchange; `requested_token_type=refresh_token` is currently unsupported ([runbook 02](./docs/runbooks/02-bring-your-own-idp.md)) |
| `ls-aai-dev` (LS AAI) | `envs/ls-aai-dev.env` | `managed` or `unmanaged` |

Copy `envs/<profile>.env.example` to `envs/<profile>.env` and fill in your `OIDC_CLIENT_ID`/`OIDC_CLIENT_SECRET`, then:

```bash
PROFILE=egi-dev             # or ls-aai-dev
source envs/$PROFILE.env

# Substitute your client credentials into idpsecrets.json
cp configs/rucio/$PROFILE/idpsecrets.json.example configs/rucio/$PROFILE/idpsecrets.json
sed -i \
  -e "s|<valid client id>|$OIDC_CLIENT_ID|g" \
  -e "s|<valid client secret>|$OIDC_CLIENT_SECRET|g" \
  configs/rucio/$PROFILE/idpsecrets.json

export RUNTIME=k8s DAEMON_MODE=direct TOKEN_MODE=unmanaged   # see table
make start
make init

# Map your identity at the IdP to the seeded Rucio account
kubectl -n dep-dlm-sandbox exec deploy/rucio-server -c rucio-server -- \
  rucio-admin identity add --type OIDC \
    --id "SUB=<your-sub>, ISS=<issuer>" --account randomaccount --email <your-email>

# e.g. for egi-dev
kubectl -n dep-dlm-sandbox exec deploy/rucio-server -c rucio-server -- \
  rucio-admin identity add --type OIDC \
    --id "SUB=aa886829a0a894933008498cfe62264d899422f55b408560a259311776f0e519@egi.eu, ISS=https://aai-dev.egi.eu/auth/realms/egi" --account randomaccount --email marvin.gajek@cern.ch

# e.g. for ls-aai
kubectl -n dep-dlm-sandbox exec deploy/rucio-server -c rucio-server -- \
  rucio-admin identity add --type OIDC \
    --id "SUB=28f7bc3a2d32a4a722f6eb24f77f7fbe42eb6471@lifescience-ri.eu, ISS=https://login.aai.lifescience-ri.eu/oidc/" --account randomaccount --email marvin.gajek@cern.ch

make test-rucio-transfers
```

Issuers: `https://aai-dev.egi.eu/auth/realms/egi` (egi-dev), `https://login.aai.lifescience-ri.eu/oidc/` (ls-aai-dev).

> **LS AAI:** the test environment requires membership of the `Life Science Community - Test Environment` VO before login succeeds. If `rucio whoami` or a browser login returns an access-denied page, register at `https://signup.aai.lifescience-ri.eu/fed/registrar?vo=lifescience_test` with the same identity; propagation can take a few minutes.

## Make targets

```bash
dep-dlm-testbed

  RUNTIME    = compose    (compose | k8s)
  TOKEN_MODE = managed (managed | unmanaged)
  DAEMON_MODE = direct (direct | daemons)
  GITOPS_ENV = sandbox (sandbox | staging | production)
  K8S_NAMESPACE = dep-dlm-sandbox
  SCOPE_PROFILE = local (local | <profile>)
  TF_ENV = staging
  OBSERVABILITY = 0 (0 | 1)

Usage:
  make <target> [RUNTIME=compose|k8s] [TOKEN_MODE=managed|unmanaged] [DAEMON_MODE=direct|daemons] [SCOPE_PROFILE=local|<profile, e.g. egi-dev, ls-aai-dev>] [SERVICES="svc1 svc2"] [OBSERVABILITY=0|1]


Help
  help                 Show this help

Setup
  patches              Regenerate diffs/ against pinned upstream refs
  patches-check        Fail if patched files changed without regenerating diffs
  certs                Generate CA and host certificates
  init                 Init testbed accounts, RSEs, OIDC seed

AuthN / AuthZ
  verify-idp-token     Verify OIDC token flow for SCOPE_PROFILE. Needs OIDC_CLIENT_SECRET.
  check-claims         Decode entitlements/acr claims for every realm user (or USER=<name>)
  ingest-policies      Push authz.rego and data (incl. ODRL policies) into the running OPA (idempotent)
  fetch-odrl-policies  Print the DEP ODRL policies from the WP4 policy repository. Needs ODRL_CLIENT_SECRET.
  vendor-opa-ri-scale  Re-vendor the opa-ri-scale ODRL evaluator at OPA_RI_SCALE_REF (commit, tag or branch)

Rego
  test-rego            Rego unit tests (all phases, no stack needed)
  fmt-rego             Format all Rego files in place (fixes the opa-fmt pre-commit hook)

Lifecycle
  start                Start the stack
  stop                 Stop the stack, remove volumes / PVCs
  restart              Tear down and start again
  rebuild              Rebuild services (SERVICES="teapot rucio-client")
  rebuild-clean        Rebuild from scratch, no cache
  ps                   Show running services / pods
  logs                 Tail logs (SERVICES="..." for a subset)

Helm-only
  helm-lint            Lint the umbrella chart
  helm-template        Render manifests without installing

GitOps
  argocd-install       Install ArgoCD, bootstrap GITOPS_ENV
  argocd-uninstall     Remove ArgoCD apps and resources
  argocd-open          Open the Argo CD UI (port-forwards argocd-server until Ctrl-C; user: admin)
  flux-install         Install Flux, bootstrap GITOPS_ENV
  flux-uninstall       Remove Flux Kustomizations and controllers

Observability
  test-observability   Observability smoke test: scrape targets up, Rucio series, rucio-server logs
  obs-open             Open Grafana (k8s: port-forwards Grafana/Prometheus/Loki until Ctrl-C)
  obs-gcm-dashboards   Convert Grafana dashboards to Cloud Monitoring JSON

Tests
  test-rucio-transfers Rucio E2E transfer test (PYTEST_K=<expr> selects a subset)
  test-public-ri-transfers Rucio E2E copies from public RI holdings (ENES, EBI) into testbed storage
  test-copernicus-transfers Rucio E2E transfer test with Copernicus data
  test-rucio-deletion  Rucio E2E deletion test (PYTEST_K=<expr> selects a subset)
  probe-teapot         Teapot WebDAV probe with OIDC tokens
  probe-xrootd         XRootD probe with SciTokens
  probe-fts-teapot     Minimal FTS-only TPC repro (teapot1->teapot2), bypasses Rucio/conveyor
  probe-fts-xrootd     Minimal FTS-only TPC repro (xrd3->xrd4), bypasses Rucio/conveyor
  test-authz-personas  Authz entitlement-tier test across DEP persona accounts
  test-authz-user      Authz tier from userinfo entitlements for a real user token. Needs BEARER_TOKEN (from `rucio whoami`, valid ~1 h).
  test-usage-reporter  Usage reporter dry-run: today's transfers report suc1 > 0

CI
  ci-durations         Compare CI step durations, latest successful runs: BRANCH (current) vs main. WORKFLOW=local.yml. Needs gh.

Terraform
  tf-fmt               Format Terraform files
  tf-fmt-check         Check Terraform formatting
  tf-init              Init Terraform for TF_ENV (bucket resolved from bootstrap output)
  tf-validate          Validate TF_ENV config (run tf-init first)
  tf-lint              Lint every Terraform root module
  tf-docs              Generate Terraform reference docs. Needs terraform-docs.
  tf-plan              Plan Terraform changes for TF_ENV
  tf-apply             Apply TF_ENV. Uses saved plan if present. AUTO_APPROVE=1 for CI.
  tf-destroy           Destroy TF_ENV (GKE, Cloud SQL, Secret Manager, not networking). AUTO_APPROVE=1 for CI.
  tf-output            Show Terraform outputs for TF_ENV
  tf-kubeconfig        Fetch kubectl credentials for TF_ENV's cluster
  tf-smoke-test        Run smoke tests against TF_ENV. Run tf-kubeconfig first.
  tf-import            Import an existing GCP resource into TF_ENV's state. Usage: make tf-import RESOURCE=module.rucio_database.google_sql_database_instance.this ID=dep-dlm-staging-e52e0d90/dep-dlm-staging-pg
  tf-force-unlock      Force-unlock TF_ENV's state after a stale/abandoned lock. Usage: make tf-force-unlock LOCK_ID=<id from the lock error>. Confirm nothing else is actually running against TF_ENV first — see the Lock Info 'Who' field.
  certs-sync           Fetch current certs from Secret Manager (matches what's deployed to TF_ENV)
  userpass-client-sync Fetch userpass-client.cfg from Secret Manager (matches what's deployed to TF_ENV)
  oidc-client-sync     Fetch oidc-client.cfg from Secret Manager into oidc-client.$(TF_ENV).cfg (interactive OIDC login against TF_ENV)

Cleanup
  clear-artifacts      Remove certs, volumes, Terraform/Python/Helm artifacts
  cleanup              Delete rules/replicas/distances (and RSEs unless KEEP_RSES=1) created by init/tests
```

## Releasing

A `vX.Y.Z` tag marks a commit on main that passed CI and both staging runs
(egi-dev/unmanaged/Argo CD, ls-aai-dev/managed/Flux); the release workflow
publishes it. [dep-dlm-deployment](https://github.com/RI-SCALE/dep-dlm-deployment) promotes it with `make sync TESTBED=vX.Y.Z`.

```bash
git tag -a vX.Y.Z -m "dep-dlm-testbed vX.Y.Z" && git push origin vX.Y.Z
```

## Documentation and backlog

- [docs/](./docs/) — runbooks, design documents, ADRs and the patch overview
- [BACKLOG.md](./BACKLOG.md) — tracked improvements and planned work
