# Design-006: Token identity mapping on XRootD and Teapot/StoRM WebDAV

- **Status:** In progress. Keycloak profile: done on both endpoints. External
  IdPs (egi-dev, ls-aai-dev): Teapot done; XRootD done for service clients
  and for users by entitlement. Per-user XRootD accounts for external IdPs
  and site directory pending.
- **Owner:** DEP DLM
- **Related:** [ADR-007](../adrs/adr-007-identity-mapping-on-hpc-storage.md)
  (why), [concept](../concepts/identity-mapping-on-hpc-storage.md) (overview)

## Problem

ADR-007 requires per-user file ownership, entitlement-based access and a
shared project group. Before this design:

- **XRootD**: `u * /data a` gave every token full access; files written as
  `xrootd`.
- **Teapot**: every `sub` mapped to the shared `teapot` account.
- **StoRM WebDAV**: any token of the issuer was permitted.
- No endpoint logged `act`.

Found while implementing:

- **Masked validation**: `u *` hid that tokens failed validation (no `aud`;
  without `wlcg.ver`, scitokens-cpp rejects unknown claims such as `acr`).
- **StoRM**: `orgsGrant*Permission=true` bypasses the policies; only the
  first group claim (`groups`, `wlcg.groups`, `entitlements`) is evaluated.
- **XRootD identity**: XrdSciTokens sets `request.name` only when a
  `name_mapfile` rule matches; otherwise authdb `u` rules never match.
- **Teapot**: renders per-user StoRM configs from templates; authenticates
  through flaat (userinfo), which rejects FTS's exchanged tokens.
- **External IdP tokens** (`verify-idp-token.sh`):

  | | EGI Check-in (dev) | LS AAI |
  |---|---|---|
  | `typ` | `JWT` | `at+jwt` |
  | `aud` | only via `resource` | client ID (users); `resource` audiences |
  | Username, entitlements in token | no (`preferred_username` = opaque `<hex>@egi.eu`) | no |
  | userinfo | `preferred_username`; entitlements named after the scope (`eduperson_entitlement` or `entitlements`) | `preferred_username`, `eduperson_entitlement`; 403 for service tokens |
  | Exchanged tokens: userinfo / introspection | 401 / `active: false` | untested |
  | `act` after exchange | none | none |
  | Refresh tokens | not for client_credentials or exchange | yes |

  Offline only `sub` is usable; username and entitlements come from userinfo,
  and on EGI not for exchanged tokens.

## Goals

- Username → per-user local account; files written as that user
- Entitlement → path and read/write decision at the endpoint
- Files `owner:project -rw-r-----`; members read only; reaper deletes
- Valid token without the entitlement → denied
- `sub`, `act`, entitlement, UID/GID logged per request

## Non-goals

Rucio token exchange and FTS forwarding; dCache and EOS; GID from the token
(directory inheritance); role enforcement on Lustre; Teapot `VO` mode.

## Design

Entitlements (AARC-G002 URNs) are the single authorization source; group
paths (`wlcg.groups`) are not used.

**Keycloak** (done): `entitlements` scope maps `entitlements` and
`preferred_username`; `wlcg` scope keeps `wlcg.ver`; service accounts carry
their own entitlement and `preferred_username = service-account-<client>`.

**External IdPs**: no IdP changes; endpoints verify offline and map:

| | XRootD | Teapot |
|---|---|---|
| Users (UID) | entitlement from userinfo → shared `dependuser` (interim) | `preferred_username` from userinfo → own account |
| Services (UID) | `iss` + `sub` → `egi-rucio` / `lsaai-rucio` (mapfile `sub` rule) | same (`sub_mapping_file`) |
| Access | authdb rules | `required_entitlements` (deny without) |
| GID | site: account group + setgid directory | same |

Userinfo is cached until `exp`; failures deny. Audience: requested via
`resource` (Rucio `resource_param`); endpoints check `aud`.

**XRootD**

- Keycloak profile (done): `username_claim = preferred_username`,
  `groups_claim = entitlements`, `authorization_strategy = group mapping`,
  `name_mapfile` (username → account), authdb `g <entitlement> /data a`.
- External IdPs, services (done): `authorization_strategy = mapping`,
  `name_mapfile` with `sub` rules, authdb `u <account> /data a`.
- External IdPs, users (done): XrdSciTokens fork with `userinfo_endpoint`
  and `groups_claim = eduperson_entitlement` (opt-in per issuer); `group`
  rule → `dependuser`. Not per user: EGI tokens carry `preferred_username`
  only as an opaque hash, and LS AAI userinfo rejects service tokens (403),
  so `username_claim` would deny them.
- Token validation: scitokens-cpp fork (`validation.ignored_claims`); the
  claim list is set per profile via `SCITOKEN_CONFIG_VALIDATION_IGNORED_CLAIMS`
  (egi-dev: `acr`, `azp`, `auth_time`, `eduperson_assurance`, `sid`,
  `voperson_id`, `preferred_username`, `typ`; empty elsewhere).
- Image: XRootD 6.2.2 built from source (fork), scitokens-cpp fork and
  xrootd-multiuser (`umask 0027`, writes files as the mapped account).

**Teapot / StoRM** (done): image built from the fork `mgajek-cern/teapot`.
`config.ini`: `mapping = KEYCLOAK`, `offline_verification = true`; external
IdPs add `userinfo`, `required_entitlements`, `sub_mapping_file`. Users map
per user (`preferred_username` from userinfo, POSIX-safe before `sudo -u`);
services fall back to `sub_mapping_file`. StoRM policies per profile:
`jwt-group` on entitlements (Keycloak) or `jwt-issuer` with the entitlement
enforced by Teapot (external IdPs); open grants off in the storage area
template.

