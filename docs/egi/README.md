# FTS egi token fixes: reproduce

Branch only, not for merge. Runs the testbed against FTS built from the egi
branches with the token fixes only (no S3 changes; see branch `egi-s3`):

- fts3 `FTS-2678-egi`: opt-in RFC 8707 `resource=` on token exchange (`OidcResourceIndicator=true`)
- fts-rest-flask `fix/3-issuer-verbatim-egi`: issuer kept verbatim, `client_secret` masked in logs

Image: `ghcr.io/ri-scale/dep-dlm-containers/fts:5f5e0dbb2d84ec4a9923c283f0d590d68485a672`.
The `patches/fts/*` mounts are disabled; the fixes are in the image.

| Profile | `TOKEN_MODE` | What it tests |
|---|---|---|
| `egi-dev` | `unmanaged` | issuer verbatim (Check-in `iss` has no trailing slash) |
| `ls-aai-dev` | `managed` | `resource=` on token exchange |

Check-In doesn't support `requested_token_type=refresh_token`, so FTS can't
exchange tokens for egi-dev; `resource=` is only tested via LS AAI.

## Setup (once per profile)

```bash
PROFILE=egi-dev             # or ls-aai-dev
source envs/$PROFILE.env    # OIDC_CLIENT_ID / OIDC_CLIENT_SECRET
cp configs/rucio/$PROFILE/idpsecrets.json.example configs/rucio/$PROFILE/idpsecrets.json
sed -i '' \
  -e "s|<valid client id>|$OIDC_CLIENT_ID|g" \
  -e "s|<valid client secret>|$OIDC_CLIENT_SECRET|g" \
  configs/rucio/$PROFILE/idpsecrets.json
```

## egi-dev: issuer verbatim

```bash
export RUNTIME=compose SCOPE_PROFILE=egi-dev TOKEN_MODE=unmanaged DAEMON_MODE=direct
export TESTBED_HOST_SOURCE="$PWD" CONFIG_PROFILE_DIR=egi-dev/
export COMPOSE_FILE=deploy/compose/docker-compose.unmanaged.ci.yml
make start
make init
# map your Check-In identity (see main README, "External identity providers")
make test-rucio-transfers
make stop
```

Expect `Checking client registration for issuer=https://aai-dev.egi.eu/auth/realms/egi`
(no trailing slash) followed by `logged in via oauth2` in the fts REST log.

## ls-aai-dev: `resource=`

```bash
export RUNTIME=compose SCOPE_PROFILE=ls-aai-dev TOKEN_MODE=managed DAEMON_MODE=direct
export TESTBED_HOST_SOURCE="$PWD" CONFIG_PROFILE_DIR=ls-aai-dev/
export COMPOSE_FILE=deploy/compose/docker-compose.managed.ci.yml
make start
make init
# map your LS AAI identity (see main README, "External identity providers")
make test-rucio-transfers
make stop
```

Expect `Obtained exchanged token` in the fts server log:

```bash
docker compose logs fts | grep -E "token-exchange|Obtained exchanged token|Failed to obtain refresh token"
```
