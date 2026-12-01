# Design-010: Ship scripts, configs and the OPA policy as versioned artifacts

- **Status:** In progress (steps 1–3 done: policy bundle v0.2.2, opa chart
  0.2.1, testbed on both)
- **Owner:** DEP DLM (WP2)
- **Related ADR(s):** none; dep-dlm-deployment ADR-002 (infrastructure modules
  stay in the testbed) follows the same idea of promoting by pinned versions

Supersedes the policy delivery of
[Design-004](design-doc-004-direct-opa-integration.md) (`ingest_policies.py`
pushing into OPA); its Rucio integration stays as described there.

## Problem

The testbed's deployed files reach their runtime as loose files, mounted from
ConfigMaps, and dep-dlm-deployment copies them over on every promotion
(`scripts/sync-from-testbed.sh`):

```bash
ALLOW=(
  patches/rucio
  patches/fts
  scripts/rucio
  scripts/ingest_policies.py
  configs/fts/gfal2_http_plugin.conf
  configs/opa/authz.rego
  configs/opa/odrl
  configs/opa/vendor/opa-ri-scale/dep
)
```

- Scripts and fixed configs (`scripts/rucio/bootstrap-db.py`,
  `configs/fts/gfal2_http_plugin.conf`) only ever run with one image, but are
  versioned apart from it and mounted into it.
- The OPA policy (`authz.rego` plus the vendored `opa-ri-scale` library) is
  the counterpart of rucio-opa-policy-package, which builds the input it
  evaluates, yet lived in a third place and was pushed at runtime by the
  `opa-init` hook (`scripts/ingest_policies.py`). After an OPA restart without
  a sync, Rucio denied everything until the next sync (dep-dlm-deployment
  README, "Known limitations").
- Every copy is a chance for drift, and each consumer (testbed Compose,
  testbed k8s, deployment chart) mounts the files its own way.

## Goals

- Scripts and fixed configs ship inside the images that run them.
- The OPA policy ships as one versioned, attested bundle from
  rucio-opa-policy-package, and OPA loads it together with the environment's
  data at every start, without a REST push.
- A promotion bumps versions (image tags, bundle version) instead of copying
  files; `sync-from-testbed.sh` keeps only what is still meant to be a file.

## Non-goals

- **Patches** (`patches/rucio`, `patches/fts`) stay mounted. They are
  documented and diffed in the testbed (`docs/patches.md`, `make patches`)
  until they land upstream; baking them into images would hide them.
