#!/usr/bin/env bash
# Verify an IdP's token features and show the claims storage endpoints see.
#
# Usage:
#   scripts/verify-idp-token.sh [client|code] [--issuer URL] [--client-id ID]
#                               [--scope "S"] [--resources "R1 R2"] [--save]
#
#   client (default)  service token (client_credentials): claims and userinfo,
#                     resource= -> aud, token exchange, refresh grant,
#                     token exchange -> refresh_token
#   code              user token (authorization code + PKCE; browser login,
#                     local listener on the redirect port): claims and userinfo,
#                     resource= -> aud if --resources is given
#
# Defaults come from envs/<profile>.env (OIDC_ISSUER, OIDC_CLIENT_ID,
# OIDC_CLIENT_SECRET, OIDC_EXPECTED_SCOPE); flags override them.
# Env: REDIRECT_URI (code; must be registered on the client, nothing may
# listen on its port; default http://localhost:8090/auth/oidc_redirect),
# MASK=0 shows sub/email/voperson_id (local use only).
# --save writes the access token (never the refresh token) to $TOKEN_FILE
# (default .tokens/<SCOPE_PROFILE>.at, mode 600; must be git-ignored) for
# local tests: TOKEN=$(cat .tokens/egi-dev.at). Expires with the token (~1 h).
# Never prints tokens or secrets. Ends with a feature summary (also written
# to $GITHUB_STEP_SUMMARY in GitHub Actions). Exits 1 if no token is issued.
set -euo pipefail

# ── Global Config ───────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh disable=SC1091
source "${SCRIPT_DIR}/common.sh"

MODE=client
ISSUER="${OIDC_ISSUER:-}"
CID="${OIDC_CLIENT_ID:-}"
CSECRET="${OIDC_CLIENT_SECRET:-}"
SCOPE="${OIDC_EXPECTED_SCOPE:-openid}"
# Defaults match this testbed's example RSE audiences (conftest.py's
# _rse_resource() pattern) — override with --resources for a different set.
RESOURCES="https://fts.example.org/ https://xrd3.example.org/ https://xrd4.example.org/ https://teapot1.example.org/ https://teapot2.example.org/"
RESOURCES_SET=0
REDIR="${REDIRECT_URI:-http://localhost:8090/auth/oidc_redirect}"
MASK="${MASK:-1}"
POSIX_RE='^[a-z_][a-z0-9_.-]{0,31}$'
SAVE=0
TOKEN_FILE="${TOKEN_FILE:-.tokens/${SCOPE_PROFILE:-default}.at}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    client|code)     MODE="$1"; shift ;;
    --issuer)        ISSUER="$2"; shift 2 ;;
    --client-id)     CID="$2"; shift 2 ;;
    --client-secret) warn "passing secrets via --client-secret is visible in shell history/process list — prefer \$OIDC_CLIENT_SECRET"; CSECRET="$2"; shift 2 ;;
    --scope)         SCOPE="$2"; shift 2 ;;
    --resources)     RESOURCES="$2"; RESOURCES_SET=1; shift 2 ;;
    --save)          SAVE=1; shift ;;
    -h|--help)       sed -n '2,/^set -euo/s/^# \{0,1\}//p' "$0"; exit 0 ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

read -r -a RESOURCE_ARR <<< "$RESOURCES"
RESOURCE_1="${RESOURCE_ARR[0]}"
RESOURCE_2="${RESOURCE_ARR[1]:-${RESOURCE_ARR[0]}}"

TOKEN_URL=""; AUTH_URL=""; USERINFO_URL=""; TMP_OUT=""
SUMMARY=""; SUMMARY_MD=""; STATUS=0

# ── Helpers ─────────────────────────────────────────────────────────────────

result() {
  SUMMARY+="$(printf '  %-42s %s' "$1" "$2")"$'\n'
  SUMMARY_MD+="| $1 | \`${2//|/\\|}\` |"$'\n'
}

post() { curl -sS -u "${CID}:${CSECRET}" "$@" "$TOKEN_URL"; }

field() { jq -r --arg k "$1" '.[$k] // empty' <<<"$2" 2>/dev/null || true; }

