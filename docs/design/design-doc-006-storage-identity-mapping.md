# Design-006: Token identity mapping on XRootD and Teapot/StoRM WebDAV

- **Status:** Proposed
- **Owner:** DEP DLM
- **Related ADR(s):** [ADR-007](../adrs/adr-007-identity-mapping-on-hpc-storage.md)
  (why), [concept](../concepts/identity-mapping-on-hpc-storage.md) (overview)

## Problem

ADR-007 requires per-user file ownership, entitlement-based access and a
shared project group. Today neither endpoint is configured for it:

- **XRootD** (`scitokens.conf`, `authdb`): `map_subject = True` maps the
  opaque `sub` (e.g. `…@egi.eu`) as username, `default_user = xrootd`,
  `onmissing = passthrough`, and authdb `u * /data a` gives every user full
  access to `/data`. No entitlement is evaluated.
- **Teapot**: `mapping = FILE`; `user-mapping.csv` maps every listed `sub`
  to the shared `teapot` account, which loses attribution. Claims are read
  from userinfo, not the token (`teapot.py` ~L1161).
- **StoRM WebDAV**: reads groups from `groups`, `wlcg.groups`,
  `entitlements` (`GrantedAuthoritiesMapperSupport.java` L24). The deployed
  policy permits `all` on `/**` to any token of the issuer (`jwt-issuer`),
  then denies `anyone`. Storage area has `wlcgScopeAuthzEnabled=true` and
  `anonymousReadEnabled=true`.
- **GID**: no endpoint derives a GID from the token. `xrootd-multiuser`
  (`UserSentry.hh` ~L155–209) and Teapot (`sudo -u`, `teapot.py` ~L490) use
  the user's primary and supplementary groups from the site directory.
- **`act`**: not logged by either endpoint.
- **Token validation**: `u * /data a` masked that tokens failed validation
  (no `aud`; non-WLCG tokens rejected for unknown claims such as `acr`, `azp`).

## Goals

- Username claim → per-user local account; files written as that user
- Entitlement group/role → path and read/write decision at the endpoint
- Files `owner:project -rw-r-----`; members read, cannot modify or delete
  others' files; reaper can delete everything
- A valid scope without the matching entitlement is denied
- `sub`, `act`, entitlement, mapped UID/GID logged per request

## Non-goals

- Rucio token exchange and FTS token forwarding (separate work; this design
  is testable with personal user tokens)
- dCache and EOS (follow once XRootD and StoRM are proven)
- Setting the GID from the token (not supported by any endpoint; solved by
  directory inheritance)
- Role enforcement on Lustre (endpoint only, see open questions)
- Teapot `VO` mode (contradicts ADR-007)

## Design

**Keycloak**: client scope mappers for `preferred_username` and
`entitlements` (AARC-G002 URNs); storage scopes narrowed to the project path
or not issued; userinfo returns both claims.

**External IdPs** (egi-dev, ls-aai-dev): no username claim is available,
so `sub` is mapped explicitly: XRootD `map_subject = True` + `name_mapfile`,
Teapot `FILE` (or `ALISE` once account linking is available). Entitlements
from `entitlements` (Check-in moves away from `eduperson_entitlement`).

**XRootD**, server config:

```
ofs.authlib ++ libXrdAccSciTokens.so config=/etc/xrootd/scitokens.conf
ofs.authorize 1
acc.authdb /etc/xrootd/authdb
# + xrootd-multiuser plugin, umask 027
```

`scitokens.conf`:

```ini
[Global]
audience = https://<endpoint>:1094

[Issuer DEP]
issuer = https://aai.example.org/
base_path = /data
username_claim = preferred_username
groups_claim = entitlements
authorization_strategy = group mapping
# remove map_subject and default_user
```

`authdb` (one line per project and role; URN as group name to be
verified):

