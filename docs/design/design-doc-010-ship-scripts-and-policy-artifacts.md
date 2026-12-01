# Design-010: Ship scripts, configs and the OPA policy as versioned artifacts

- **Status:** Proposed (step 1 done: rucio-opa-policy-package v0.2.1)
- **Owner:** DEP DLM (WP2)
- **Related ADR(s):** none; dep-dlm-deployment ADR-002 (infrastructure modules
  stay in the testbed) follows the same idea of promoting by pinned versions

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
  evaluates, yet lived in a third place and is pushed at runtime by the
  `opa-init` PostSync hook (`scripts/ingest_policies.py`). After an OPA
  restart without a sync, Rucio denies everything until the next sync
  (dep-dlm-deployment README, "Known limitations").
- Every copy is a chance for drift, and each consumer (testbed Compose,
  testbed k8s, deployment chart) mounts the files its own way.

## Goals

- Scripts and fixed configs ship inside the images that run them.
- The OPA policy ships as one versioned, attested bundle from
  rucio-opa-policy-package, and OPA loads it together with the environment's
  ODRL data at every start, without a REST push.
- A promotion bumps versions (image tags, bundle version) instead of copying
  files; `sync-from-testbed.sh` keeps only what is still meant to be a file.

## Non-goals

- **Patches** (`patches/rucio`, `patches/fts`) stay mounted. They are
  documented and diffed in the testbed (`docs/patches.md`, `make patches`)
  until they land upstream; baking them into images would hide them.
