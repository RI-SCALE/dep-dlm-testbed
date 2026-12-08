# Design-006: Token identity mapping on XRootD and Teapot/StoRM WebDAV

- **Status:** In progress (authorization and Teapot per-user mapping done on
  the Keycloak profile)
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
- **XRootD authdb**: receives the token's groups, not the mapped username,
  so `u` rules do not match token users.
- **Teapot rendering**: per-user StoRM instances are rendered from
  `/etc/teapot/application.yml.template` and the package's
  `storage_area.properties.template`, only if missing. Teapot string-replaces
  the bare `name:`, `issuer:`, `sa:`, `iss:` keys, so mounting a finished
  `application.yml` into `user-teapot/` only works for the single shared
  account.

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

**External IdPs** (egi-dev, ls-aai-dev; open): no username claim, so `sub`
is mapped explicitly (XRootD `map_subject = True` + `name_mapfile`, Teapot
`FILE` or `ALISE`). Their tokens lack `wlcg.ver` and are rejected by
scitokens-cpp; they keep `u * /data a` and Teapot `FILE` mapping with a
`jwt-issuer` policy until resolved.

**XRootD** (done for authorization), `scitokens.conf`:

```ini
[Issuer Keycloak]
issuer = https://keycloak:8443/realms/rucio
base_path = /data
username_claim = preferred_username
groups_claim = entitlements
authorization_strategy = group mapping
```

`authdb` (per profile, mounted from `configs/xrootd/<profile>/authdb`):

```
g urn:example:aai.example.org:group:rucio-service:role=member /data a
g urn:example:aai.example.org:group:dep-operator:role=member  /data a
```

Paths are `/data` until projects get their own paths. Decisions are logged
with `acc.audit deny grant`. Pending: xrootd-multiuser (UID/GID).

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

Local accounts are a stand-in for the site directory: the entrypoint creates
the users in `TEAPOT_LOCAL_USERS` in a shared `deprucio` group, allows root
to `sudo` to them, and sets `/data` to group `deprucio`, setgid, default ACL
`g::rwx,o::---`. Files land as `<user>:deprucio -rw-rw----`. This is wider
than the goal (members can modify others' files); the site step replaces it.

**Site** (pending): accounts and project groups synced from the AAI; project
directories `deprucio:<project>`, mode `3770`, default ACL `group::r-x`,
`other::---`. Replaces `TEAPOT_LOCAL_USERS` and the entrypoint ACLs.

**Logging** (pending): `sub`, `act`, entitlement, UID/GID per request.

## Touch points

| File / component | Change | State |
|---|---|---|
| Keycloak realm | `preferred_username`, `entitlements` mappers; no `wlcg.groups`; service-account entitlements | done |
| `scitokens.conf` | `username_claim`, `groups_claim`, `group mapping` | done (keycloak) |
| `authdb` | per-entitlement `g` rules, per profile; audit | done (keycloak) |
| Teapot `config.ini`, `teapot.py` | `KEYCLOAK` mapping; username validation before `sudo` | done (keycloak) |
| Teapot `application.yml.template` | per-profile policies rendered per user; `data.properties` dropped | done |
| Teapot image, entrypoint | `acl`; local accounts, `deprucio` group, setgid/ACL on `/data` | done (stand-in) |
| Teapot chart | `env` (0.1.1) for `TEAPOT_LOCAL_USERS` | done |
| Test tokens (`conftest.py`) | `aud:xrd3`/`aud:xrd4` | done |
| Validation VM (Terraform) | profile `authdb`; Teapot template | done |
| `xrootd.cfg` | multiuser plugin | pending |
| `name_mapfile` | `sub` → local account on external IdPs | pending |
| Endpoint logging | `act`, entitlement, UID/GID | pending |
| Site directory, Lustre dirs | groups sync, ownership, mode, ACLs | pending |

## Fallback / safety behavior

- **Missing or unsafe username claim**: XRootD rejects the token
  (`XrdSciTokensAccess.cc` ~L914–927); Teapot `KEYCLOAK` raises (~L910),
  also for names that fail the POSIX pattern.
- **No matching entitlement**: no authdb rule → deny; StoRM falls through to
  the `anyone` deny policy.
- **Token fails validation**: XRootD `onmissing = passthrough` reaches
  authdb without groups → deny now that `u *` is gone.
- **Unknown local user**: multiuser / `sudo -u` fail; request denied.

## Testing

Done (compose, Keycloak, unmanaged; local build and GHCR image):

- XRootD and Teapot: a user with the entitlement → 207; the same token with
  the entitlement rule removed → 403
- Teapot per-user: `user-<name>` instances rendered with the entitlement
  policy; files owned by the mapped user (`randomaccount`,
  `service-account-rucio`), group `deprucio`, `-rw-rw----`
- `test-rucio-transfers` 6/6 (XRootD, Teapot, cross-protocol, datasets);
  usage reporter
- egi-dev regression (Teapot `FILE` mapping) 6/6
- CI: Helm umbrella, Argo CD and Flux in all profiles

Pending: read-only role, missing username claim, file owner/group/mode with
multiuser, Lustre/POSIX checks, log fields.

## Sequencing

1. Claims per IdP profile: done (Keycloak); external IdPs open
2. Keycloak mappers: done
3. Site: groups, directories, ACLs on a test area
4. XRootD: authorization done; multiuser pending
5. Teapot: done (entitlement policies, `KEYCLOAK` mapping; local accounts
   are a stand-in until step 3)
6. Narrow storage scopes
7. Logging of `act` and entitlement
8. Harden the Rucio exchange patch (`act` claim) and align with upstream
   user delegation; migrate interim data

## Open questions

- Check-in / LS AAI tokens lack `wlcg.ver`: scitokens-cpp option or patch,
  or IdP-side claim?
- Do Check-in / LS AAI service-client tokens carry entitlements (needed for
  authdb and StoRM allow-listing)?
- Does Keycloak userinfo return user and entitlements for exchanged tokens?
- Whose token does Rucio use when several rules share one replica?
- Read-only role on Lustre: separate `-ro` groups or endpoint-only?
- XRootD release in production: are all options above supported there?
- Teapot upstream inactive since 0.23.0: we own the image and patches;
  StoRM WebDAV is upgraded independently (`STORM_VERSION`).
- `TEAPOT_LOCAL_USERS` is static: a new user needs a redeploy until the site
  directory is synced (step 3).
