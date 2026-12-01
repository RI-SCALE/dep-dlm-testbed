# Design-010: Ship scripts, configs and the OPA policy as versioned artifacts

- **Status:** Proposed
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
  evaluates, yet lives in a third place and is pushed at runtime by the
  `opa-init` PostSync hook (`scripts/ingest_policies.py`). After an OPA
  restart without a sync, Rucio denies everything until the next sync
  (dep-dlm-deployment README, "Known limitations").
- Every copy is a chance for drift, and each consumer (testbed Compose,
  testbed k8s, deployment chart) mounts the files its own way.

## Goals

- Scripts and fixed configs ship inside the images that run them.
- The OPA policy ships as versioned OCI bundles that OPA loads itself, also
  after a restart: each building block's entrypoint (WP2's `authz.rego`
  first) as its own package from rucio-opa-policy-package, and the
  `opa-ri-scale` library as a separate bundle they share.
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

**2. OPA policy as separate bundles**

Entrypoints and library are separate packages, so other building blocks can
add their own entrypoints with their own rules on the same library:

| Bundle | Repository | Root | Content |
|---|---|---|---|
| `authz` (WP2 entrypoint) | rucio-opa-policy-package | `authz` | `authz.rego` and its unit tests, moved from the testbed |
| `opa-ri-scale` (library) | rucio-opa-policy-package, vendored from RI-SCALE/opa-ri-scale by commit | `dep` | the ODRL evaluation library (`OPA/src/dep`, without its `data.yaml`/`demo.yaml`) |
| further entrypoints | their owners (e.g. rucio-opa-policy-package) | own root each | other building blocks' rules |

RI-SCALE/opa-ri-scale already publishes `ghcr.io/ri-scale/opa-dep`, but
it is not usable as the library bundle: it is private by intent, it also
contains the central ODRL policies (fetched at build time) and
`system/authz` with an introspection client secret, and its `main` tags are
rebuilt every 12 hours, so a tag does not pin the content. The library is
therefore vendored by commit, as the testbed does today
(`mk/authz.mk` `vendor-opa-ri-scale`), and built into a bundle of its own:

```
rucio-opa-policy-package/
  policy/authz/
    authz.rego
    authz_test.rego                # unit tests, moved from the testbed
    .manifest                      # {"roots": ["authz"]}
  policy/vendor/opa-ri-scale/dep/  # OPA/src/dep at OPA_RI_SCALE_REF, without data.yaml/demo.yaml
  policy/vendor/opa-ri-scale/.manifest   # {"roots": ["dep"]}
  Makefile                         # vendor-opa-ri-scale (OPA_RI_SCALE_REF), test-rego
```

CI (rucio-opa-policy-package): `opa test policy/`, then
`opa build -b policy/authz/ -o authz.tar.gz` and
`opa build -b policy/vendor/opa-ri-scale/ -o opa-ri-scale.tar.gz`, pushed on
tags to `ghcr.io/ri-scale/rucio-opa-policy-package/authz:<version>` and
`…/opa-ri-scale:<version>` (public; ORAS, as opa-ri-scale does). Both carry
the Python package's version, so input schema, rules and the tested library
release together. Further entrypoints reuse the library bundle rather than
vendoring it again, so roots never overlap.

OPA config (Compose file, `opa` chart values) loads both; their roots don't
overlap:

```yaml
services:
  ghcr:
    url: https://ghcr.io
    type: oci
bundles:
  authz:
    service: ghcr
    resource: ghcr.io/ri-scale/rucio-opa-policy-package/authz:<version>
    persist: true
    polling: { min_delay_seconds: 300, max_delay_seconds: 600 }
  opa-ri-scale:
    service: ghcr
    resource: ghcr.io/ri-scale/rucio-opa-policy-package/opa-ri-scale:<version>
    persist: true
    polling: { min_delay_seconds: 300, max_delay_seconds: 600 }
```

Both bundles are pinned by the same version (or digest) where OPA is
configured (testbed, `opa` chart values).

**3. ODRL data**