- **ODRL data** (`configs/opa/odrl/data.json`) stays a file: it is per
  environment (each RI's policies), not part of a release.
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

One bundle holds the WP2 entrypoint and the library it uses:

| Content | Source | Root |
|---|---|---|
| `authz.rego` (`package vo.authz.v1`) | `policy/authz/`, unit tests next to it | `vo/authz` |
| `opa-ri-scale` evaluator (`package dep…`) | `policy/vendor/opa-ri-scale/dep`, vendored from RI-SCALE/opa-ri-scale by commit (`OPA_RI_SCALE_REF`) | `dep` |

`make bundle` builds it with `opa build` (tests excluded, modules in canonical
Rego v1 format, paths relative to the bundle root); the release workflow runs
the Rego tests, attests the bundle and publishes it as the release asset
`authz-bundle.tar.gz` and as the OCI artifact
`ghcr.io/ri-scale/rucio-opa-policy-package/authz:<version>`. Input schema,
rules and the tested library release together under the Python package's
version.

RI-SCALE/opa-ri-scale's own `ghcr.io/ri-scale/opa-dep` is not usable: it is
private by intent, contains the central ODRL policies and `system/authz` with
an introspection client secret, and its `main` tags are rebuilt every 12
hours, so a tag does not pin the content.

One bundle rather than separate `authz` and `opa-ri-scale` bundles, because
of the ODRL data (next section). A second entrypoint from another building
block goes into the same package under its own root, or the bundles split
once the data path moves (Open questions).

**3. ODRL data: assembled into the bundle at pod start (`opa` chart)**

The evaluator's root package is `dep` itself and it reads the ODRL policies
from `data.dep.odrl.policies`, inside the `dep` root. OPA lets only the bundle
that owns a root write below it, so the data can come neither from a separate
bundle (overlapping roots), nor from a file loaded next to the bundle, nor
from the REST API (`opa-init`): OPA would reject or erase it. The data has to
be part of the same bundle.

The `opa` chart therefore assembles it per environment at pod start:

1. An init container pulls the release bundle by pinned version and digest
   (values: `policyBundle.ref`, `policyBundle.digest`) into an `emptyDir`
   and unpacks it.
2. It copies the environment's ODRL data from a ConfigMap to
   `dep/odrl/data.json` in the unpacked bundle; the bundle's roots already
   cover it.
3. OPA runs `opa run -s -b /bundle`.

A changed bundle version or ODRL ConfigMap rolls the pods (checksum
annotation). There is no bundle polling; the pinned version in the chart
values is the only source. `opa-init` and `ingest_policies.py` go away. The
testbed's Compose does the same with a small init service.

Interim, until the chart does this: the testbed unpacks the release bundle
into `configs/opa/` (`make vendor-opa-policy`, `OPA_POLICY_VERSION`) and
`opa-init` keeps pushing it.

**4. Sync list afterwards**

```bash
ALLOW=(
  patches/rucio
  patches/fts
  configs/opa/odrl
)
```

## Touch points

| File / component | Change |
|---|---|
| rucio-opa-policy-package | done: `policy/authz/`, vendored evaluator, `make bundle`, release with attested bundle (v0.2.1) |
| dep-dlm-containers: `rucio-server`, `fts` Dockerfiles | add `bootstrap-db.py`, `gfal2_http_plugin.conf`; release |
| dep-dlm-helm-charts: `opa` chart | `policyBundle` values, init container (pull, unpack, add ODRL data), ODRL ConfigMap, `-b /bundle`; release |
| testbed: `mk/authz.mk`, README, ADR-008 | done: `vendor-opa-policy` from the release bundle, Rego tests and hooks moved to the package |
| testbed: `deploy/compose/*`, `deploy/k8s` charts/values | init step and OPA args as above; pin bundle version; drop the script/config/policy mounts |
| testbed: `configs/opa/authz.rego`, `configs/opa/vendor/`, `scripts/rucio/bootstrap-db.py`, `configs/fts/gfal2_http_plugin.conf`, `mk/authz.mk` | removed once the chart and images are used |
| testbed: `scripts/ingest_policies.py`, `opa-init` | removed |
| dep-dlm-deployment: `scripts/sync-from-testbed.sh` | reduced `ALLOW` |
| dep-dlm-deployment: `charts/dep-dlm/templates/jobs.yaml`, `configmaps.yaml` | bootstrap Job runs the baked script; `opa-init` gone; `dep-dlm-scripts` and `opa-policies` ConfigMaps shrink to ODRL data |

## Fallback / safety behavior

- **Bundle not reachable** (registry down, wrong version or digest): the init
  container fails, the new pod doesn't start and the running ones keep
  serving; no OPA ever runs without its policy.
- **Wrong content**: pulled by digest; the release is attested
  (`gh attestation verify`); the testbed's authz suite runs against the same
  version before a promotion.
- **ODRL data malformed**: `opa run` fails to load the bundle, the pod doesn't
  become ready; Rucio's `query_opa()` fails closed meanwhile.
- **Restart**: the init container reassembles the same bundle, so the
  current "denies until next sync" limitation goes away.
- **Partial rollout**: each step keeps the old path working until the next
  one; the deployment changes only after a testbed tag uses all artifacts.
- **Offline sandbox**: a Compose override mounts `policy/` locally instead of
  the bundle for development without registry access.

## Testing

- rucio-opa-policy-package CI: `opa test` (authz unit tests and the vendored
  library's tests); a smoke test that loads the built bundle with a sample
  `dep/odrl/data.json` in `opa run` and evaluates a sample input.
- `opa` chart: `helm template` plus a kind test that the pod becomes ready and
  answers a sample decision.
- Testbed CI (Compose and k8s sandbox): the existing authz suite and E2E,
  now against the bundle and the images.
- Testbed staging: E2E; plus an OPA restart without a sync, then a request
  that must still be allowed (covers the current known limitation).
- dep-dlm-deployment: on-prem and GKE reference E2E after the promotion.

## Sequencing

1. ~~rucio-opa-policy-package: authz, tests, vendored evaluator, CI, attested
   bundle~~ (v0.2.1); testbed consumes it via `vendor-opa-policy` (interim).
2. Confirm the ODRL data shape: what `ingest_policies.py` pushes, and where,
   must equal `dep/odrl/data.json` in the bundle (`{"policies": …}`); check
   with the smoke test.
3. dep-dlm-helm-charts: `opa` chart init container and ODRL ConfigMap; release.
4. dep-dlm-containers: bake `bootstrap-db.py` and `gfal2_http_plugin.conf`; release.
5. Testbed: switch Compose and k8s to the chart, bundle and images, drop
   `opa-init`, the mounts and files; CI and staging green; tag.
6. dep-dlm-deployment: `make sync` with the reduced list, bump chart and
   image versions, adapt `jobs.yaml`; reference E2Es; release.

## Open questions

- **ODRL data path upstream**: if opa-ri-scale read the policies from outside
  its package (e.g. `data.odrl.policies`), the ODRL data could be its own
  bundle or file, and OPA could load the release bundle directly from GHCR
  with its bundle plugin (polling, `persist`), without the init container.
  Raise with its maintainers, together with publishing `dep/` alone, public
  and with immutable tags, so the vendored copy can go.
- **Secret in `opa-dep`**: its bundle embeds the IAM introspection client
  secret (`system/authz/policy/data.yaml`); raise with its maintainers that it
  belongs in OPA's configuration instead.
- **Does `ingest_policies.py` transform the ODRL data** before pushing it? If
  so, that step moves into the init container or the data file's format.
- **Source of baked files**: copy from a pinned testbed ref at image build,
  or move the files into dep-dlm-containers? Copying keeps the testbed as the
  single source; moving avoids a cross-repo build input.
- **Registry access** on partner clusters without egress to ghcr: mirror the
  bundle, or ship it in a ConfigMap (`binaryData`, it is small) instead of
  pulling it.
