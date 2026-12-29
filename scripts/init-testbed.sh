#!/usr/bin/env bash
set -euo pipefail

RUNTIME="${RUNTIME:-compose}"
K8S_NAMESPACE="${K8S_NAMESPACE:-dep-dlm-sandbox}"
TOKEN_MODE="${TOKEN_MODE:-managed}"
COMPOSE_FILE="${COMPOSE_FILE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/deploy/compose/docker-compose.${TOKEN_MODE}.yml}"


FTS_OIDC="https://fts:8446"
OIDC_SEED_SCOPE="openid offline_access aud:rucio storage.read storage.modify wlcg"

SEED_ACCOUNTS=( root ddmlab )

AUTHZ_TEST_USERS=(
    "adminuser:admin123:adminuser"
    "randomaccount:secret:randomaccount"
    "depoperator:secret:depoperator"
    "dependuser:secret:dependuser"
    "modeldeveloper:secret:modeldeveloper"
)

KC_REALM=rucio
EXCHANGE_REQUESTERS=( fts rucio )
EXCHANGE_TARGETS=( xrd3 xrd4 teapot1 teapot2 )

# Same endpoints as ENES_DKRZ / EBI_BIA_BIOSTUDIES on the CERN RI-SCALE instance:
# plain HTTPS download servers (GET/HEAD only, no WebDAV). Each host also has a
# Keycloak client and aud:<host> scope in the realm import, and is a
# token-exchange target.
PUBLIC_RI_RSES=(
    "ENES_DKRZ:esgf3.dkrz.de:/thredds/fileServer/cmip6"
    "EBI_BIA_BIOSTUDIES:ftp.ebi.ac.uk:/biostudies/fire/S-BIAD"
)

SCOPE_PROFILE="${SCOPE_PROFILE:-local}"

OIDC_ISSUER="${OIDC_ISSUER:-https://keycloak:8443/realms/rucio}"
OIDC_TOKEN_URL="${OIDC_TOKEN_URL:-${OIDC_ISSUER%/}/protocol/openid-connect/token}"
IDPSECRETS_PATH_IN_CONTAINER="${IDPSECRETS_PATH_IN_CONTAINER:-/opt/rucio/etc/idpsecrets.json}"

# ─── Cross-runtime helpers ───────────────────────────────────────

_exec() {
    local svc=$1; shift
    case "$RUNTIME" in
        compose)
            docker exec "compose-${svc}-1" "$@"
            ;;
        k8s)
            local target
            local -a cflag=()
            case "$svc" in
                ftsdb|ruciodb)
                    target="pod/${svc}-0" ;;
                rucio-server)
                    target="deploy/${svc}"; cflag=(-c "$svc") ;;
                *)
                    target="deploy/${svc}" ;;
            esac
            kubectl -n "$K8S_NAMESPACE" exec "$target" "${cflag[@]}" -- "$@"
            ;;
        *) echo "Unknown RUNTIME: $RUNTIME" >&2; return 2 ;;
    esac
}

_restart() {
    case "$RUNTIME" in
        compose)
            docker compose -f "$COMPOSE_FILE" restart "$@" ;;
        k8s)
            for svc in "$@"; do
                local target
                case "$svc" in
                    ftsdb*|ruciodb*)
                        target="statefulset/${svc}" ;;
                    *)
                        target="deploy/${svc}" ;;
                esac
                kubectl -n "$K8S_NAMESPACE" rollout restart "$target"
                kubectl -n "$K8S_NAMESPACE" rollout status  "$target" --timeout=120s
            done ;;
    esac
}

_http_probe_local() {
    local port=$1 path=$2
    case "$RUNTIME" in
        compose)
            curl -s -o /dev/null -w '%{http_code}' \
                "http://localhost:${port}${path}" || true ;;
        k8s)
            _exec rucio-server curl -s -o /dev/null -w '%{http_code}' \
                "http://localhost${path}" 2>/dev/null || true ;;
    esac
}

_grant_mode_for_profile() {
    case "$SCOPE_PROFILE" in
        egi-dev|ls-aai-dev) echo "client_credentials" ;;
        *)       echo "password" ;;
    esac
}

_expected_audience_for_profile() {
    case "$SCOPE_PROFILE" in
        egi-dev|ls-aai-dev) echo "https://fts.example.org/" ;;
        *)                  echo "$FTS_OIDC" ;;
    esac
}

OIDC_EXPECTED_AUDIENCE="${OIDC_EXPECTED_AUDIENCE:-$(_expected_audience_for_profile)}"

_cap() {
    local path="$1" default="$2"
    _exec rucio-server env \
        CAP_ISSUER="$OIDC_ISSUER" CAP_PATH="$path" CAP_DEFAULT="$default" \
        CAP_FILE="$IDPSECRETS_PATH_IN_CONTAINER" \
        python3 -c "
import json, os
try:
    with open(os.environ['CAP_FILE']) as f:
        data = json.load(f)
    val = data.get(os.environ['CAP_ISSUER'], {}).get('capabilities', {})
    for part in os.environ['CAP_PATH'].split('.'):
        val = val[part]
    print(str(val).lower())
except Exception:
    print(os.environ['CAP_DEFAULT'])
"
}

# Rucio DB access: bundled ruciodb in sandbox/compose, Cloud SQL (private IP,
# reachable only from inside the VPC) in staging/production.
_psql() {
    if [[ "$RUNTIME" == compose || "${GITOPS_ENV:-sandbox}" == sandbox ]]; then
        _exec ruciodb env PGPASSWORD=rucio psql -U rucio "$@"
    else
        kubectl -n "$K8S_NAMESPACE" run "psql-${RANDOM}" --rm -i --quiet --restart=Never \
            --image=postgres:16 --env="PGPASSWORD=${RUCIO_DB_PASSWORD:?}" -- \
            psql -h "${RUCIO_DB_HOST:?}" -U rucio -d rucio "$@"
    fi
}

# ── Service URLs ─────────────────────────────────────────────────

# rucio-admin calls are queued and run in batches: ra_flush sends the queue
# in ONE exec into rucio-server, where one Python process runs rucio-admin
# per command (runpy). One interpreter start and one exec per init step
# instead of one per call, which matters most on k8s (kubectl exec).
#   ra    <args>  must succeed: a failure stops init, as before
#   ra_ok <args>  failure tolerated (was: ra <args> || true)
# step() flushes after every init step, so later steps see the results.
RA_QUEUE=()

_ra_enqueue() {
    local strict=$1 a line=""; shift
    for a in "$@"; do line+=" b$(printf '%s' "$a" | base64 | tr -d '\n')"; done
    RA_QUEUE+=("${strict}${line}")
}

ra()    { _ra_enqueue 1 "$@"; }
ra_ok() { _ra_enqueue 0 "$@"; }

_RA_BATCH_RUNNER='
import base64, runpy, shutil, sys
path = shutil.which("rucio-admin")
lines = sys.argv[1:]
for line in lines:
    strict, *enc = line.split()
    args = [base64.b64decode(e[1:]).decode() for e in enc]
    sys.argv = ["rucio-admin", "-S", "userpass", "-u", "ddmlab", "--password", "secret", *args]
    try:
        runpy.run_path(path, run_name="__main__")
        code = 0
    except SystemExit as e:
        code = 0 if e.code is None else (e.code if isinstance(e.code, int) else 1)
    if code and strict == "1":
        print("  ✗ rucio-admin " + " ".join(args) + " failed (" + str(code) + ")", file=sys.stderr)
        sys.exit(code)
