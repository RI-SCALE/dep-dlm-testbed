# Design-006: Token identity mapping on XRootD and Teapot/StoRM WebDAV

- **Status:** In progress (authorization and per-user mapping done on both
  endpoints for the Keycloak profile; external IdPs via userinfo and site
  directory open)
- **Owner:** DEP DLM
- **Related ADR(s):** [ADR-007](../adrs/adr-007-identity-mapping-on-hpc-storage.md)
  (why), [concept](../concepts/identity-mapping-on-hpc-storage.md) (overview)

## Problem

ADR-007 requires per-user file ownership, entitlement-based access and a
shared project group. Before this design, neither endpoint enforced it:

- **XRootD**: `map_subject = True` mapped the opaque `sub`, `default_user =
  xrootd`, and authdb `u * /data a` gave every user full access to `/data`.
- **Teapot**: `mapping = FILE`; `user-mapping.csv` maps every listed `sub`
  to the shared `teapot` account, which loses attribution.
- **StoRM WebDAV**: the policy permitted any token of the issuer
  (`jwt-issuer`); scope-based, anonymous and authenticated read were on.
- **GID**: no endpoint derives a GID from the token. `xrootd-multiuser`
  (`UserSentry.hh` ~L155–209) and Teapot (`sudo -u`, `teapot.py` ~L490) use
  the user's groups from the site directory.
- **`act`**: not logged by either endpoint.

Found while implementing:

- **Masked validation**: `u * /data a` hid that tokens failed validation
  (no `aud`; tokens without `wlcg.ver` are parsed under the strict SciTokens
  profile and rejected for unknown claims such as `acr`, `azp`).
- **StoRM defaults**: `orgsGrantReadPermission`/`orgsGrantWritePermission`
  (true) grant any token of a listed `orgs` issuer full access, bypassing
  the policies, like `u *` on XRootD.
- **StoRM group claim**: only the first group claim present is used
  (`groups`, `wlcg.groups`, `entitlements`; `StormJwtAuthoritiesConverter`).
  A token with `wlcg.groups` never has its entitlements evaluated.
- **XRootD identity**: `username_claim` alone does not set the request
  identity. XrdSciTokens sets `request.name` only when a `name_mapfile` rule
  matches (`get_username(path)`, `XrdSciTokensAccess.cc` ~L612, ~L639); the
  logged `mapped_username` is just the claim. Without a rule, authdb `u`
  rules never match and xrootd-multiuser sees an anonymous client.
- **Teapot rendering**: per-user StoRM instances are rendered from
  `/etc/teapot/application.yml.template` and the package's
  `storage_area.properties.template`, only if missing. Teapot string-replaces
  the bare `name:`, `issuer:`, `sa:`, `iss:` keys, so mounting a finished
  `application.yml` into `user-teapot/` only works for the single shared
  account.
- **External IdP tokens** (`verify-idp-token.sh`, user tokens via authorization
  code, service tokens via client_credentials):

  | | EGI Check-in (dev) | LS AAI |
  |---|---|---|
  | `typ` | `JWT` | `at+jwt` |
  | `aud` | none by default; set via `resource` (service tokens, exchange; user tokens untested) | client ID for users; requested audiences for services and exchange |
  | `wlcg.ver` | no | no |
  | Username in token | opaque hash `<hex>@egi.eu`; services `service-account-<uuid>` (52 chars) | none |
  | Entitlements in token | no; userinfo only (users; services on request via checkin-support) | no; services cannot be group members |
  | userinfo | POSIX-safe `preferred_username`, `entitlements` | POSIX-safe `preferred_username`, `eduperson_entitlement`; 403 for service tokens |
  | `act` after token exchange | none | none |
  | Refresh tokens | not for client_credentials or exchange | client_credentials, refresh grant and exchange |

  Offline, only `sub` is usable; username and entitlements are available
  via userinfo only. Rucio already falls back to userinfo (OPA policy
  package); the storage endpoints do not.

## Goals

- Username claim → per-user local account; files written as that user
- Entitlement → path and read/write decision at the endpoint
- Files `owner:project -rw-r-----`; members read, cannot modify or delete
  others' files; reaper can delete everything
