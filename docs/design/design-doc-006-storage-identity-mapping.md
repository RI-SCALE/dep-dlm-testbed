# Design-006: Token identity mapping on XRootD and Teapot/StoRM WebDAV

- **Status:** In progress. Keycloak profile: done on both endpoints. External
  IdPs (egi-dev, ls-aai-dev): Teapot done; XRootD done for service clients,
  users pending (userinfo). Site directory pending.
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
  | Username, entitlements in token | no (opaque `<hex>@egi.eu`) | no |
  | userinfo | `preferred_username`, `entitlements` | `preferred_username`, `eduperson_entitlement`; 403 for service tokens |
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

- **Service clients** (incl. identities FTS presents): by `iss` + `sub` to a
  fixed local account (`egi-rucio`, `lsaai-rucio`). Teapot `sub_mapping_file`;
  XRootD `mapfile.json` `sub` rules + authdb `u` rules.
- **Users**: `preferred_username` and entitlements from userinfo (cached by
  token hash until `exp`; any failure denies).
- **Audience**: requested via `resource` (Rucio `resource_param`); endpoints
  check `aud`.

**XRootD**

- Keycloak profile (done): `username_claim = preferred_username`,
  `groups_claim = entitlements`, `authorization_strategy = group mapping`,
  `name_mapfile` (username → account), authdb `g <entitlement> /data a`.
- External IdPs (services done): `authorization_strategy = mapping`,
  `name_mapfile` with `sub` rules, authdb `u <account> /data a`.
- Token validation: the image builds scitokens-cpp from our fork
  (`validation.ignored_claims`) behind the EPEL soname; the claim list is set
  per profile via `SCITOKEN_CONFIG_VALIDATION_IGNORED_CLAIMS` (egi-dev: `acr`,
  `azp`, `auth_time`, `eduperson_assurance`, `sid`, `voperson_id`,
  `preferred_username`, `typ`; empty elsewhere). No XRootD code change.
- Users on external IdPs (pending): userinfo enrichment in XrdSciTokens
  (`mgajek-cern/xrootd`, opt-in per issuer), then `name_mapfile` and authdb
  as for Keycloak.
- xrootd-multiuser (`umask 0027`) writes files as the mapped account; built
  from source against the XRootD 5.9.1 devel RPMs.

**Teapot / StoRM** (done): image built from the fork `mgajek-cern/teapot`.
`config.ini`: `mapping = KEYCLOAK`, `offline_verification = true`; external
IdPs add `userinfo`, `required_entitlements`, `sub_mapping_file`. Usernames
must be POSIX-safe before `sudo -u`. StoRM policies per profile: `jwt-group`
on entitlements (Keycloak) or `jwt-issuer` with the entitlement enforced by
Teapot (external IdPs); open grants off in the storage area template.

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
| XRootD `scitokens.conf`, `mapfile.json`, authdb, cfg | Keycloak: group mapping; external IdPs: `sub` mapping; multiuser on all | done |
| XRootD image | xrootd-multiuser; scitokens-cpp fork | done |
| scitokens-cpp fork | configurable `validation.ignored_claims` | done |
| XrdSciTokens fork | userinfo enrichment for users | pending |
| Teapot fork + image | offline verification, userinfo, entitlements, `sub` mapping (opt-in) | done |
| Teapot `config.ini`, templates | per profile | done |
| Images, entrypoints | `acl`, `local-accounts.sh`, `deprucio`, setgid/ACL | done (stand-in) |
| Helm, GitOps, Terraform | profile configs, scitokens env | in progress |
| `verify-idp-token.sh` | token and userinfo claims per profile | done |
| Logging, site directory | | pending |

## Fallback / safety

- Unsafe or missing username → rejected (XRootD, Teapot)
- No mapfile rule → no `request.name` → authdb deny
- No matching entitlement → deny (authdb, Teapot 403, StoRM `anyone` deny)
- Invalid token → deny (XRootD passthrough without rules; Teapot 401)
- Unknown local user → `sudo` / multiuser fail → deny
- userinfo error, `sub` mismatch, missing claims → deny, not cached
- Teapot without `offline_verification` → upstream flaat; exchanged tokens fail

## Testing

Done:
- Keycloak: entitlement → 207; rule removed → 403; files owned by mapped
  user on both endpoints
- `test-rucio-transfers` 6/6 on keycloak, egi-dev, ls-aai-dev (Teapot)
- Teapot external IdPs: users → `mgajek-cern` / `marvin-gajek`, services →
  `egi-rucio` / `lsaai-rucio`; entitlement removed → 403; flaat default → 201
- scitokens-cpp: unit tests for `validation.ignored_claims`; image check
- CI: Compose, Helm, Argo CD, Flux; daily `verify-idp-token`

Pending: XRootD transfers on egi-dev / ls-aai-dev with the new image, XRootD
users via userinfo, read-only role, Lustre checks, log fields.

## Sequencing

1. Claims per IdP: done
2. Keycloak mappers: done
3. Site: groups, directories, ACLs on a test area
4. XRootD (Keycloak): done
5. Teapot (Keycloak): done
5a. External IdPs: Teapot done; XRootD services done; next XrdSciTokens
    userinfo, then Helm/GitOps/Terraform and the validation VM
6. Narrow storage scopes
7. Logging of `act` and entitlement
8. Harden the Rucio exchange patch; align with upstream delegation

## Changes during implementation

- Teapot: fork built into the image instead of a mounted patch; all new
  behaviour opt-in, flaat stays the default.
- Exchanged EGI tokens fail userinfo and introspection, so FTS identities
  are mapped by `iss` + `sub`.
- scitokens-cpp: a configurable ignored-claims list instead of a relaxed
  token profile; no XRootD change needed for validation.

## Open questions

- Does LS AAI userinfo accept exchanged tokens? Do IdPs rate-limit per-token
  userinfo calls?
- Delegated transfers on EGI: userinfo rejects exchanged tokens, so per-user
  mapping needs claims in the token or a `sub` mapping.
- No `act` from Check-in or LS AAI: `act` logging depends on the Rucio
  exchange patch or IdP support.
- Upstream: Teapot ([#71](https://github.com/interTwin-eu/teapot/issues/71),
  four PRs agreed); scitokens-cpp PR; XrdSciTokens userinfo needs discussion.
- XRootD 5.x keeps a mapped `request.name` on the connection (fixed in v6.2.2,
  `7b0a50e42`); production needs the fix.
- Koji RPMs are unsigned (build stage only); pin checksums for production.
- `LOCAL_USERS` and `mapfile.json` are static until the site directory sync.
- Read-only role on Lustre: separate `-ro` groups or endpoint-only?
