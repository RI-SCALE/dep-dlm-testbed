# FTS egi port: reproduce

Branch only, not for merge. Runs the testbed against FTS built from the egi
branches (fts3 !98, fts-rest-flask !131).

```bash
# export SCOPE_PROFILE=loca # local keycloak setup
export COMPOSE_FILE=deploy/compose/docker-compose.unmanaged.ci.yml TOKEN_MODE=unmanaged
export TESTBED_HOST_SOURCE="$PWD" CONFIG_PROFILE_DIR=
read -rs ACCESS_KEY && export ACCESS_KEY   # Copernicus S3
read -rs SECRET_KEY && export SECRET_KEY

make start

make init
make test-copernicus-transfers   # S3 -> WebDAV (token)
docker compose exec -T ftsdb sh -c 'until mysql -ufts -pfts fts -e "select 1 from t_job limit 1" >/dev/null 2>&1; do sleep 2; done'
make test-rucio-transfers        # token-only
make stop
```

The egi per-job S3 schema (`t_job.s3_credentials_id`, `t_s3_credentials`)
comes from fts3 !98, so no extra SQL is needed.