- A valid token without the matching entitlement is denied
- `sub`, `act`, entitlement, mapped UID/GID logged per request

## Non-goals

- Rucio token exchange and FTS token forwarding (separate work)
- dCache and EOS (follow once XRootD and StoRM are proven)
- Setting the GID from the token (solved by directory inheritance)
- Role enforcement on Lustre (endpoint only, see open questions)
- Teapot `VO` mode (contradicts ADR-007)

## Design

Entitlements (AARC-G002 URNs) are the single authorization source on every
endpoint and IdP; group paths (`wlcg.groups`) are not used.

**Keycloak** (done): the `entitlements` client scope maps `entitlements` and
`preferred_username`; the `wlcg` scope keeps `wlcg.ver` (required by
scitokens-cpp) but no `wlcg.groups`. The `fts` client has the `entitlements`
scope, so FTS-exchanged tokens carry both claims. Service accounts carry
their own entitlement (`rucio-service`, `fts-service`, `usage-reporter`) and
`preferred_username = service-account-<client>`.

**External IdPs** (egi-dev, ls-aai-dev; open): endpoints enrich the token
from userinfo, so no IdP changes are needed. Developed in our forks first,
upstreamed once validated:

- **scitokens-cpp** (`RI-SCALE/scitokens-cpp`): per-issuer validation
  profile for RFC 9068 / non-WLCG tokens (no `wlcg.ver`, unknown claims
  allowed).
- **XRootD** (`XrdSciTokens`, `mgajek-cern/xrootd`): after validation,
  fetch userinfo, take `preferred_username` and `entitlements` /
  `eduperson_entitlement` as username and groups, then apply `name_mapfile`
  and authdb as for Keycloak. Opt-in per issuer (e.g. `userinfo = true`).
- **Teapot** (`teapot.py` patch): map `sub` via userinfo to the username
  and enforce the entitlement in Teapot before starting or proxying to the
  user's StoRM instance; StoRM keeps a `jwt-issuer` permit, since `jwt-group`
  reads the token only.
- **Cache**: userinfo results cached by token hash until `exp`; one call
  per new token. Failure or missing claims → deny.
- **Audience**: EGI sets `aud` only via `resource` (Rucio capabilities
  `resource_param`); LS AAI adds the requested audiences. Endpoints keep
  the `aud` check.
- **Service clients**: userinfo is unavailable (LS AAI) or carries no
  entitlement, so service clients are listed by `iss` + `sub` (mapfile
  `sub` rules, authdb `u`, Teapot `user-mapping.csv`).

Until then they keep `u * /data a` and Teapot `FILE` mapping with a
`jwt-issuer` policy. If the IdPs later put username and entitlements into
access tokens, the userinfo step is skipped and the Keycloak configuration
applies unchanged.

**XRootD** (done on the Keycloak profile), `scitokens.conf`:

```ini
[Issuer Keycloak]
issuer = https://keycloak:8443/realms/rucio
base_path = /data
username_claim = preferred_username
groups_claim = entitlements
authorization_strategy = group mapping
name_mapfile = /etc/xrootd/mapfile.json
```

`mapfile.json` maps each local account by username (rules support
`username`, `sub`, `group`, `path`):

```json
[
  {"username": "randomaccount",         "result": "randomaccount"},
  {"username": "service-account-rucio", "result": "service-account-rucio"}
]
```

`authdb` (per profile, mounted from `configs/xrootd/<profile>/authdb`):

```
g urn:example:aai.example.org:group:rucio-service:role=member /data a
g urn:example:aai.example.org:group:dep-operator:role=member  /data a
```

Paths are `/data` until projects get their own paths. Decisions are logged
with `acc.audit deny grant`. The Keycloak `xrdrucio-scitokens.cfg` loads
xrootd-multiuser (`ofs.osslib ++ libXrdMultiuser.so`, `ofs.ckslib *
libXrdMultiuser.so`, `multiuser.umask 0027`), so files are written as the
mapped user. `Dockerfile.xrootd` builds the plugin (2.2.1, not packaged for
EL9) against the exact XRootD 5.9.1 devel RPMs from Fedora Koji. XRootD
starts as root and drops to `xrootd` (`-R`), keeping `CAP_SETUID`/`CAP_SETGID`
permitted; no extra capabilities are needed.

