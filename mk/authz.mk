# AuthN/AuthZ: IdP tokens, OPA policies, ODRL.
# Included from the Makefile after mk/config.mk.
#
# The OPA policy bundle version is pinned in the Compose files
# (OPA_POLICY_VERSION, overridable from the environment) and in the opa
# values (policyBundle.version) for k8s (Design-010).

# WP4 ODRL policy repository — read-only client (client_credentials, policies:read)
ODRL_CLIENT_ID     ?= 39b16c41-267f-46a8-984d-6adea53a7f0b
ODRL_CLIENT_SECRET ?=
FLOW ?= client
SAVE ?=

## AuthN / AuthZ

.PHONY: verify-idp-token
verify-idp-token: ## Verify IdP token features for SCOPE_PROFILE (FLOW=client|code, SAVE=1 stores the access token in .tokens/). Needs OIDC_CLIENT_SECRET.
	@case "$(SCOPE_PROFILE)" in \
	  egi-dev) \
	    SCOPE_PROFILE=$(SCOPE_PROFILE) scripts/verify-idp-token.sh $(FLOW) $(if $(SAVE),--save) \
	      --issuer https://aai-dev.egi.eu/auth/realms/egi \
	      --client-id 699e9e29-29e8-4220-8863-5306d8a7feb8 \
	      --scope "$(if $(filter code,$(FLOW)),openid profile entitlements,openid profile entitlements offline_access read:/ write:/)" ;; \
	  ls-aai-dev) \
	    SCOPE_PROFILE=$(SCOPE_PROFILE) scripts/verify-idp-token.sh $(FLOW) $(if $(SAVE),--save) \
	      --issuer https://login.aai.lifescience-ri.eu/oidc/ \
	      --client-id 4ff05c0b-1d83-42b7-a00a-8bd162df4165 \
	      --scope "openid profile email offline_access eduperson_entitlement" ;; \
	  *) echo "Unknown SCOPE_PROFILE=$(SCOPE_PROFILE), expected egi-dev or ls-aai-dev"; exit 1 ;; \
	esac

.PHONY: check-claims
check-claims: ## Decode entitlements/acr claims for every realm user (or USER=<name>)
ifeq ($(RUNTIME),compose)
	python3 scripts/check_user_claims.py --keycloak-url http://localhost:8080 $(if $(USER),--user $(USER))
else
	@$(KUBECTL) port-forward svc/keycloak 18080:8080 >/dev/null 2>&1 & \
	PF_PID=$$!; \
	trap "kill $$PF_PID 2>/dev/null" EXIT; \
	sleep 2; \
	python3 scripts/check_user_claims.py --keycloak-url http://localhost:18080 $(if $(USER),--user $(USER))
endif

.PHONY: reload-policies
reload-policies: ## Reassemble the OPA bundle with configs/opa data and restart OPA (RUNTIME=compose|k8s)
ifeq ($(RUNTIME),k8s)
	K8S_NAMESPACE=$(K8S_NAMESPACE) SCOPE_PROFILE=$(SCOPE_PROFILE) TOKEN_MODE=$(TOKEN_MODE) \
	  scripts/render-testbed-configmaps.sh
	$(KUBECTL) rollout restart deploy/opa
	$(KUBECTL) rollout status deploy/opa --timeout=180s
else
	$(COMPOSE) up -d --force-recreate opa-bundle opa-init opa
endif

.PHONY: fetch-odrl-policies
fetch-odrl-policies: ## Print the DEP ODRL policies from the WP4 policy repository. Needs ODRL_CLIENT_SECRET.
	@[ -n "$(ODRL_CLIENT_SECRET)" ] || \
	  { echo "ERROR: ODRL_CLIENT_SECRET must be set (EGI Check-in dev client with policies:read)"; exit 1; }
	@ODRL_CLIENT_ID='$(ODRL_CLIENT_ID)' ODRL_CLIENT_SECRET='$(ODRL_CLIENT_SECRET)' \
	  ./scripts/fetch-odrl-policies.sh