print("  ✓ " + str(len(lines)) + " rucio-admin call(s) in one process")
'

ra_flush() {
    [ "${#RA_QUEUE[@]}" -eq 0 ] && return 0
    local queue=("${RA_QUEUE[@]}")
    RA_QUEUE=()
    _exec rucio-server python3 -c "$_RA_BATCH_RUNNER" "${queue[@]}"
}


_fts_admin() {
    local attempt rc
    for attempt in 1 2 3; do
        if _exec fts curl -skS --tls-max 1.2 \
            --cert /etc/grid-security/hostcert.pem \
            --key /etc/grid-security/hostkey.pem \
            "$@"; then
            rc=0
        else
            rc=$?
        fi
        [ "$rc" -eq 0 ] && return 0
        [ "$rc" -eq 18 ] && { echo "  ⚠ curl exit 18 (response truncated at transport layer, request itself succeeds server-side — continuing" >&2; return 0; }
        echo "  ⚠ FTS admin call failed (curl exit ${rc}), attempt ${attempt}/3 — retrying in 5s..." >&2
        sleep 5
    done
    echo "  ✗ FTS admin call failed after 3 attempts: $*" >&2
    return 1
}

_exchange_secret() {
    case "$1" in
        fts)   echo "fts-secret" ;;
        rucio) echo "rucio-secret" ;;
        *) echo "ERROR: unknown exchange requester '$1'" >&2; return 1 ;;
    esac
}

# ── Infrastructure Readiness ─────────────────────────────────────

wait_for_infrastructure() {
    echo "=== Waiting for Rucio and Keycloak ==="
    for i in $(seq 1 30); do
        code=$(_http_probe_local 8090 /ping)
        [[ "$code" == "200" ]] && { echo "  ✓ rucio ready"; break; }
        echo "  [$i] rucio HTTP $code — waiting..."; sleep 5
    done

    for i in $(seq 1 30); do
        code=$(_exec rucio-server curl -s -o /dev/null -w '%{http_code}' \
            "${OIDC_ISSUER%/}/.well-known/openid-configuration" \
            2>/dev/null) || true
        [[ "$code" == "200" ]] && { echo "  ✓ Keycloak ready"; break; }
        echo "  [$i] Keycloak HTTP $code — waiting..."; sleep 5
    done

    for i in $(seq 1 30); do
        code=$(_fts_admin -o /dev/null -w '%{http_code}' https://localhost:8446/whoami 2>/dev/null) || code=0
        [[ "$code" == "200" || "$code" == "403" ]] && { echo "  ✓ FTS ready"; break; }
        echo "  [$i] FTS HTTP $code — waiting..."; sleep 5
    done

    for i in $(seq 1 36); do
        if _exec rucio-server rucio-admin -S userpass -u ddmlab --password secret \
                account list >/dev/null 2>&1; then
            echo "  ✓ rucio auth + authz ready"; break
        fi
        [ "$i" = 36 ] && { echo "  ✗ rucio auth/authz never ready" >&2; exit 1; }
        echo "  [$i] rucio auth/authz not ready — waiting..."; sleep 5
    done
}

# ── Identity & Account Setup ─────────────────────────────────────
setup_accounts_and_identities() {
    echo "=== Configuring Rucio Accounts ==="

    ra_ok account add --type SERVICE --email ddmlab@rucio ddmlab
    ra_ok identity add --type USERPASS --id ddmlab --email ddmlab@rucio \
        --account ddmlab --password secret
    ra_ok account add-attribute ddmlab --key admin --value True
    ra_ok account update --account ddmlab --key type --value SERVICE
    ra_ok account add --type USER --email randomaccount@rucio randomaccount
    ra_ok account add-attribute randomaccount --key admin --value True

    ra_ok account add --type USER --email adminuser@rucio adminuser
    ra_ok account add --type USER --email depoperator@rucio depoperator
    ra_ok account add --type USER --email dependuser@rucio dependuser
    ra_ok account add --type USER --email modeldeveloper@rucio modeldeveloper

    # usage reporter: service account. The E2E transfers run as root in the
    # sandbox and as ddmlab in staging (userpass-client.cfg), so both carry
    # the ENES use case in the testbed.
    ra_ok account add --type SERVICE --email usage-reporter@rucio usage-reporter
    for acct in root ddmlab; do
        ra_ok account add-attribute "$acct" --key project_id --value RI-SCALE_ENES
        ra_ok account add-attribute "$acct" --key group_id --value suc1
    done

    ra_flush || exit $?
    local missing
    missing=$(_psql -tAc "SELECT string_agg(a, ' ') FROM unnest(ARRAY[
        'ddmlab','randomaccount','adminuser','depoperator','dependuser','modeldeveloper','usage-reporter']) a
        WHERE a NOT IN (SELECT account FROM accounts);")
    [ -z "$missing" ] || { echo "  ✗ accounts missing after setup: $missing" >&2; exit 1; }

    local grant_mode
    grant_mode=$(_grant_mode_for_profile)
    if [ "$grant_mode" != "password" ]; then
        echo "  Skipping password-grant identity registration (grant_mode=$grant_mode for $OIDC_ISSUER)."
        echo "  Map the external identity manually — see runbook 02 Step 3"
        echo "  (rucio-admin identity add --type OIDC --id \"SUB=..., ISS=$OIDC_ISSUER\" ...)."
        return 0
    fi

    echo "  Verifying Keycloak token endpoint..."
    AUTH=$(echo -n "rucio:rucio-secret" | base64)
    for i in $(seq 1 12); do
        code=$(_exec rucio-server curl -s -o /dev/null -w '%{http_code}' \
            -X POST "$OIDC_TOKEN_URL" \
            -H "Authorization: Basic $AUTH" \
            -d "grant_type=password&username=randomaccount&password=secret" \
            2>/dev/null) || true
        [[ "$code" == "200" ]] && break
        sleep 5
    done

    echo "  Registering OIDC identity for randomaccount..."
    _exec rucio-server env OIDC_TOKEN_URL="$OIDC_TOKEN_URL" python3 -c "
import urllib.request, urllib.parse, json, base64
import os
from rucio.core.identity import add_identity, add_account_identity
from rucio.common.types import InternalAccount
from rucio.common import exception


def ensure_identity(identity, id_type, email):
    try:
        add_identity(identity, id_type, email)
    except exception.Duplicate:
        pass
    except Exception as e:
        msg = str(e).lower()
        if 'duplicate key' in msg or 'already exists' in msg or 'unique constraint' in msg:
            pass
        else:
            raise


def ensure_account_identity(identity, id_type, account, email):
    try:
        add_account_identity(identity, id_type, account, email)
    except exception.Duplicate:
        pass
    except Exception as e:
        msg = str(e).lower()
        if 'duplicate key' in msg or 'already exists' in msg or 'unique constraint' in msg:
            pass
        else:
            raise


try:
    data = urllib.parse.urlencode({'grant_type':'password','username':'randomaccount','password':'secret'}).encode()
    _auth = base64.b64encode(b'rucio:rucio-secret').decode()
    req = urllib.request.Request(os.environ['OIDC_TOKEN_URL'],
        data=data, headers={'Authorization': f'Basic {_auth}'})
    resp = json.loads(urllib.request.urlopen(req).read())
    claims = json.loads(base64.urlsafe_b64decode(resp['access_token'].split('.')[1] + '=='))
    identity = 'SUB=' + claims['sub'] + ', ISS=' + claims['iss']

    ensure_identity(identity, 'OIDC', 'randomaccount@rucio')
    ensure_account_identity(identity, 'OIDC', InternalAccount('randomaccount'), 'randomaccount@rucio')
    print(f'  ✓ Identity registered: {identity}')
except Exception as e:
    print(f'  ⚠ Registration failed: {e}')
"
}