**Teapot / StoRM** (done on the Keycloak profile): `config.ini` sets
`mapping = KEYCLOAK`; Teapot maps `preferred_username` to a local account and
starts one StoRM instance per user via `sudo -u`. The patched `teapot.py`
rejects usernames that are not POSIX-safe (`[a-z_][a-z0-9_.-]{0,31}`) before
`sudo`.

Policies live in a per-profile `application.yml.template` (mounted at
`/etc/teapot/application.yml.template`), rendered per user: permit by
`jwt-group` on entitlement URNs, then deny `anyone`. External IdP profiles use
the same mechanism with a `jwt-issuer` permit. The storage area comes from the
package template, which already has the open grants off:

```properties
fineGrainedAuthzEnabled=true
wlcgScopeAuthzEnabled=false
anonymousReadEnabled=false
authenticatedReadEnabled=false
orgsGrantReadPermission=false
orgsGrantWritePermission=false
voMapEnabled=false
```

**Local accounts** (both endpoints) are a stand-in for the site directory:
`scripts/common/local-accounts.sh` creates the users in `LOCAL_USERS` in a
shared `deprucio` group and sets `/data` to group `deprucio`, setgid, default
ACL `g::rwx,o::---`; Teapot additionally allows root to `sudo` to them.
Files land as `<user>:deprucio`, `-rw-rw----` (direct uploads) or
`-rw-r-----` (XRootD TPC writes, where the umask applies). Group-writable is
wider than the goal; the site step replaces it.

**Site** (pending): accounts and project groups synced from the AAI; project
directories `deprucio:<project>`, mode `3770`, default ACL `group::r-x`,
`other::---`. Replaces `LOCAL_USERS`, `mapfile.json` and the entrypoint ACLs.

**Logging** (pending): `sub`, `act`, entitlement, UID/GID per request.

## Touch points

| File / component | Change | State |
|---|---|---|
| Keycloak realm | `preferred_username`, `entitlements` mappers; no `wlcg.groups`; service-account entitlements | done |
| `scitokens.conf` | `username_claim`, `groups_claim`, `group mapping`, `name_mapfile` | done (keycloak) |
| `mapfile.json` | username → local account | done (keycloak) |
| `authdb` | per-entitlement `g` rules, per profile; audit | done (keycloak) |
| `xrdrucio-scitokens.cfg` | per profile; multiuser plugin and umask | done (keycloak) |
| XRootD image (`Dockerfile.xrootd`), chart | xrootd-multiuser build; GHCR image; `env` (0.1.1) | done |
| Teapot `config.ini`, `teapot.py` | `KEYCLOAK` mapping; username validation before `sudo` | done (keycloak) |
| Teapot `application.yml.template` | per-profile policies rendered per user; `data.properties` dropped | done |
| Images, entrypoints | `acl`; shared `local-accounts.sh`, `deprucio` group, setgid/ACL on `/data` | done (stand-in) |
| Teapot chart | `env` (0.1.1) for `LOCAL_USERS` | done |
| Test tokens (`conftest.py`) | `aud:xrd3`/`aud:xrd4` | done |
| Validation VM (Terraform) | profile `authdb`; Teapot template | done |
| scitokens-cpp fork | validation profile without `wlcg.ver` | pending |
| XrdSciTokens (xrootd fork) | userinfo enrichment, cache, opt-in per issuer | pending |
| `teapot.py` | userinfo mapping and entitlement check; `sub` list for service clients | pending |
| External IdP profiles | `scitokens.conf`, `mapfile.json` (`sub` for services), authdb, multiuser, `LOCAL_USERS`, Teapot template | pending |
| `verify-idp-token.sh` | token and userinfo claims per profile and flow | done |
| Endpoint logging | `act`, entitlement, UID/GID | pending |
| Site directory, Lustre dirs | groups sync, ownership, mode, ACLs | pending |