Loaded from a mounted file at OPA start (outside the bundle roots), so it
survives restarts; `opa-init` and `ingest_policies.py` go away once that is
confirmed (see Open questions). Until then `opa-init` pushes only the ODRL
data.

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
| dep-dlm-containers: `rucio-server`, `fts` Dockerfiles | add `bootstrap-db.py`, `gfal2_http_plugin.conf`; release |
| rucio-opa-policy-package | `policy/authz/` with `authz.rego` and its unit tests; `vendor-opa-ri-scale` (moved from the testbed's `mk/authz.mk`); `opa test`; both bundles built and pushed on tags |
| dep-dlm-helm-charts: `opa` chart | values for `services`/`bundles` config and the ODRL data mount; release |
| testbed: `deploy/compose/*`, `deploy/k8s` charts/values | drop the script/config/policy mounts; OPA bundle config; pin bundle version |
| testbed: `mk/authz.mk`, `VENDORED.md` | `vendor-opa-ri-scale` and `OPA_RI_SCALE_REF` move to the policy package; the testbed pins the bundle version |
| testbed: `configs/opa/authz.rego`, its unit tests, `configs/opa/vendor/`, `scripts/rucio/bootstrap-db.py`, `configs/fts/gfal2_http_plugin.conf` | removed after the artifacts are released |
| testbed: `scripts/ingest_policies.py`, `opa-init` | ODRL data only, then removed |
| dep-dlm-deployment: `scripts/sync-from-testbed.sh` | reduced `ALLOW` |
| dep-dlm-deployment: `charts/dep-dlm/templates/jobs.yaml`, `configmaps.yaml` | bootstrap Job runs the baked script; `dep-dlm-scripts` and `opa-policies` ConfigMaps shrink to ODRL data |

## Fallback / safety behavior

- **A bundle not reachable** (registry down, wrong version): without `authz`
  OPA has no decision, without `opa-ri-scale` the entrypoint's references are
  undefined; either way Rucio's `query_opa()` fails closed, denying requests,
  never allowing wrongly. With `persist: true` a restarted OPA uses the last
  activated bundles.
- **Version drift**: both bundles come from one tag of one repository and
  are tested together; they are pinned by version (optionally by digest),
  never `latest`; a mismatch elsewhere shows in the testbed's authz suite.
- **Overlapping roots**: OPA refuses to activate bundles whose roots
  overlap, so a new entrypoint can't silently shadow `authz` or `dep`.
- **Partial rollout**: each step keeps the old path working until the next
  one; the deployment changes only after a testbed tag uses all artifacts.
- **Offline sandbox**: a Compose override can mount `policy/` locally instead
  of the bundle (`opa run -s /policy`) for development without registry access.

## Testing

- rucio-opa-policy-package CI: `opa test policy/` (authz unit tests moved
  from the testbed, plus the vendored library's tests); a smoke test that
  loads both built bundles in `opa run` and evaluates a sample input.
- Testbed CI (Compose and k8s sandbox): the existing authz suite and E2E,
  now against the bundle and the images.
- Testbed staging: E2E; plus an OPA restart without a sync, then a request
  that must still be allowed (covers the current known limitation).
- dep-dlm-deployment: on-prem and GKE reference E2E after the promotion.

## Sequencing

1. rucio-opa-policy-package: move `authz.rego`, its unit tests and
   `vendor-opa-ri-scale` (at the testbed's `OPA_RI_SCALE_REF`); CI; release
   the first `authz` and `opa-ri-scale` bundles.
2. dep-dlm-helm-charts: `opa` chart config for several bundles and the ODRL
   mount; release.
3. dep-dlm-containers: bake `bootstrap-db.py` and `gfal2_http_plugin.conf`; release.
4. Testbed: switch Compose and k8s to the bundles and images, confirm ODRL
   data loading, drop the mounts and files; CI and staging green; tag.
5. dep-dlm-deployment: `make sync` with the reduced list, bump chart and
   image versions, adapt `jobs.yaml`; reference E2Es; release.

## Open questions

- **A public library bundle upstream**: if RI-SCALE/opa-ri-scale ever
  publishes `dep/` alone, public and with immutable tags, the vendored copy
  can go. Separately, its `opa-dep` bundle embeds the IAM introspection
  client secret (`system/authz/policy/data.yaml`); raise with its maintainers
  that it belongs in OPA's configuration instead.
- **ODRL data at startup**: does OPA keep locally loaded data alongside
  activated bundles when the roots don't overlap (`odrl` vs `authz`/`dep`)? If
  not, ODRL data becomes a second, per-environment bundle or stays with
  `opa-init`.
- **Does `ingest_policies.py` transform the ODRL data** before pushing it? If
  so, that step moves into the policy package's build or into OPA.
- **Source of baked files**: copy from a pinned testbed ref at image build,
  or move the files into dep-dlm-containers? Copying keeps the testbed as the
  single source; moving avoids a cross-repo build input.
- **Registry access** on partner clusters without egress to ghcr: mirror the
  bundle, or fall back to a mounted bundle file.