setup_authz_test_identities() {
    local grant_mode
    grant_mode=$(_grant_mode_for_profile)
    if [ "$grant_mode" != "password" ]; then
        echo "  Skipping authz test identity registration (grant_mode=$grant_mode for $OIDC_ISSUER)."
        return 0
    fi

    local entry username password account
    for entry in "${AUTHZ_TEST_USERS[@]}"; do
        IFS=: read -r username password account <<< "$entry"
        _exec rucio-server env \
            AUTHZ_USERNAME="$username" AUTHZ_PASSWORD="$password" AUTHZ_ACCOUNT="$account" \
            AUTHZ_SCOPE="${OIDC_EXPECTED_SCOPE:-$OIDC_SEED_SCOPE} entitlements" \
            OIDC_TOKEN_URL="$OIDC_TOKEN_URL" \
            OIDC_CLIENT_ID="${OIDC_CLIENT_ID:-rucio}" OIDC_CLIENT_SECRET="${OIDC_CLIENT_SECRET:-rucio-secret}" \
            python3 -c "
import urllib.request, urllib.parse, json, base64, os, sys
from rucio.core.identity import add_account_identity
from rucio.core import oidc
from rucio.common.types import InternalAccount
from rucio.common import exception

username      = os.environ['AUTHZ_USERNAME']
account       = os.environ['AUTHZ_ACCOUNT']
password      = os.environ['AUTHZ_PASSWORD']
scope         = os.environ['AUTHZ_SCOPE']
client_id     = os.environ['OIDC_CLIENT_ID']
client_secret = os.environ['OIDC_CLIENT_SECRET']
token_url     = os.environ['OIDC_TOKEN_URL']

data = urllib.parse.urlencode({
    'grant_type': 'password',
    'username': username,
    'password': password,
    'scope': scope,
}).encode()
_auth = base64.b64encode((client_id + ':' + client_secret).encode()).decode()
req = urllib.request.Request(token_url, data=data,
                             headers={'Authorization': 'Basic ' + _auth})

try:
    token = json.loads(urllib.request.urlopen(req).read())['access_token']
except urllib.error.HTTPError as e:
    print('  ✗ Token request failed for ' + username + ': HTTP ' + str(e.code) + ' ' + e.read().decode()[:200])
    sys.exit(1)

claims = json.loads(base64.urlsafe_b64decode(token.split('.')[1] + '=='))
identity = oidc.oidc_identity_string(claims['sub'], claims['iss'])

if 'entitlements' not in claims:
    print('  ⚠ ' + username + ': no entitlements claim — check the entitlements client scope on the rucio client')

try:
    add_account_identity(identity, 'OIDC', InternalAccount(account), account + '@rucio')
    print('  ✓ ' + username + ' → ' + account + ': ' + identity)
except exception.Duplicate:
    print('  ✓ ' + username + ' → ' + account + ' already mapped')
except Exception as e:
    msg = str(e).lower()
    if 'duplicate key' in msg or 'already exists' in msg or 'unique constraint' in msg:
        print('  ✓ ' + username + ' → ' + account + ' already mapped (pre-existing)')
    else:
        raise
print('      entitlements = ' + str(claims.get('entitlements')))
"
    done
}