- **Environment data** stays files: the ODRL policies
  (`configs/opa/odrl/data.json`, each RI's tiers) and `vo.policy`
  (`configs/opa/vo-policy.json`: admin accounts, reporter clients, optionally
  `rucio_target`) differ per environment and are not part of a release.
- No new repository; no change to the promotion process beyond what is synced.

## Design

**1. Scripts and configs in the images (dep-dlm-containers)**

| File | Image | Path in image |
|---|---|---|
| `scripts/rucio/bootstrap-db.py` | `rucio-server` | `/opt/dep-dlm/bin/bootstrap-db.py` |
| `configs/fts/gfal2_http_plugin.conf` | `fts` | `/etc/gfal2.d/http_plugin.conf` (where it is mounted today) |

The testbed stays the source of these files; dep-dlm-containers copies them
at build time from a pinned testbed ref (or the files move there, see Open
questions). The bootstrap Job runs `python3 /opt/dep-dlm/bin/bootstrap-db.py`
instead of `/scripts/rucio--bootstrap-db.py`.

**2. OPA policy bundle (rucio-opa-policy-package, done)**

One bundle holds the WP2 entrypoint, the library it uses, and owns the path
of the environment data the entrypoint reads:

| Content | Source | Root |
|---|---|---|
| `authz.rego` (`package vo.authz.v1`) | `policy/authz/`, unit tests next to it | `vo/authz` |
| environment data for `authz.rego` | supplied per environment (section 3) | `vo/policy` |
| `opa-ri-scale` evaluator (`package dep…`) | `policy/vendor/opa-ri-scale/dep`, vendored from RI-SCALE/opa-ri-scale by commit (`OPA_RI_SCALE_REF`) | `dep` |

`make bundle` builds it with `opa build` (tests excluded, modules in canonical
Rego v1 format, paths relative to the bundle root); the release workflow runs
the Rego tests, attests the bundle and publishes it as the release asset
`authz-bundle.tar.gz` and as the OCI artifact
`ghcr.io/ri-scale/rucio-opa-policy-package/authz:<version>` (public). Input
schema, rules and the tested library release together under the Python
package's version.

RI-SCALE/opa-ri-scale's own `ghcr.io/ri-scale/opa-dep` is not usable: it is
private by intent, contains the central ODRL policies and `system/authz` with
an introspection client secret, and its `main` tags are rebuilt every 12
hours, so a tag does not pin the content.

One bundle rather than separate `authz` and `opa-ri-scale` bundles, because
of the ODRL data (next section). A second entrypoint from another building
block goes into the same package under its own root, or the bundles split
once the data path moves (Open questions).

**3. Environment data: assembled into the bundle at start (done)**

The evaluator's root package is `dep` itself and it reads the ODRL policies
from `data.dep.odrl.policies`, inside the `dep` root. OPA lets only the bundle
that owns a root write below it, so the data can come neither from a separate
bundle (overlapping roots), nor from a file loaded next to the bundle, nor
from the REST API: OPA would reject or erase it. The data has to be part of
the same bundle; the same holds for `vo/policy`.

The `opa` chart (`policyBundle`, `policyData`) assembles it at pod start:

1. Init container `pull-bundle` (oras) pulls the release bundle by
   `policyBundle.digest`, else `policyBundle.version`, into an `emptyDir`.
2. Init container `assemble-bundle` (busybox) unpacks it, makes it readable
   for OPA's non-root user (`opa build` writes mode `0600`), and copies each
   data document from the ConfigMap (`policyData.documents` inline, or
   `policyData.existingConfigMap`), key `<path with dots>.json` to
   `<path>/data.json`: `dep.odrl.json` → `dep/odrl/data.json`,
   `vo.policy.json` → `vo/policy/data.json`.
3. OPA runs `opa run --server --bundle /bundle`.

There is no bundle polling; the pinned version in the values is the only
source. Inline data and the bundle pin roll the pods (`checksum/policy`); an
existing ConfigMap is not seen by the chart, so the parent rolls the pods
(`podAnnotations`) or the operator restarts them.

The testbed uses it as follows:

- **k8s**: `opa-policy-data` ConfigMap from `configs/opa/odrl/data.json` and
  `configs/opa/vo-policy.json` (rendered by `render-testbed-configmaps.sh`),
  `policyData.existingConfigMap: opa-policy-data`.
- **Compose**: `opa-bundle` (oras) and `opa-init` (busybox) do the same into
  a volume; `OPA_POLICY_VERSION` (default in the Compose files) selects the
  release.
- **After editing the data**: `make reload-policies` (Compose recreates the
  three services; k8s re-renders the ConfigMap and restarts OPA).

`opa-init` as a push Job and `ingest_policies.py` are gone.

**4. Sync list afterwards**

```bash
ALLOW=(
  patches/rucio
  patches/fts
  configs/opa/odrl
  configs/opa/vo-policy.json
)
```

## Touch points

| File / component | Change |
|---|---|
| rucio-opa-policy-package | done: `policy/authz/`, vendored evaluator, `make bundle` (roots `vo/authz`, `vo/policy`, `dep`), attested release (v0.2.2) |
| dep-dlm-helm-charts: `opa` chart | done (0.2.1): `policyBundle`/`policyData` values, init containers, data ConfigMap, `--bundle /bundle` |
| dep-dlm-containers: `rucio-server`, `fts` Dockerfiles | add `bootstrap-db.py`, `gfal2_http_plugin.conf`; release |
| testbed: `deploy/compose/*` | done: `opa-bundle`, `opa-init` (assemble), `opa --bundle` |
| testbed: umbrella chart, `deploy/gitops` | done: opa 0.2.1, `policyBundle` v0.2.2, `opa-policy-data` template; `opa-evaluator`, `opa-policies`, `opa-init` Job removed |
| testbed: `mk/authz.mk`, `scripts/common.sh`, `init-*.sh`, `render-testbed-configmaps.sh`, README, ADR-008 | done: `reload-policies` replaces `ingest-policies`; `vendor-opa-policy` and `ingest_opa_policies` removed |
| testbed: `configs/opa/authz.rego`, `configs/opa/vendor/`, `scripts/ingest_policies.py` | done: removed; `configs/opa/vo-policy.json` added |
| testbed: `scripts/rucio/bootstrap-db.py`, `configs/fts/gfal2_http_plugin.conf` | removed once the images carry them |
| dep-dlm-deployment: `scripts/sync-from-testbed.sh` | reduced `ALLOW` |
| dep-dlm-deployment: `charts/dep-dlm/templates/jobs.yaml`, `configmaps.yaml`, opa values | bootstrap Job runs the baked script; `opa-init` gone; `dep-dlm-scripts` and `opa-evaluator` go, `opa-policies` becomes the data ConfigMap; `policyBundle` pinned |

## Fallback / safety behavior

- **Bundle not reachable** (registry down, wrong version or digest): the init
  container fails, the new pod doesn't start and the running ones keep
  serving; no OPA ever runs without its policy.
- **Wrong content**: pullable by digest; the release is attested
  (`gh attestation verify`); the testbed's authz suite runs against the same
  version before a promotion.
- **Data malformed or outside the roots**: OPA fails to load the bundle, the
  pod doesn't become ready (Compose: `opa` exits); Rucio's `query_opa()`
  fails closed meanwhile.
- **Data missing**: `authz.rego` falls back to `admin_accounts: ["root"]`, no
  reporter clients and the default `rucio_target`; tokens without a matching
  ODRL tier are denied.
- **Restart**: the init containers reassemble the same bundle, so the former
  "denies until next sync" limitation is gone.
- **Partial rollout**: each step keeps the old path working until the next
  one; the deployment changes only after a testbed tag uses all artifacts.
- **Offline sandbox**: a Compose override mounts a locally built bundle
  (`make bundle` in the policy package) instead of pulling it.

## Testing

- rucio-opa-policy-package CI: `opa test` (authz unit tests and the vendored
  library's tests); a smoke test that loads the built bundle with sample
  `dep/odrl/data.json` and `vo/policy/data.json` and evaluates a sample input.
- `opa` chart: `helm lint` and kubeconform with `ci/policy-bundle-values.yaml`;
  a kind test that the pod becomes ready and answers a sample decision.
- Testbed, Compose: `make reload-policies` then
  `curl localhost:8181/v1/data/vo/policy/admin_accounts` returns the
  configured accounts; the authz suite and E2E.
- Testbed CI (Compose and k8s sandbox) and staging: authz suite and E2E;
  plus an OPA restart, then a request that must still be allowed.
- dep-dlm-deployment: on-prem and GKE reference E2E after the promotion.

## Sequencing

1. ~~rucio-opa-policy-package: authz, tests, vendored evaluator, CI, attested
   bundle~~ (v0.2.2, roots `vo/authz`, `vo/policy`, `dep`).
2. ~~Confirm the data shape~~: `ingest_policies.py` pushed `data.json`
   unchanged to `dep/odrl` and its hard-coded accounts to `vo/policy`; both
   go into the bundle as files.
3. ~~dep-dlm-helm-charts: `opa` chart init containers and data ConfigMap~~
   (0.2.1); ~~testbed switched to the bundle~~ (Compose and k8s).
4. dep-dlm-containers: bake `bootstrap-db.py` and `gfal2_http_plugin.conf`;
   release.
5. Testbed: switch to the images, drop the remaining script/config mounts; CI
   and staging green; tag.
6. dep-dlm-deployment: `make sync` with the reduced list, bump chart and
   image versions, opa values with `policyBundle` and the data ConfigMap,
   adapt `jobs.yaml`; reference E2Es; release.

## Open questions

- **ODRL data path upstream**: if opa-ri-scale read the policies from outside
  its package (e.g. `data.odrl.policies`), the ODRL data could be its own
  bundle or file, and OPA could load the release bundle directly from GHCR
  with its bundle plugin (polling, `persist`), without the init containers.
  Raise with its maintainers, together with publishing `dep/` alone, public
  and with immutable tags, so the vendored copy can go.
- **Secret in `opa-dep`**: its bundle embeds the IAM introspection client
  secret (`system/authz/policy/data.yaml`); raise with its maintainers that it
  belongs in OPA's configuration instead.
- **Rolling OPA on data changes** with an existing ConfigMap: a checksum
  annotation from the parent chart, or a reloader; today a restart.
- **One pin**: the bundle version is set in the Compose files and in the opa
  values; pin by digest in the values once the deployment uses it.
- **Source of baked files**: copy from a pinned testbed ref at image build,
  or move the files into dep-dlm-containers? Copying keeps the testbed as the
  single source; moving avoids a cross-repo build input.
- **Registry access** on partner clusters without egress to ghcr: mirror the
  bundle, or ship it in a ConfigMap (`binaryData`, it is small) instead of
  pulling it.