err_of() { jq -c '{error, error_description}' <<<"$1" 2>/dev/null || echo "${1:0:300}"; }

b64json() {
  python3 -I -c 'import sys,json,base64; p=sys.argv[1]; p+="="*(-len(p)%4); print(json.dumps(json.loads(base64.urlsafe_b64decode(p))))' "$1" 2>/dev/null
}

jwt_part() { # $1 token, $2 index (0 header, 1 claims); prints JSON or nothing
  local parts; IFS=. read -r -a parts <<<"$1"
  if [[ ${#parts[@]} -eq 3 ]]; then b64json "${parts[$2]}" || true; fi
}

mask() {
  if [[ "$MASK" = 1 ]]; then
    jq '(.. | objects | select(has("sub")) | .sub) |= "<sub>"
        | (.. | objects | select(has("email")) | .email) |= "<email>"
        | (.. | objects | select(has("voperson_id")) | .voperson_id) |= "<voperson_id>"'
  else jq .; fi
}

aud_has() { # $1 claims JSON, $2 resource
  jq -e --arg r "$2" '(.aud // []) | (if type == "array" then . else [.] end) | index($r) != null' <<<"$1" >/dev/null 2>&1
}

uri() { jq -rn --arg v "$1" '$v|@uri'; }

USERINFO_JSON="{}"
fetch_userinfo() { # $1 access token; prints userinfo, sets USERINFO_JSON
  local ui meta up
  USERINFO_JSON="{}"
  [[ -n "$USERINFO_URL" ]] || { echo "(no userinfo_endpoint)"; return 0; }
  ui=$(curl -sS -w '\nHTTP %{http_code} %{content_type}' -H "Authorization: Bearer $1" "$USERINFO_URL")
  meta=${ui##*$'\n'}; ui=${ui%$'\n'HTTP*}
  echo "($meta)"
  if jq -e 'type == "object"' >/dev/null 2>&1 <<<"$ui"; then
    USERINFO_JSON="$ui"
  else
    IFS=. read -r _ up _ <<<"$ui"
    if [[ -n "${up:-}" ]] && b64json "$up" >/dev/null; then
      echo "(signed JWT userinfo)"; USERINFO_JSON="$(b64json "$up")"
    else
      echo "${ui:0:300}"; return 0
    fi
  fi
  mask <<<"$USERINFO_JSON"
}

claim_features() { # $1 label, $2 header JSON, $3 claims JSON, $4 userinfo JSON
  local src json ents user posix
  result "$1: typ" "$(jq -r '.typ // "-"' <<<"$2")"
  result "$1: wlcg.ver" "$(jq -r '.["wlcg.ver"] // "missing"' <<<"$3")"
  result "$1: aud" "$(jq -c '.aud // "missing"' <<<"$3")"
  for src in token userinfo; do
    if [[ $src = token ]]; then json="$3"; else json="$4"; fi
    ents=$(jq -r '(.entitlements // .eduperson_entitlement // []) | if type == "string" then [.] else . end | length' <<<"$json")
    user=$(jq -r '.preferred_username // empty' <<<"$json")
    posix="missing"
    if [[ -n "$user" ]]; then
      if [[ "$user" =~ $POSIX_RE ]]; then posix="POSIX-safe (${#user} chars)"; else posix="not POSIX-safe (${#user} chars)"; fi
    fi
    result "$1: entitlements in $src" "$ents"
    result "$1: preferred_username in $src" "$posix"
  done

  # Claim name for XrdSciTokens groups_claim, and mapfile rule stubs per entitlement
  local claim
  claim=$(jq -r 'if has("eduperson_entitlement") then "eduperson_entitlement" elif has("entitlements") then "entitlements" else empty end' <<<"$4")
  result "$1: groups_claim for userinfo" "${claim:-none}"
  if [[ -n "$claim" ]]; then
    echo "-- mapfile rule stubs (set result to a local account)"
    jq -c --arg c "$claim" '.[$c] | if type == "string" then [.] else . end | .[] | {group: ., result: "<local-user>"}' <<<"$4"
  fi
}

save_token() { # $1 access token; only with --save, never the refresh token
  [[ "$SAVE" = 1 && -n "$1" ]] || return 0
  local dir exp
  dir=$(dirname "$TOKEN_FILE")
  if git rev-parse --is-inside-work-tree >/dev/null 2>&1 && ! git check-ignore -q "$TOKEN_FILE"; then
    die "$TOKEN_FILE is not git-ignored; add ${dir}/ to .gitignore first"
  fi
  (umask 077 && mkdir -p "$dir" && printf '%s' "$1" > "$TOKEN_FILE")
  chmod 600 "$TOKEN_FILE"
  exp=$(jq -r '.exp // empty' <<<"$(jwt_part "$1" 1)" 2>/dev/null || true)
  if [[ -n "$exp" ]]; then
    exp=$(python3 -I -c 'import sys,datetime; print(datetime.datetime.fromtimestamp(int(sys.argv[1]), datetime.timezone.utc).strftime("%H:%M UTC"))' "$exp")
  fi
  result "saved access token" "${TOKEN_FILE}${exp:+ (expires ${exp})}"
}

show_token() { # $1 label, $2 token response; prints claims and userinfo, records features
  local at header claims
  at=$(field access_token "$2")
  echo "granted scope: $(field scope "$2")"
  header=$(jwt_part "$at" 0); claims=$(jwt_part "$at" 1)
  if [[ -z "$claims" ]]; then
    echo "access token is opaque (not a JWT)"; result "$1: access token" "opaque"
    header="{}"; claims="{}"
  else
    echo "-- header";   jq . <<<"$header"
    echo "-- claims";   mask <<<"$claims"
  fi
  echo "-- userinfo"; fetch_userinfo "$at"
  claim_features "$1" "$header" "$claims" "$USERINFO_JSON"
  save_token "$at"
}

# ── Logic Blocks ────────────────────────────────────────────────────────────

validate_args() {
  [[ -n "$ISSUER" ]] || die "--issuer or \$OIDC_ISSUER is required"
  [[ -n "$CID" ]]    || die "--client-id or \$OIDC_CLIENT_ID is required"
  if [[ -z "$CSECRET" ]]; then read -rsp "Client secret: " CSECRET; echo; fi
  [[ -n "$CSECRET" ]] || die "client secret required"
}

resolve_endpoints() {
  local discovery
  discovery=$(curl -fsS "${ISSUER%/}/.well-known/openid-configuration") \
    || die "could not fetch ${ISSUER%/}/.well-known/openid-configuration"
  TOKEN_URL=$(field token_endpoint "$discovery")
  AUTH_URL=$(field authorization_endpoint "$discovery")
  USERINFO_URL=$(field userinfo_endpoint "$discovery")
  [[ -n "$TOKEN_URL" ]] || die "no token_endpoint in discovery"
  log "TOKEN_URL=$TOKEN_URL"
}

# 1. client_credentials — claims, userinfo
test_client_credentials() {
  echo "=== 1. client_credentials ==="
  local resp
  resp=$(post --data-urlencode grant_type=client_credentials --data-urlencode "scope=${SCOPE}")
  if [[ -z "$(field access_token "$resp")" ]]; then
    result "client_credentials" "FAILED $(err_of "$resp")"
    warn "client_credentials FAILED: $(err_of "$resp")"; STATUS=1; return 1
  fi
  result "client_credentials" "ok"
  show_token "service" "$resp"
}

# 2. client_credentials + resource= — does aud reflect it?
test_resource_audience() {
  echo; echo "=== 2. client_credentials + resource=${RESOURCE_1} ==="
  local resp claims
  resp=$(post --data-urlencode grant_type=client_credentials --data-urlencode "scope=${SCOPE}" \
              --data-urlencode "resource=${RESOURCE_1}")
  claims=$(jwt_part "$(field access_token "$resp")" 1)
  if [[ -z "$claims" ]]; then result "resource= (client_credentials)" "FAILED $(err_of "$resp")"; return 0; fi
  echo "aud: $(jq -c '.aud // "missing"' <<<"$claims")"
  if aud_has "$claims" "$RESOURCE_1"; then result "resource= -> aud" "yes"; else result "resource= -> aud" "no"; fi
}

# 3. token exchange (access token) — aud and act of the exchanged token
test_token_exchange() {
  echo; echo "=== 3. token exchange (${RESOURCE_1} -> ${RESOURCE_2}) ==="
  local subject resp claims
  subject=$(field access_token "$(post --data-urlencode grant_type=client_credentials \
              --data-urlencode "scope=${SCOPE}" --data-urlencode "resource=${RESOURCE_1}")")
  [[ -n "$subject" ]] || { result "token exchange" "skipped (no subject token)"; return 0; }
  resp=$(post --data-urlencode grant_type=urn:ietf:params:oauth:grant-type:token-exchange \
              --data-urlencode "subject_token=${subject}" \
              --data-urlencode subject_token_type=urn:ietf:params:oauth:token-type:access_token \
              --data-urlencode requested_token_type=urn:ietf:params:oauth:token-type:access_token \
              --data-urlencode "resource=${RESOURCE_2}" --data-urlencode "scope=${SCOPE}")
  claims=$(jwt_part "$(field access_token "$resp")" 1)
  if [[ -z "$claims" ]]; then result "token exchange" "FAILED $(err_of "$resp")"; return 0; fi
  mask <<<"$claims"
  result "token exchange" "ok"
  if aud_has "$claims" "$RESOURCE_2"; then result "token exchange: resource= -> aud" "yes"; else result "token exchange: resource= -> aud" "no"; fi
  result "token exchange: act" "$(jq -c '.act // "missing"' <<<"$claims")"
}

# 4. refresh_token grant — does aud carry over?
test_refresh_grant() {
  echo; echo "=== 4. refresh_token grant (resource=${RESOURCE_1}) ==="
  local rt resp claims
  rt=$(field refresh_token "$(post --data-urlencode grant_type=client_credentials \
         --data-urlencode "scope=${SCOPE} offline_access" --data-urlencode "resource=${RESOURCE_1}")")
  [[ -n "$rt" ]] || { result "refresh token (client_credentials)" "not issued"; return 0; }
  resp=$(post --data-urlencode grant_type=refresh_token --data-urlencode "refresh_token=${rt}" \
              --data-urlencode "resource=${RESOURCE_1}")
  claims=$(jwt_part "$(field access_token "$resp")" 1)
  if [[ -z "$claims" ]]; then result "refresh grant" "FAILED $(err_of "$resp")"; return 0; fi
  result "refresh grant" "ok"
  if aud_has "$claims" "$RESOURCE_1"; then result "refresh grant: aud kept" "yes"; else result "refresh grant: aud kept" "no"; fi
}

# 5. token exchange requesting a refresh_token
test_exchange_refresh_token() {
  echo; echo "=== 5. token exchange -> refresh_token ==="
  local subject resp
  subject=$(field access_token "$(post --data-urlencode grant_type=client_credentials \
              --data-urlencode "scope=${SCOPE}" --data-urlencode "resource=${RESOURCE_1}")")
  [[ -n "$subject" ]] || { result "exchange -> refresh_token" "skipped (no subject token)"; return 0; }
  resp=$(post --data-urlencode grant_type=urn:ietf:params:oauth:grant-type:token-exchange \
              --data-urlencode "subject_token=${subject}" \
              --data-urlencode subject_token_type=urn:ietf:params:oauth:token-type:access_token \
              --data-urlencode requested_token_type=urn:ietf:params:oauth:token-type:refresh_token \
              --data-urlencode "resource=${RESOURCE_2}" --data-urlencode "scope=${SCOPE}")
  if [[ -n "$(field refresh_token "$resp")" ]]; then result "exchange -> refresh_token" "yes"
  else result "exchange -> refresh_token" "no $(err_of "$resp")"; fi
}

# 6. authorization code + PKCE — user token, claims, userinfo
test_authorization_code() {
  echo "=== 6. authorization code (user token) ==="
  [[ -n "$AUTH_URL" ]] || die "no authorization_endpoint in discovery"
  local port verifier challenge state out listener url code got_state err err_desc resp claims
  port=$(python3 -I -c 'import sys,urllib.parse as u; print(u.urlparse(sys.argv[1]).port or 80)' "$REDIR")
  if lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then
    die "port $port is in use; stop that service or set REDIRECT_URI"
  fi
  verifier=$(openssl rand -base64 48 | tr -d '=+/\n' | cut -c1-64)
  challenge=$(printf %s "$verifier" | openssl dgst -sha256 -binary | openssl base64 | tr '+/' '-_' | tr -d '=\n')
  state=$(openssl rand -hex 16)
  out=$(mktemp); TMP_OUT="$out"; trap 'rm -f "${TMP_OUT:-}"' EXIT

  # One-shot local listener that captures ?code= from the redirect
  python3 -I - "$port" "$out" <<'PY' &
import sys, http.server, urllib.parse
port, out = int(sys.argv[1]), sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        q = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
        with open(out, "w") as f:
            f.write("\n".join(q.get(k, [""])[0] for k in ("code", "state", "error", "error_description")))
        self.send_response(200); self.send_header("Content-Type", "text/plain"); self.end_headers()
        self.wfile.write(b"Done, you can close this tab.")
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", port), H).handle_request()
PY
  listener=$!

  url="${AUTH_URL}?response_type=code&client_id=$(uri "$CID")&redirect_uri=$(uri "$REDIR")&scope=$(uri "$SCOPE")&state=${state}&code_challenge=${challenge}&code_challenge_method=S256"
  [[ "$RESOURCES_SET" = 1 ]] && url="${url}&resource=$(uri "$RESOURCE_1")"
  echo "Log in in the browser (waiting up to 3 min)..."
  if command -v open >/dev/null; then open "$url"; else xdg-open "$url" >/dev/null 2>&1 || echo "Open: $url"; fi

  for _ in $(seq 180); do [[ -s "$out" ]] && break; sleep 1; done
  kill "$listener" 2>/dev/null || true
  [[ -s "$out" ]] || die "no redirect received"
  { read -r code; read -r got_state; read -r err; read -r err_desc; } < "$out" || true
  [[ -z "$err" ]] || { result "authorization code" "FAILED $err ${err_desc}"; STATUS=1; return 1; }
  [[ "$got_state" = "$state" ]] || die "state mismatch"

  local res_args=()
  [[ "$RESOURCES_SET" = 1 ]] && res_args=(--data-urlencode "resource=${RESOURCE_1}")
  resp=$(post --data-urlencode grant_type=authorization_code --data-urlencode "code=${code}" \
              --data-urlencode "redirect_uri=${REDIR}" --data-urlencode "code_verifier=${verifier}" \
              ${res_args[@]+"${res_args[@]}"})
  if [[ -z "$(field access_token "$resp")" ]]; then
    result "authorization code" "FAILED $(err_of "$resp")"; STATUS=1; return 1
  fi
  result "authorization code" "ok"
  show_token "user" "$resp"
  if [[ "$RESOURCES_SET" = 1 ]]; then
    claims=$(jwt_part "$(field access_token "$resp")" 1)
    if aud_has "$claims" "$RESOURCE_1"; then result "user: resource= -> aud" "yes"; else result "user: resource= -> aud" "no"; fi
  fi
  result "user: refresh token issued" "$([[ -n "$(field refresh_token "$resp")" ]] && echo yes || echo no)"
}

print_summary() {
  echo; echo "=== Summary (${ISSUER}, ${MODE}) ==="
  printf '%s' "$SUMMARY"
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    {
      echo "### IdP token features: \`${ISSUER}\` (${MODE})"
      echo
      echo "| Check | Result |"
      echo "|---|---|"
      printf '%s' "$SUMMARY_MD"
      echo
    } >> "$GITHUB_STEP_SUMMARY"
  fi
}

# ── Main Entry Point ────────────────────────────────────────────────────────

main() {
  validate_args
  resolve_endpoints
  if [[ "$MODE" = code ]]; then
    test_authorization_code || true
  else
    if test_client_credentials; then
      test_resource_audience
      test_token_exchange
      test_refresh_grant
      test_exchange_refresh_token
    fi
  fi
  print_summary
  exit "$STATUS"
}

main