**Local accounts** (stand-in): `local-accounts.sh` creates `LOCAL_USERS` in
group `deprucio`; `/data` setgid with default ACL. Files land as
`<user>:deprucio`, `-rw-rw----` (uploads) or `-rw-r-----` (XRootD TPC).

**Site** (pending): accounts and project groups synced from the AAI; project
dirs `deprucio:<project>`, mode `3770`, default ACL `group::r-x`. Replaces
`LOCAL_USERS`, `mapfile.json` and the entrypoint ACLs.

**Logging** (pending): `sub`, `act`, entitlement, UID/GID per request.

## Touch points

| Component | Change | State |
|---|---|---|
| Keycloak realm | username/entitlement mappers, service-account entitlements | done |
| XRootD `scitokens.conf`, `mapfile.json`, authdb, cfg | Keycloak: group mapping; external IdPs: `sub` (services) and entitlement (users) mapping; multiuser on all | done |
| XRootD image | XRootD 6 from source; scitokens-cpp fork; xrootd-multiuser | done |
| scitokens-cpp fork | configurable `validation.ignored_claims` | done |
| XrdSciTokens fork | userinfo enrichment (groups; username if missing) | done |
| Teapot fork + image | offline verification, userinfo, entitlements, `sub` mapping (opt-in) | done |
| Teapot `config.ini`, templates | per profile | done |
| Images, entrypoints | `acl`, `local-accounts.sh`, `deprucio`, setgid/ACL | done (stand-in) |
| Helm, GitOps, Terraform | profile configs, scitokens env, image tags | in progress |
| `verify-idp-token.sh` | token and userinfo claims, groups claim, mapfile stubs | done |
| Logging, site directory | | pending |

## Fallback / safety

- Unsafe or missing username → rejected (XRootD, Teapot)
- No mapfile rule → no `request.name` → authdb deny
- No matching entitlement → deny (authdb, Teapot 403, StoRM `anyone` deny)
- Invalid token → deny (XRootD passthrough without rules; Teapot 401)
- Unknown local user → `sudo` / multiuser fail → deny
- userinfo error, `sub` mismatch → deny (username) or no groups (XRootD
  groups lookup), not cached
- Teapot without `offline_verification` → upstream flaat; exchanged tokens fail

## Testing

Done:
- Keycloak: entitlement → 207; rule removed → 403; files owned by mapped
  user on both endpoints
- `test-rucio-transfers` on keycloak, egi-dev, ls-aai-dev (Teapot); egi-dev
  with the XRootD 6 image
- Teapot external IdPs: users → `mgajek-cern` / `marvin-gajek`, services →
  `egi-rucio` / `lsaai-rucio`; entitlement removed → 403; flaat default → 201
- XRootD egi-dev and ls-aai-dev users: userinfo entitlements →
  `dependuser`; PROPFIND 207, MKCOL/PUT/GET/DELETE as `dependuser:deprucio`
  (egi-dev); service tokens unchanged
- XrdSciTokens: `userinfo.bats` and the authz suite green
- scitokens-cpp: unit tests for `validation.ignored_claims`; image check
- CI: Compose, Helm, Argo CD, Flux; daily `verify-idp-token`

Pending: root:// (ztn) on XRootD 6 (`probe-xrootd`), per-user XRootD
accounts for external IdPs, read-only role, Lustre checks, log fields.

## Sequencing

1. Claims per IdP: done
2. Keycloak mappers: done
3. Site: groups, directories, ACLs on a test area
4. XRootD (Keycloak): done
5. Teapot (Keycloak): done
5a. External IdPs: Teapot done; XRootD services and users (entitlement)
    done; next Helm/GitOps/Terraform and the validation VM
6. Narrow storage scopes
7. Logging of `act` and entitlement
8. Harden the Rucio exchange patch; align with upstream delegation

## Changes during implementation

- Teapot: fork built into the image instead of a mounted patch; all new
  behaviour opt-in, flaat stays the default.
- Exchanged EGI tokens fail userinfo and introspection, so FTS identities
  are mapped by `iss` + `sub`.
- scitokens-cpp: a configurable ignored-claims list instead of a relaxed
  token profile.
- XRootD: built from source (6.2.2) instead of patching the 5.9.1 RPMs;
  external-IdP users map by entitlement to a shared account, not per user.

## Open questions

- Does LS AAI userinfo accept exchanged tokens? Do IdPs rate-limit per-token
  userinfo calls?
- Delegated transfers on EGI: userinfo rejects exchanged tokens, so per-user
  mapping needs claims in the token or a `sub` mapping.
- No `act` from Check-in or LS AAI: `act` logging depends on the Rucio
  exchange patch or IdP support.
- Per-user XRootD accounts on external IdPs: static mapfile rules (site
  directory sync) or a fork extension (prefer the userinfo username, `sub`
  fallback, direct mapping as in xrootd/xrootd#2574)?
- Upstream (the testbed pins the forks until released, then switches to the
  upstream releases and rebuilds the images): Teapot
  [#71](https://github.com/interTwin-eu/teapot/issues/71) (four PRs agreed),
  scitokens-cpp [#233](https://github.com/scitokens/scitokens-cpp/issues/233),
  XRootD [#3078](https://github.com/xrootd/xrootd/issues/3078).
- `LOCAL_USERS` and `mapfile.json` are static until the site directory sync.
- Read-only role on Lustre: separate `-ro` groups or endpoint-only?