## Fallback / safety behavior

- **Missing or unsafe username claim**: XRootD rejects the token
  (`XrdSciTokensAccess.cc` ~L914–927); Teapot `KEYCLOAK` raises (~L910),
  also for names that fail the POSIX pattern.
- **Username without a mapfile rule**: no `request.name`; group rules still
  apply, the file is written as `xrootd`.
- **No matching entitlement**: no authdb rule → deny; StoRM falls through to
  the `anyone` deny policy.
- **Token fails validation**: XRootD `onmissing = passthrough` reaches
  authdb without groups → deny now that `u *` is gone.
- **Unknown local user**: multiuser / `sudo -u` fail; request denied.
- **userinfo unreachable, error or no usable claims**: deny; nothing is
  cached on failure.

## Testing

Done (compose, Keycloak, unmanaged; local build and GHCR image):

- XRootD and Teapot: a user with the entitlement → 207; the same token with
  the entitlement rule removed → 403
- Teapot per-user: `user-<name>` instances rendered with the entitlement
  policy; files owned by the mapped user (`randomaccount`,
  `service-account-rucio`), group `deprucio`, `-rw-rw----`
- XRootD per-user: direct PUT and HTTP-TPC files owned by the mapped user,
  group `deprucio` (`-rw-rw----` / `-rw-r-----`); multiuser logs
  `Switching FS uid for user …`
- `test-rucio-transfers` 6/6 (XRootD, Teapot, cross-protocol, datasets);
  usage reporter
- egi-dev regression (Teapot `FILE` mapping) 6/6
- CI: Compose, Helm umbrella, Argo CD and Flux in all profiles
- `verify-idp-token` (daily workflow, client_credentials) for egi-dev and
  ls-aai-dev; user tokens checked manually (`FLOW=code`)

Pending: read-only role, missing username claim, Lustre/POSIX checks, log
fields.

## Sequencing

1. Claims per IdP profile: done (Keycloak); external IdPs analysed
   (`verify-idp-token.sh`), userinfo enrichment chosen (5a)
2. Keycloak mappers: done
3. Site: groups, directories, ACLs on a test area
4. XRootD: done (entitlement authorization, `name_mapfile`, multiuser; local
   accounts are a stand-in until step 3)
5. Teapot: done (entitlement policies, `KEYCLOAK` mapping; local accounts
   are a stand-in until step 3)
5a. External IdPs: scitokens-cpp profile, XrdSciTokens and Teapot userinfo
   enrichment in forks; egi-dev and ls-aai-dev profiles; upstream issues and
   PRs once validated
6. Narrow storage scopes
7. Logging of `act` and entitlement
8. Harden the Rucio exchange patch (`act` claim) and align with upstream
   user delegation; migrate interim data

## Open questions

- Do Check-in / LS AAI userinfo endpoints accept exchanged tokens (FTS),
  and do they rate-limit per-token calls from storage nodes?
- Neither Check-in nor LS AAI adds `act` to exchanged tokens: delegation
  is invisible at the endpoints, so `act` logging (step 7) depends on the
  Rucio exchange patch or IdP support.
- Does Keycloak userinfo return user and entitlements for exchanged tokens?
- Would the IdPs put username and entitlements into access tokens (removes
  the userinfo dependency)? Asked; not required.
- Upstream acceptance: scitokens-cpp profile option likely; userinfo in
  XrdSciTokens needs discussion with the XRootD team.
- Whose token does Rucio use when several rules share one replica?
- Read-only role on Lustre: separate `-ro` groups or endpoint-only?
- XRootD 5.x keeps a mapped `request.name` on the connection, so a later
  request without a token inherits it (fixed upstream in v6.2.2,
  `7b0a50e42`). Production needs a release with the fix.
- Koji RPMs (build stage only) are unsigned; pin checksums or use a signed
  mirror for production builds.
- `LOCAL_USERS` and `mapfile.json` are static: a new user needs a redeploy
  until the site directory is synced (step 3).
- Teapot upstream inactive since 0.23.0: we own the image and patches;
  StoRM WebDAV is upgraded independently (`STORM_VERSION`).
