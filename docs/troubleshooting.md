# Troubleshooting

Where to look first. `make logs SERVICES="<svc>"` works on Compose and k8s.
Config reference: [patches.md](patches.md); IdP specifics: [runbook 02](runbooks/02-bring-your-own-idp.md).

## Where to look

| Layer | Look at | Tells you |
|---|---|---|
| Rucio auth | `rucio-server` logs, `idpsecrets.json` | issuer mismatch, discovery, CA errors |
| Rucio authz | `opa` logs, `configs/opa/odrl/data.json`, `vo-policy.json` | tier missing for the token's entitlements |
| Rule → FTS | `rucio-daemons-conveyor-submitter` logs | token request, `_use_tokens`, submission |
| FTS | `fts` logs; `t_token` / `t_token_provider` in ftsdb | token exchange/refresh, provider registration |
| XRootD | `xrd3`/`xrd4` logs (`acc.audit` lines) | token validation, authdb grant/deny per group |
| Teapot / StoRM | `teapot1`/`teapot2` logs; `/var/lib/teapot/user-<name>/config/application.yml` | user mapping, rendered policy |
| Keycloak | realm in the admin console (not `realm.json`) | realm is imported only on first start |

## Recurring symptoms

| Symptom | Likely cause |
|---|---|
| `Failed to discover token endpoint` / 500 on `/auth/oidc` | Issuer string mismatch (trailing slash) or `admin_issuer` is an alias |
| `CERTIFICATE_VERIFY_FAILED` | CA bundle lacks the issuer chain |
| `invalid_scope` at login | Scope not registered on that issuer's client |
| 401 at storage | No/wrong `aud`; stale token after Keycloak recreate (new keys); `at+jwt` with StoRM < 1.13 |
| 403 at storage | Token's entitlement not allowed (authdb `g`, StoRM `jwt-group`); token carries `wlcg.groups`, so StoRM ignores `entitlements` |
| Teapot 401 "local user … does not exist" | FILE profiles: `sub` missing in `user-mapping.csv`; KEYCLOAK: user not in `TEAPOT_LOCAL_USERS` |
| OPA 500 | Token without entitlements (should be 403, open issue) |
| Rule `STUCK`, `NO_SOURCES` | Missing RSE distance or source without bytes |
| Transfer not using tokens | RSE lacks `oidc_support=True` or scheme isn't `davs`/`https` |
| Config change has no effect | Vault-seeded or realm already imported: reseed / restart, or `kcadm` |
