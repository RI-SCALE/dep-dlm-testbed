# Patches

Minimal patches to upstream components for OIDC-only, token-based transfers.
Each patched file is mounted over the original (bind mount in Compose,
ConfigMap in Kubernetes).

## Tracking

- `overrides/<component>.manifest` maps each patched file to its upstream path.
- `make patches` writes unified diffs to `patches/<component>/` against the pinned
  refs in the Makefile (`RUCIO_REF`, `FTS_REST_REF`). Each ref
  **must match the image** the file is mounted into.
- `make patches-check` fails CI if a patched file changed without regenerated diffs.

Tags: *(fix)* bug fix, PR-ready · *(propose)* needs upstream discussion · *(local)* testbed-only.

## Changes

| File | Change |
|---|---|
| `rucio/oidc.py` | Reintroduces account-based RFC 8693 exchange *(propose)* · per-issuer `get_capabilities()` *(propose)* · discovery without trailing slash, `requested_token_type`, repeated `resource=`, warnings instead of silent failures, HTTP timeouts *(fix)* · raw `claims` for OPA *(local)* · `aud:` scope, `save_subject_token()` *(local)* |
| `rucio/fts3.py` | `account` passed to `request_token`; FTS scope from capabilities; no OIDC token for `s3s` endpoints; submission fails if a storage token cannot be obtained *(propose)* · `unmanaged_tokens` from `oidc.token_strategy` *(local)* |
| `rucio/rse.py` | RSE audience/scope from capabilities (EGI: `audience` RSE attribute + `scope_map`) *(propose)* |
| `rucio/constants.py` | `s3s`, `http`, `root`↔`https` in `SCHEME_MAP` *(fix)* |
| `rucio/authentication.py`, `rucio/common.py` | Token claims exposed in the request environ for the OPA policy *(local)* |
| `fts/middleware.py`, `fts/openidconnect.py` | Issuer kept exactly as the `iss` claim, no added trailing slash; apply or drop together *(fix)* |
| `fts/tokenproviders.py` | Issuer stored as given · client secret no longer logged *(fix)* |
| `fts/JobBuilder.py` | Token on one side, cloud-storage keys on the other *(propose)* |
| `fts/cloudStorage.py`, `fts/cloud.py` | `region`, `sigv4_header_mode` via REST *(propose)* |
| `deploy/compose/Dockerfile.teapot` | StoRM WebDAV 1.13.0 for RFC 9068 `at+jwt` ([GH-158](https://github.com/italiangrid/storm-webdav/issues/158)) *(propose)* · `acl` for the `/data` default ACL *(local)* |
| `deploy/compose/Dockerfile.xrootd` | `xrootd-multiuser` 2.2.1 built against the exact XRootD 5.9.1 devel RPMs (Koji; not packaged for EL9) for per-user file ownership; Koji RPMs are unsigned and used in the build stage only *(local)* |

## Rules

- **Issuers** must match the token's `iss` exactly, trailing slash included.
  Strip the slash only when building URLs.
- **Capabilities**: see [design-doc-001](design/design-doc-001-oidc-capability-profiles.md)
  and [ADR-002](adrs/adr-002-store-oidc-capabilities-in-idpsecrets.md).
- **XRootD user mapping**: `username_claim` alone does not set the request identity;
  XrdSciTokens only sets `request.name` when a `name_mapfile` rule matches
  (`configs/xrootd/<profile>/mapfile.json`, one rule per local account).

## FTS configuration (`init-testbed.sh`)

- `/config/token_providers`: issuer registered with and without trailing slash
  (submit uses raw `iss`; the `t_token` FK needs the slash form).
- `/config/cloud_storage`: S3 storage with `region`/`sigv4_header_mode` and keys for the OIDC `user_dn`.
- `/config/se`: `tpc_support=NONE` on the S3 endpoint (forces streamed copies).

## Forked builds

| Component | Commit | Base | Changes | Upstream |
|---|---|---|---|---|
| davix (`mgajek-cern`) | `16585c2` | 0.8.11 | S3 SigV4 header signing | merged in `devel` (#150), unreleased |
| gfal2 (`mgajek-cern`) | `bb4f211` | 2.23.5 | pass `SIGV4_HEADER_MODE` to davix | not merged |
| fts3 (`nramosga`) | `9d05b26` | 3.14.x after 3.14.4-2 | per-storage S3 `region`/`sigv4_header_mode` · one side token, other side cloud-storage keys · RFC 8707 `resource=` in token exchange, position-independent `aud` match | not merged |
| teapot (`mgajek-cern`) | `f4ab6f1` | 0.23.0 | offline JWT verification + audience check; userinfo-based mapping, `required_entitlements`, `sub` allow-list; POSIX username check; StoRM process lookup by tmpdir, readiness timeout | not merged |
| fts-rest-flask | unpinned | — | no fork; patches target `v3.14.3` | — |
| scitokens-cpp (`mgajek-cern`) | `03f7dd9` | master after 1.4.1 | configurable `validation.ignored_claims` (EGI Check-in claims) | not merged |

- Pin fts-rest-flask to `FTS_REST_REF` so the mounted files match the code they replace.
- Drop the davix fork once #150 is in a release.