```
g urn:example:aai.example.org:group:dep-operator:role=member /data/dep/dep-operator a
g urn:example:aai.example.org:group:project-x:role=member    /data/dep/project-x    rl
```

Remove `u * /data a`; otherwise every token keeps full access. `authdb` receives the token's groups,
not the mapped username: service clients are allow-listed by entitlement (`g`), not by `u` rules.

**Teapot / StoRM**: `config.ini` `mapping = KEYCLOAK` (`FILE` kept only for
service clients); storage area `wlcgScopeAuthzEnabled=false`,
`anonymousReadEnabled=false`. Replace the `jwt-issuer` permit in
`application.yml.template` with one policy per project from a new config
list (entitlement → path → actions), keeping the final `anyone` deny.

**Site**: accounts and project groups synced from the AAI; project
directories `deprucio:<project>`, mode `3770`, default ACL `group::r-x`,
`other::---`.

**Logging**: XRootD and StoRM access logs extended (or post-processed) to
carry `sub`, `act`, entitlement, UID/GID.

## Touch points

| File / component | Change |
|---|---|
| Keycloak realm | `preferred_username`, `entitlements` mappers; narrow scopes |
| `xrootd.cfg` | authdb, multiuser plugin |
| `scitokens.conf` | `username_claim`, `groups_claim`, `authorization_strategy`; drop `map_subject`, `default_user` |
| `authdb` (existing) | drop `u * /data a`; per-project entitlement rules |
| Teapot `config.ini` | `mapping = KEYCLOAK`, project policy list |
| Teapot `templates/application.yml.template` | **code**: group/role policies |
| Teapot `storage_area.properties` | scope authz and anonymous read off |
| Endpoint logging | **code/config**: `act`, entitlement, UID/GID |
| Site directory, Lustre dirs | groups sync, ownership, mode, default ACLs |
| `name_mapfile` (new) | `sub` → local account: service clients; all users on external IdPs |
| Teapot `teapot.py` | **code** (Keycloak only): FILE match first, KEYCLOAK fallback |

## Fallback / safety behavior

- **Missing or unsafe username claim**: XRootD rejects the token
  (`XrdSciTokensAccess.cc` ~L914–927); Teapot raises and does not start an
  instance (`teapot.py` ~L840). Fails closed.
- **No matching entitlement**: no authdb rule → deny; StoRM falls through
  to the `anyone` deny policy.
- **Misspelled `authorization_strategy` value**: logged and ignored
  (~L1365); check the startup log so `capability` is not silently the only
  strategy.
- **Unknown local user**: multiuser / `sudo -u` fail; request denied.
- **Partial rollout**: the interim Rucio service account keeps working via
  its own issuer section or mapping; migrate its data to project groups
  once.

## Testing

- XRootD CI (extend `tests/XRootD`-style setup): tokens for member,
  read-only member, non-member, broad scope without entitlement, missing
  username claim; assert allow/deny and file owner, group, mode
- Teapot robot tests: same matrix against WebDAV
- Lustre/POSIX check: second member reads, cannot modify or delete; reaper
  account deletes
- Log check: every request line has `sub`, `act`, entitlement, UID/GID

## Sequencing

1. Username and entitlement claims per IdP profile
2. Keycloak mappers (scopes unchanged)
3. Site: groups, directories, ACLs on a test area
4. XRootD config + authdb (drop `u *`) + multiuser; run test matrix
5. Teapot `KEYCLOAK` mapping; template patch; run test matrix
6. Narrow storage scopes (or disable scope-based authz)
7. Logging of `act` and entitlement
8. Harden the Rucio exchange patch (`act` claim) and align with upstream user delegation; migrate interim data

## Open questions

- Exact StoRM group principal type name and support for role suffixes
- Does Keycloak userinfo return user and entitlements for exchanged tokens?
- Whose token does Rucio use when several rules share one replica?
- Read-only role on Lustre: separate `-ro` groups or endpoint-only?
- XRootD release in production: are all options above supported there?