assert_identities_unambiguous() {
    echo "=== Checking OIDC identity → account mapping ==="
    local dupes
    dupes=$(_psql -tAc \
      "SELECT identity || ' → ' || count(*) || ' accounts'
         FROM account_map WHERE identity_type='OIDC'
        GROUP BY identity HAVING count(*) > 1;")
    [ -n "$dupes" ] && { echo "  ⚠ subjects mapped to multiple accounts:"; printf '      %s\n' "${dupes//$'\n'/$'\n      '}"; } \
                 || echo "  ✓ every OIDC subject maps to exactly one account"
    if [ -n "$dupes" ]; then
        echo "    Expected for the seeding subject (root/ddmlab/randomaccount share it via seed_subject_tokens)."
        echo "    If an authz test subject (adminuser/depoperator/dependuser/modeldeveloper) appears here,"
        echo "    its token resolves ambiguously in validate_jwt() and the test is meaningless."
    fi
}

setup_usage_reporter_identity() {
    local grant_mode client_id client_secret
    grant_mode=$(_grant_mode_for_profile)
    if [ "$grant_mode" = "password" ]; then
        client_id=usage-reporter; client_secret=usage-reporter-secret
    else
        # External IdPs: the reporter's own client where one exists (EGI),
        # else the shared Rucio client (LS AAI #4233, see ADR-008 addendum).
        client_id="${REPORTER_RUCIO_CLIENT_ID:-${OIDC_CLIENT_ID:?}}"
        client_secret="${REPORTER_RUCIO_CLIENT_SECRET:-${OIDC_CLIENT_SECRET:?}}"
    fi

    echo "  Registering OIDC identity for usage-reporter (client credentials)..."
    _exec rucio-server env OIDC_TOKEN_URL="$OIDC_TOKEN_URL" \
        RC_ID="$client_id" RC_SECRET="$client_secret" \
        python3 -c "
import urllib.request, urllib.parse, json, base64, os
from rucio.core.identity import add_account_identity
from rucio.core import oidc
from rucio.common.types import InternalAccount
from rucio.common import exception

data = urllib.parse.urlencode({'grant_type': 'client_credentials', 'scope': 'openid'}).encode()
auth = base64.b64encode((os.environ['RC_ID'] + ':' + os.environ['RC_SECRET']).encode()).decode()
req = urllib.request.Request(os.environ['OIDC_TOKEN_URL'], data=data,
                             headers={'Authorization': 'Basic ' + auth})
token = json.loads(urllib.request.urlopen(req).read())['access_token']
claims = json.loads(base64.urlsafe_b64decode(token.split('.')[1] + '=='))
identity = oidc.oidc_identity_string(claims['sub'], claims['iss'])

try:
    add_account_identity(identity, 'OIDC', InternalAccount('usage-reporter'), 'usage-reporter@rucio', default=True)
    print('  ✓ usage-reporter: ' + identity)
except exception.Duplicate:
    print('  ✓ usage-reporter already mapped')
except Exception as e:
    msg = str(e).lower()
    if 'duplicate key' in msg or 'already exists' in msg or 'unique constraint' in msg:
        print('  ✓ usage-reporter already mapped (pre-existing)')
    else:
        raise
"
}

# ── Subject-token seeding (managed-mode token exchange) ──────────
seed_subject_tokens() {
    local accounts_csv
    accounts_csv=$(printf '%s,' "${SEED_ACCOUNTS[@]}"); accounts_csv="${accounts_csv%,}"
    echo "=== Seeding OIDC subject tokens for accounts: ${SEED_ACCOUNTS[*]} ==="

    local token_url="$OIDC_TOKEN_URL"
    local grant_mode
    grant_mode=$(_grant_mode_for_profile)

    for acct in "${SEED_ACCOUNTS[@]}"; do
        _psql -tAc \
        "DELETE FROM tokens WHERE account='${acct}' AND identity LIKE 'SUB=%';"
    done

    echo "  Using expected audience: $OIDC_EXPECTED_AUDIENCE"

    _exec rucio-server env \
        SEED_ACCOUNTS="$accounts_csv" \
        OIDC_SEED_SCOPE="${OIDC_EXPECTED_SCOPE:-$OIDC_SEED_SCOPE}" \
        OIDC_TOKEN_URL="$token_url" \
        OIDC_GRANT_MODE="$grant_mode" \
        OIDC_CLIENT_ID="${OIDC_CLIENT_ID:-rucio}" \
        OIDC_CLIENT_SECRET="${OIDC_CLIENT_SECRET:-rucio-secret}" \
        OIDC_EXPECTED_AUDIENCE="$OIDC_EXPECTED_AUDIENCE" \
        python3 -c "
import urllib.request, urllib.parse, json, base64, sys, os
from datetime import datetime
from rucio.core.identity import add_account_identity
from rucio.core import oidc
from rucio.common.types import InternalAccount
from rucio.common import exception

SEED_SCOPE    = os.environ['OIDC_SEED_SCOPE']
TOKEN_URL     = os.environ['OIDC_TOKEN_URL']
GRANT_MODE    = os.environ['OIDC_GRANT_MODE']
CLIENT_ID     = os.environ['OIDC_CLIENT_ID']
CLIENT_SECRET = os.environ['OIDC_CLIENT_SECRET']
ACCOUNTS      = [a for a in os.environ['SEED_ACCOUNTS'].split(',') if a]
EXPECTED_AUDIENCE = os.environ['OIDC_EXPECTED_AUDIENCE']


def _b64json(segment):
    return json.loads(base64.urlsafe_b64decode(segment + '=='))


def _mint_token():
    if GRANT_MODE == 'client_credentials':
        data = {
            'grant_type': 'client_credentials',
            'scope': SEED_SCOPE,
        }
        if EXPECTED_AUDIENCE.startswith(('http://', 'https://')):
            data['resource'] = EXPECTED_AUDIENCE
        data = urllib.parse.urlencode(data).encode()
    else:
        data = urllib.parse.urlencode({
            'grant_type': 'password',
            'username': 'randomaccount',
            'password': 'secret',
            'scope': SEED_SCOPE,
        }).encode()
    _auth = base64.b64encode(f'{CLIENT_ID}:{CLIENT_SECRET}'.encode()).decode()
    req = urllib.request.Request(TOKEN_URL, data=data,
                                 headers={'Authorization': f'Basic {_auth}'})
    return json.loads(urllib.request.urlopen(req).read())['access_token']


def _ensure_mapped(identity_internal, account):
    try:
        add_account_identity(identity_internal, 'OIDC', InternalAccount(account), f'{account}@rucio')
        print(f'  ✓ OIDC identity mapped to {account}: {identity_internal}')
    except exception.Duplicate:
        print(f'  ✓ OIDC identity already mapped to {account}')
    except Exception as e:
        msg = str(e).lower()
        if 'duplicate key' in msg or 'already exists' in msg or 'unique constraint' in msg:
            print(f'  ✓ OIDC identity already mapped to {account} (pre-existing)')
        else:
            raise


def _store(account, access_token):
    claims = _b64json(access_token.split('.')[1])
    sub = claims['sub']
    iss = claims['iss']
    granted_scope = claims.get('scope', '')
    granted_aud   = claims.get('aud', '')
    exp           = claims.get('exp')
    if GRANT_MODE == 'password' and 'offline_access' not in granted_scope:
        print('  ⚠ offline_access NOT granted by Keycloak - the exchange will '
              'not be able to mint a refresh token. Check that offline_access '
              'is an allowed scope on the rucio client.')
    identity_internal = oidc.oidc_identity_string(sub, iss)
    audience = ' '.join(granted_aud) if isinstance(granted_aud, list) else granted_aud
    lifetime = datetime.utcfromtimestamp(float(exp)) if exp else None

    _ensure_mapped(identity_internal, account)
    try:
        oidc.save_subject_token(
            token=access_token,
            account=InternalAccount(account),
            identity=identity_internal,
            scope=granted_scope,
            audience=audience,
            lifetime=lifetime,
        )
        print(f'  ✓ Subject token saved for {account}')
    except Exception as e:
        msg = str(e).lower()
        if 'duplicate key' in msg or 'tokens_pk' in msg or 'unique constraint' in msg:
            print(f'  ✓ Subject token already present for {account}')
        else:
            raise
    return identity_internal, granted_scope, audience, lifetime


try:
    last = None
    for account in ACCOUNTS:
        last = _store(account, _mint_token())

    if last:
        identity_internal, granted_scope, audience, lifetime = last
        print(f'      identity = {identity_internal}')
        print(f'      scope    = {granted_scope!r}')
        print(f'      audience = {audience!r}')
        print(f'      expires  = {lifetime}')

except urllib.error.HTTPError as e:
    print(f'  ✗ Token request failed: HTTP {e.code} {e.read().decode()[:300]}')
    sys.exit(1)
except AttributeError as e:
    print(f'  ✗ Subject-token seeding failed: {e}')
    print('    This usually means save_subject_token() is missing from the')
    print('    patched oidc.py - add the wrapper to')
    print('    overrides/rucio/oidc.py and re-run.')
    sys.exit(1)
except Exception as e:
    import traceback
    print(f'  ✗ Subject-token seeding failed: {e}')
    traceback.print_exc()
    sys.exit(1)
"

    echo "  Removing non-OIDC token rows for seeded accounts..."
    local acct
    for acct in "${SEED_ACCOUNTS[@]}"; do
        _psql -tAc \
          "DELETE FROM tokens WHERE account='${acct}' AND identity NOT LIKE 'SUB=%';"
    done
}

cleanup_session_tokens() {
    echo "=== Removing non-OIDC session tokens for seeded accounts ==="
    local acct
    for acct in "${SEED_ACCOUNTS[@]}"; do
        _psql -tAc \
          "DELETE FROM tokens WHERE account='${acct}' AND identity NOT LIKE 'SUB=%';"
    done
}

# ── RSE Configuration ─────────────────────────────────────────────

configure_rses() {
    echo "=== Configuring RSEs ==="

    local resource_param
    resource_param=$(_cap "client_credentials.resource_param" "false")

    for rse in XRD3 XRD4; do
        local host
        host=$(echo "$rse" | tr '[:upper:]' '[:lower:]')
        ra_ok rse add "$rse"
        ra rse set-attribute --rse "$rse" --key fts --value "$FTS_OIDC"
        ra rse set-attribute --rse "$rse" --key oidc_support --value True
        ra rse set-attribute --rse "$rse" --key auth_type --value OIDC
        if [ "$resource_param" = "true" ]; then
            ra rse set-attribute --rse "$rse" --key audience --value "https://${host}.example.org/"
        else
            ra rse set-attribute --rse "$rse" --key audience --value "${host}"
        fi
        ra rse set-attribute --rse "$rse" --key verify_checksum --value False
        ra_ok rse add-protocol "$rse" --scheme davs --hostname "$host" --port 1094 \
            --prefix /data \
            --impl rucio.rse.protocols.gfal.Default \
            --domain-json '{"wan":{"read":1,"write":1,"delete":1,"third_party_copy_read":1,"third_party_copy_write":1},"lan":{"read":1,"write":1,"delete":1}}'
    done
    ra_ok rse add-distance XRD3 XRD4 --distance 1
    ra_ok rse add-distance XRD4 XRD3 --distance 1

    for rse in TEAPOT1 TEAPOT2; do
        local instance
        instance=$(echo "$rse" | tr '[:upper:]' '[:lower:]')
        ra_ok rse add "$rse"
        ra rse set-attribute --rse "$rse" --key fts --value "$FTS_OIDC"
        ra rse set-attribute --rse "$rse" --key oidc_support --value True
        ra rse set-attribute --rse "$rse" --key auth_type --value OIDC
        if [ "$resource_param" = "true" ]; then
            ra rse set-attribute --rse "$rse" --key audience --value "https://${instance}.example.org/"
        else
            ra rse set-attribute --rse "$rse" --key audience --value "$instance"
        fi
        ra rse set-attribute --rse "$rse" --key verify_checksum --value False
        ra_ok rse add-protocol "$rse" --scheme davs \
            --hostname "${instance}" --port 8081 --prefix /data \
            --impl rucio.rse.protocols.gfal.Default \
            --domain-json '{"wan":{"read":1,"write":1,"delete":1,"third_party_copy_read":1,"third_party_copy_write":1},"lan":{"read":1,"write":1,"delete":1}}'

        # https is second choice for third-party copies: Rucio only submits
        # with tokens over davs, and https sources (public RI) would else
        # pull the destination onto https as well.
        ra_ok rse add-protocol "$rse" --scheme https \
            --hostname "${instance}" --port 8081 --prefix /data \
            --impl rucio.rse.protocols.gfal.Default \
            --domain-json '{"wan":{"read":1,"write":1,"delete":2,"third_party_copy_read":2,"third_party_copy_write":2},"lan":{"read":1,"write":1,"delete":2}}'
    done
    ra_ok rse add-distance TEAPOT1 TEAPOT2 --distance 1
    ra_ok rse add-distance TEAPOT2 TEAPOT1 --distance 1

    ra_ok rse add-distance XRD3 TEAPOT1 --distance 1
    ra_ok rse add-distance TEAPOT1 XRD3 --distance 1
}

# ── S3 source RSE ──
configure_s3_source_rse() {
    if [ -z "${S3_ACCESS_KEY:-}" ] || [ -z "${S3_SECRET_KEY:-}" ]; then
        echo "=== COPERNICUS_S3 skipped (ACCESS_KEY / SECRET_KEY not set) ==="
        return 0
    fi

    local raw_endpoint="${S3_ENDPOINT:-eodata.dataspace.copernicus.eu}"
    local s3_endpoint="${raw_endpoint#*://}"
    s3_endpoint="${s3_endpoint%%/*}"
    local s3_bucket="${S3_BUCKET:-eodata}"

    echo "=== Configuring S3 source RSE (COPERNICUS_S3) → s3s://${s3_endpoint}/${s3_bucket}/ ==="

    ra_ok rse add --non-deterministic COPERNICUS_S3
    ra rse set-attribute --rse COPERNICUS_S3 --key fts             --value "$FTS_OIDC"
    ra rse set-attribute --rse COPERNICUS_S3 --key verify_checksum --value False

    ra_ok rse add-protocol COPERNICUS_S3 --scheme s3s \
        --hostname "${s3_endpoint}" --port 443 \
        --prefix "/${s3_bucket}" \
        --impl rucio.rse.protocols.gfal.Default \
        --domain-json '{"wan":{"read":1,"write":0,"delete":0,"third_party_copy_read":1,"third_party_copy_write":0},"lan":{"read":1,"write":0,"delete":0}}'

    ra_ok rse add-distance COPERNICUS_S3 TEAPOT2 --distance 1
    ra_ok rse add-distance COPERNICUS_S3 XRD4    --distance 1

    local acct
    for acct in root ddmlab randomaccount; do
        ra_ok account set-limits "$acct" COPERNICUS_S3 -1
    done
}

# ── FTS server-side S3 configuration ─────────────────────────────
configure_fts_cloud_storage() {
    if [ -z "${S3_ACCESS_KEY:-}" ] || [ -z "${S3_SECRET_KEY:-}" ]; then
        echo "=== FTS cloud_storage skipped (ACCESS_KEY / SECRET_KEY not set) ==="
        return 0
    fi

    local raw_endpoint="${S3_ENDPOINT:-eodata.dataspace.copernicus.eu}"
    local s3_endpoint="${raw_endpoint#*://}"
    s3_endpoint="${s3_endpoint%%/*}"
    local s3_region="${S3_REGION:-default}"
    local storage_name="S3:${s3_endpoint}"

    local user_dn="${FTS_USER_DN:-}"
    if [ -z "$user_dn" ]; then
        echo "  Deriving user_dn from FTS's own client_credentials sub claim..."
        user_dn=$(_exec fts env \
            OIDC_TOKEN_URL="$OIDC_TOKEN_URL" \
            OIDC_CLIENT_ID="${OIDC_CLIENT_ID:-rucio}" \
            OIDC_CLIENT_SECRET="${OIDC_CLIENT_SECRET:-rucio-secret}" \
            OIDC_EXPECTED_SCOPE="${OIDC_EXPECTED_SCOPE:-openid}" \
            python3 -c "
import urllib.request, urllib.parse, json, base64, os
data = urllib.parse.urlencode({'grant_type':'client_credentials','scope':os.environ['OIDC_EXPECTED_SCOPE']}).encode()
auth = base64.b64encode(f\"{os.environ['OIDC_CLIENT_ID']}:{os.environ['OIDC_CLIENT_SECRET']}\".encode()).decode()
req = urllib.request.Request(os.environ['OIDC_TOKEN_URL'], data=data, headers={'Authorization': f'Basic {auth}'})
tok = json.loads(urllib.request.urlopen(req).read())['access_token']
p = tok.split('.')[1]; p += '=' * (-len(p) % 4)
print(json.loads(base64.urlsafe_b64decode(p))['sub'])
")
        if [ -z "$user_dn" ]; then
            echo "  ✗ Failed to derive user_dn — falling back to placeholder (will 403 at transfer time)"
            user_dn="e8af11a6-76bb-44dd-abf7-32988c769cfc"
        else
            echo "  ✓ Derived user_dn: $user_dn"
        fi
    fi

    echo "=== Configuring FTS cloud_storage entry for ${storage_name} (via REST) ==="

    _fts_admin -X POST -H "Content-Type: application/json" \
        -d "{\"storage_name\":\"${storage_name}\",\"region\":\"${s3_region}\",\"sigv4_header_mode\":1}" \
        https://localhost:8446/config/cloud_storage

    # OPEN QUESTION — not resolved by this migration:
    # the old raw insert set BOTH user_dn AND vo_name='*' on one row.
    # add_user_to_cloud_storage() REJECTS that combination outright.
    # This picks user_dn (exact-match only) — unconfirmed against
    # CSInterface.py as a like-for-like replacement.
    _fts_admin -X POST -H "Content-Type: application/json" \
        -d "{\"user_dn\":\"${user_dn}\",\"access_key\":\"${S3_ACCESS_KEY}\",\"secret_key\":\"${S3_SECRET_KEY}\"}" \
        "https://localhost:8446/config/cloud_storage/${storage_name}"

    local s3_se="s3s://${s3_endpoint}"
    echo "  Marking ${s3_se} as tpc_support=NONE (force streamed copy mode)..."
    _fts_admin -X POST -H "Content-Type: application/json" \
        -d "{\"${s3_se}\":{\"se_info\":{\"tpc_support\":\"NONE\"}}}" \
        https://localhost:8446/config/se

    local gfal_section
    gfal_section="[S3:$(echo "$s3_endpoint" | tr '[:lower:]' '[:upper:]')]"
    local region_line=""
    [ -n "$s3_region" ] && region_line="REGION=${s3_region}"
    local conf_path="/etc/gfal2.d/s3-${s3_endpoint}.conf"
    _exec fts bash -c "cat > '${conf_path}' <<CONF
${gfal_section}
ALTERNATE=true
${region_line}
SIGV4_HEADER_MODE=true
CONF"

    echo "  Restarting fts to pick up new cloud_storage entry..."
    _restart fts
}

# ── Public RI holdings (read-only sources from the CERN RI-SCALE instance) ──
configure_public_ri_rses() {
    echo "=== Configuring public RI source RSEs ==="

    # Tokens are all or nothing per job (without oidc_support the job falls
    # back to X.509). Rucio derives a token's audience and scope from davs
    # protocols only, so each RSE gets a davs protocol that is never used for
    # transfers (priority 9) plus oidc_base_path: aud=<host>, scope
    # storage.read:/. Issuers with resource indicators (LS AAI) only grant
    # registered audiences, so there the token is requested for TEAPOT1.
    # The anonymous source ignores the token. Transfers use https: gfal2
    # stats davs sources with PROPFIND (405 here).
    local resource_param
    resource_param=$(_cap "client_credentials.resource_param" "false")

    local entry rse host prefix dest acct
    for entry in "${PUBLIC_RI_RSES[@]}"; do
        IFS=: read -r rse host prefix <<< "$entry"
        ra_ok rse add --non-deterministic "$rse"
        ra rse set-attribute --rse "$rse" --key fts             --value "$FTS_OIDC"
        ra rse set-attribute --rse "$rse" --key oidc_support    --value True
        ra rse set-attribute --rse "$rse" --key oidc_base_path  --value "$prefix"
        if [ "$resource_param" = "true" ]; then
            ra rse set-attribute --rse "$rse" --key audience --value "https://teapot1.example.org/"
        fi
        ra rse set-attribute --rse "$rse" --key verify_checksum --value False
        ra_ok rse add-protocol "$rse" --scheme https --hostname "$host" --port 443 \
            --prefix "$prefix" \
            --impl rucio.rse.protocols.gfal.Default \
            --domain-json '{"wan":{"read":1,"write":0,"delete":0,"third_party_copy_read":1,"third_party_copy_write":0},"lan":{"read":1,"write":0,"delete":0}}'
        # Trailing slash: minus oidc_base_path it leaves "/" (scope storage.read:/).
        ra_ok rse add-protocol "$rse" --scheme davs --hostname "$host" --port 443 \
            --prefix "$prefix/" \
            --impl rucio.rse.protocols.gfal.Default \
            --domain-json '{"wan":{"read":9,"write":0,"delete":0,"third_party_copy_read":9,"third_party_copy_write":0},"lan":{"read":9,"write":0,"delete":0}}'
        for dest in TEAPOT1 XRD3; do
            ra_ok rse add-distance "$rse" "$dest" --distance 1
        done
        for acct in root ddmlab randomaccount; do
            ra_ok account set-limits "$acct" "$rse" -1
        done
    done
}

# ── External validation-storage RSEs (see modules/validation-storage) ────
configure_validation_storage_rses() {
    local tf_dir="${TF_DIR:-deploy/terraform/environments/${TF_ENV:-staging}}"
    local val_ip
    val_ip=$(terraform -chdir="$tf_dir" output -raw validation_storage_ip 2>/dev/null) || {
        echo "=== VALIDATION_STORAGE skipped (terraform output not available) ==="
        return 0
    }
    [ -n "$val_ip" ] || { echo "=== VALIDATION_STORAGE skipped (empty IP) ==="; return 0; }

    local val_hostname
    val_hostname=$(terraform -chdir="$tf_dir" output -raw validation_storage_hostname 2>/dev/null) || true
    [ -n "$val_hostname" ] || val_hostname="valstorage.dep-dlm-${TF_ENV:-staging}.example.com"
    echo "=== Configuring external validation-storage RSEs (${val_hostname}) ==="

    local resource_param
    resource_param=$(_cap "client_credentials.resource_param" "false")

    # XRootD side — two RSEs, ports 1094/1095 (see module outputs
    # xrd3_pfn_root/xrd4_pfn_root)
    local rse port
    for rse_port in "XRD3:1094" "XRD4:1095"; do
        rse="${rse_port%%:*}"; port="${rse_port##*:}"
        local host
        host=$(echo "$rse" | tr '[:upper:]' '[:lower:]')
        ra_ok rse add "$rse"
        ra_ok rse set-attribute --rse "$rse" --key "$rse" --value True
        ra rse set-attribute --rse "$rse" --key fts --value "$FTS_OIDC"
        ra rse set-attribute --rse "$rse" --key verify_checksum --value False
        ra rse set-attribute --rse "$rse" --key oidc_support --value True
        ra rse set-attribute --rse "$rse" --key auth_type --value OIDC
        if [ "$resource_param" = "true" ]; then
            ra rse set-attribute --rse "$rse" --key audience --value "https://${host}.example.org/"
        else
            ra rse set-attribute --rse "$rse" --key audience --value "${host}"
        fi
        ra_ok rse add-protocol "$rse" --scheme davs \
            --hostname "$val_hostname" --port "$port" --prefix /data \
            --impl rucio.rse.protocols.gfal.Default \
            --domain-json '{"wan":{"read":1,"write":1,"delete":1,"third_party_copy_read":1,"third_party_copy_write":1},"lan":{"read":1,"write":1,"delete":1}}'
    done
    ra_ok rse add-distance XRD3 XRD4 --distance 1
    ra_ok rse add-distance XRD4 XRD3 --distance 1

    # Teapot/WebDAV side — ports 8081/8082
    for rse_port in "TEAPOT1:8081" "TEAPOT2:8082"; do
        rse="${rse_port%%:*}"; port="${rse_port##*:}"
        local instance
        instance=$(echo "$rse" | tr '[:upper:]' '[:lower:]')
        ra_ok rse add "$rse"
        ra_ok rse set-attribute --rse "$rse" --key "$rse" --value True
        ra rse set-attribute --rse "$rse" --key fts --value "$FTS_OIDC"
        ra rse set-attribute --rse "$rse" --key verify_checksum --value False
        ra rse set-attribute --rse "$rse" --key oidc_support --value True
        ra rse set-attribute --rse "$rse" --key auth_type --value OIDC
        if [ "$resource_param" = "true" ]; then
            ra rse set-attribute --rse "$rse" --key audience --value "https://${instance}.example.org/"
        else
            ra rse set-attribute --rse "$rse" --key audience --value "${instance}"
        fi
        ra_ok rse add-protocol "$rse" --scheme davs \
            --hostname "$val_hostname" --port "$port" --prefix /data \
            --impl rucio.rse.protocols.gfal.Default \
            --domain-json '{"wan":{"read":1,"write":1,"delete":1,"third_party_copy_read":1,"third_party_copy_write":1},"lan":{"read":1,"write":1,"delete":1}}'
    done
    ra_ok rse add-distance TEAPOT1 TEAPOT2 --distance 1
    ra_ok rse add-distance TEAPOT2 TEAPOT1 --distance 1

    ra_ok rse add-distance XRD3 TEAPOT1 --distance 1
    ra_ok rse add-distance TEAPOT1 XRD3 --distance 1

    local acct
    for acct in root ddmlab randomaccount; do
        for rse in XRD3 XRD4 TEAPOT1 TEAPOT2; do
            ra_ok account set-limits "$acct" "$rse" -1
        done
    done
}

# ── FTS OIDC Provider Registration ───────────────────────────────

setup_fts_oidc_provider() {
    echo "=== Registering Keycloak in FTS Database (via REST) ==="

    echo "  Waiting for FTS config API to be ready..."
    for i in $(seq 1 60); do
        code=$(_fts_admin -o /dev/null -w '%{http_code}' https://localhost:8446/config/token_providers 2>/dev/null) || code=0
        [[ "$code" == "200" ]] && { echo "  ✓ Config API ready"; break; }
        [ "$i" = "60" ] && { echo "  ✗ Config API never became ready (last code: $code)"; exit 1; }
        sleep 5
    done

    # Both slash and no-slash forms are genuinely required (not just belt-
    # and-braces): submit-time lookup matches the raw JWT 'iss' claim
    # verbatim (no slash), while t_token has an FK (fk_token_issuer)
    # requiring the SLASHED form. overrides/fts/tokenproviders.py
    # stores issuer exactly as given, so both calls are needed.
    if [ "$SCOPE_PROFILE" = "egi-dev" ]; then
        _fts_admin -X POST -H "Content-Type: application/json" \
            -d "{\"name\":\"egi-checkin-dev\",\"issuer\":\"https://aai-dev.egi.eu/auth/realms/egi\",\"client_id\":\"${OIDC_CLIENT_ID}\",\"client_secret\":\"${OIDC_CLIENT_SECRET}\"}" \
            https://localhost:8446/config/token_providers
        _fts_admin -X POST -H "Content-Type: application/json" \
            -d "{\"name\":\"egi-checkin-dev-slash\",\"issuer\":\"https://aai-dev.egi.eu/auth/realms/egi/\",\"client_id\":\"${OIDC_CLIENT_ID}\",\"client_secret\":\"${OIDC_CLIENT_SECRET}\"}" \
            https://localhost:8446/config/token_providers
    elif [ "$SCOPE_PROFILE" = "ls-aai-dev" ]; then
        _fts_admin -X POST -H "Content-Type: application/json" \
            -d "{\"name\":\"ls-aai-dev\",\"issuer\":\"https://login.aai.lifescience-ri.eu/oidc\",\"client_id\":\"${OIDC_CLIENT_ID}\",\"client_secret\":\"${OIDC_CLIENT_SECRET}\"}" \
            https://localhost:8446/config/token_providers
        _fts_admin -X POST -H "Content-Type: application/json" \
            -d "{\"name\":\"ls-aai-dev-slash\",\"issuer\":\"https://login.aai.lifescience-ri.eu/oidc/\",\"client_id\":\"${OIDC_CLIENT_ID}\",\"client_secret\":\"${OIDC_CLIENT_SECRET}\"}" \
            https://localhost:8446/config/token_providers
    else
        _fts_admin -X POST -H "Content-Type: application/json" \
            -d "{\"name\":\"keycloak-rucio\",\"issuer\":\"https://keycloak:8443/realms/rucio\",\"client_id\":\"fts\",\"client_secret\":\"fts-secret\"}" \
            https://localhost:8446/config/token_providers
        _fts_admin -X POST -H "Content-Type: application/json" \
            -d "{\"name\":\"keycloak-rucio-slash\",\"issuer\":\"https://keycloak:8443/realms/rucio/\",\"client_id\":\"fts\",\"client_secret\":\"fts-secret\"}" \
            https://localhost:8446/config/token_providers
    fi

    echo "  Restarting fts..."
    _restart fts
    for i in $(seq 1 30); do
        code=$(_exec fts curl -sk -o /dev/null -w '%{http_code}' \
            https://localhost:8446/whoami 2>/dev/null) || code=0
        [[ "$code" == "200" || "$code" == "403" ]] && { echo "  ✓ fts ready"; break; }
        sleep 5
    done
}

# ── Scopes & Quotas ───────────────────────────────────────────────

setup_scopes_and_quotas() {
    echo "=== Configuring Scopes and Quotas ==="

    # Scopes are namespaces only (ADR-008): authz.rego never checks who
    # owns a scope or rule. Any user-tier persona (dependuser,
    # modeldeveloper) may manage DIDs, replicas and rules in any of them;
    # admins (depoperator with MFA, accounts in admin_accounts) may do
    # everything. Register shared data once, in one scope — a second scope
    # for the same files would only create duplicate catalog entries.
    ra_ok scope add --account root --scope test
    ra_ok scope add --account ddmlab --scope ddmlab
    ra_ok scope add --account randomaccount --scope randomaccount
    ra_ok scope add --account dependuser --scope dependuser
    ra_ok scope add --account modeldeveloper --scope modeldeveloper

    for rse in XRD3 XRD4; do
        ra_ok account set-limits root "$rse" -1
        ra_ok account set-limits randomaccount "$rse" -1
        ra_ok account set-limits ddmlab "$rse" -1
        ra_ok account set-limits dependuser "$rse" -1
        ra_ok account set-limits modeldeveloper "$rse" -1
    done

    for rse in TEAPOT1 TEAPOT2; do
        ra_ok account set-limits root "$rse" -1
        ra_ok account set-limits randomaccount "$rse" -1
        ra_ok account set-limits ddmlab "$rse" -1
        ra_ok account set-limits dependuser "$rse" -1
        ra_ok account set-limits modeldeveloper "$rse" -1
    done
}

# ── Token-exchange grant ─────────────────────────────────────────
# Lets the requesters (fts, rucio) exchange tokens for each target audience:
# per target, enable fine-grained permissions, bind a client policy with the
# requesters to its token-exchange permission. Keycloak admin REST from one
# Python process inside rucio-server (kcadm would start one JVM per call).
_KC_GRANT_EXCHANGE='
import json, os, re, sys, urllib.error, urllib.parse, urllib.request

KC, REALM = os.environ["KC_URL"].rstrip("/"), os.environ["KC_REALM"]
TOKEN = None

def call(method, path, body=None, form=None, allow=()):
    headers, data = {}, None
    if form is not None:
        data = urllib.parse.urlencode(form).encode()
    elif body is not None:
        data, headers["Content-Type"] = json.dumps(body).encode(), "application/json"
    if TOKEN:
        headers["Authorization"] = "Bearer " + TOKEN
    req = urllib.request.Request(KC + path, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req) as r:
            raw = r.read()
            return json.loads(raw) if raw else None
    except urllib.error.HTTPError as e:
        if e.code in allow:
            return None
        sys.exit("  ✗ %s %s: HTTP %s %s" % (method, path, e.code, e.read().decode()[:200]))

def client_uuid(client_id):
    found = [c for c in call("GET", "/admin/realms/%s/clients?clientId=%s" % (REALM, client_id))
             if c["clientId"] == client_id]
    if not found:
        sys.exit("  ✗ client %r not found (is it in the realm import?)" % client_id)
    return found[0]["id"]

TOKEN = call("POST", "/realms/master/protocol/openid-connect/token", form={
    "grant_type": "password", "client_id": "admin-cli",
    "username": "admin", "password": "admin"})["access_token"]

requesters = [client_uuid(c) for c in os.environ["REQUESTERS"].split()]
authz = "/admin/realms/%s/clients/%s/authz/resource-server" % (REALM, client_uuid("realm-management"))

for target in os.environ["TARGETS"].split():
    perms = call("PUT", "/admin/realms/%s/clients/%s/management/permissions"
                 % (REALM, client_uuid(target)), {"enabled": True})
    perm_id = perms["scopePermissions"]["token-exchange"]

    name = re.sub(r"[^A-Za-z0-9_.-]", "_", "exchange-to-" + target)
    policy = {"type": "client", "name": name, "logic": "POSITIVE", "clients": requesters}
    call("POST", authz + "/policy/client", policy, allow=(409,))  # 409: exists, updated below
    policy["id"] = [x for x in call("GET", authz + "/policy?" + urllib.parse.urlencode({"name": name}))
                    if x["name"] == name][0]["id"]
    call("PUT", authz + "/policy/client/" + policy["id"], policy)

    perm = call("GET", authz + "/permission/scope/" + perm_id)
    perm["policies"] = [policy["id"]]
    call("PUT", authz + "/permission/scope/" + perm_id, perm)
    print("  ✓ %s: policy %s bound to token-exchange" % (target, name))
'

grant_token_exchange() {
    if [ "${SCOPE_PROFILE:-local}" != "local" ]; then
        echo "  ✗ grant_token_exchange requires SCOPE_PROFILE=local (local Keycloak) — got '${SCOPE_PROFILE}'" >&2
        return 0
    fi
    echo "=== Granting token-exchange permissions ==="

    # Public RI hosts become exchange targets too: FTS exchanges the source
    # token for an audience named after the storage host.
    local targets=( "${EXCHANGE_TARGETS[@]}" ) entry rse host prefix
    for entry in "${PUBLIC_RI_RSES[@]}"; do
        IFS=: read -r rse host prefix <<< "$entry"
        targets+=( "$host" )
    done

    _exec rucio-server env \
        KC_URL="${KC_ADMIN_URL:-http://keycloak:8080}" KC_REALM="$KC_REALM" \
        REQUESTERS="${EXCHANGE_REQUESTERS[*]}" TARGETS="${targets[*]}" \
        python3 -c "$_KC_GRANT_EXCHANGE"
}

# ── Token-exchange self-test (optional, gated) ───────────────────
verify_token_exchange() {
    [ "${INIT_VERIFY_EXCHANGE:-0}" = "1" ] || return 0
    local grant_mode
    grant_mode=$(_grant_mode_for_profile)
    if [ "$grant_mode" != "password" ]; then
        echo "=== Skipping token-exchange self-test: non-viable on grant_mode=$grant_mode ==="
        echo "    (see docs/runbooks/02-bring-your-own-idp.md — token_strategy=exchange caveat)"
        return 0
    fi
    echo "=== Self-test: token-exchange as each requester -> each target ==="

    local subject
    subject=$(_exec fts curl -sk \
        -d "client_id=rucio&client_secret=rucio-secret&grant_type=password&username=randomaccount&password=secret" \
        "$OIDC_TOKEN_URL" \
        | python3 -c "import sys,json;print(json.load(sys.stdin)['access_token'])")
    echo "  subject token: ${subject:0:30}..."

    local rc aud
    for rc in "${EXCHANGE_REQUESTERS[@]}"; do
        for aud in "${EXCHANGE_TARGETS[@]}"; do
            echo -n "  --- exchange as $rc -> $aud : "
            _exec fts curl -sk -u "$rc:$(_exchange_secret "$rc")" \
                -d "grant_type=urn:ietf:params:oauth:grant-type:token-exchange" \
                -d "requested_token_type=urn:ietf:params:oauth:token-type:refresh_token" \
                -d "subject_token_type=urn:ietf:params:oauth:token-type:access_token" \
                -d "subject_token=$subject" \
                -d "audience=$aud" \
                "$OIDC_TOKEN_URL" \
                | python3 -c "import sys,json;r=json.load(sys.stdin);print('OK' if 'refresh_token' in r else r)"
        done
    done
}

step() { local t=$SECONDS; "$@"; ra_flush || exit $?; echo "  ⏱ $1: $((SECONDS - t)) s"; }

# ── Main ──────────────────────────────────────────────────────────

main() {
    step wait_for_infrastructure
    step setup_accounts_and_identities
    step setup_usage_reporter_identity

    # Managed mode: Rucio exchanges each account's subject token for storage
    # tokens, so seed them in every environment, not just the sandbox.
    if [ "${TOKEN_MODE:-managed}" = "managed" ]; then
        if [ "${SCOPE_PROFILE:-local}" = "local" ]; then
            step grant_token_exchange
        fi
        step seed_subject_tokens
    fi

    if [ "${GITOPS_ENV:-sandbox}" = "sandbox" ]; then
        # Sandbox-only: internal XRD3/XRD4/TEAPOT1/TEAPOT2, in-cluster
        # ruciodb session-token maintenance, authz test identities.
        step configure_rses
        step cleanup_session_tokens
        step setup_authz_test_identities
    else
        step configure_validation_storage_rses
    fi

    step configure_s3_source_rse
    step configure_fts_cloud_storage
    step configure_public_ri_rses

    step setup_scopes_and_quotas
    step setup_fts_oidc_provider
    step assert_identities_unambiguous

    echo -e "\n=== Initialization Complete (${SECONDS} s) ==="
}

main
