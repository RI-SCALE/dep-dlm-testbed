# Setup: upstream patches, certificates, testbed init.
# Included from the Makefile after mk/config.mk.

RUCIO_REF    ?= 41.2.1
FTS_REST_REF ?= v3.14.0

RUCIO_URL    := https://github.com/rucio/rucio.git
FTS_REST_URL := https://gitlab.cern.ch/fts/fts-rest-flask.git

## Setup

.PHONY: patches
patches: ## Regenerate patches/ against pinned upstream refs
	./scripts/make-patches.sh rucio    $(RUCIO_URL)    $(RUCIO_REF)    overrides/rucio.manifest    patches/rucio
	./scripts/make-patches.sh fts-rest $(FTS_REST_URL) $(FTS_REST_REF) overrides/fts-rest.manifest patches/fts-rest

.PHONY: patches-check
patches-check: patches ## Fail if patched files changed without regenerating patches
	@if [ -n "$$(git status --porcelain -- patches/)" ]; then \
		git status --short -- patches/; git diff -- patches/; \
		echo "::error::patches/ is stale — run 'make patches' and commit the result"; exit 1; \
	fi

.PHONY: certs
certs: ## Generate CA and host certificates
	./scripts/generate-certs.sh

.PHONY: init
init: ## Init testbed accounts, RSEs, OIDC seed
	@$(TEST_OIDC_ENV) \
	SCOPE_PROFILE=$(SCOPE_PROFILE) TOKEN_MODE=$(TOKEN_MODE) \
	RUNTIME=$(RUNTIME) K8S_NAMESPACE=$(K8S_NAMESPACE) GITOPS_ENV=$(GITOPS_ENV) \
	RUCIO_DB_HOST='$(RUCIO_DB_HOST)' RUCIO_DB_PASSWORD='$(RUCIO_DB_PASSWORD)' \
	S3_ACCESS_KEY='$(S3_ACCESS_KEY)' \
	S3_SECRET_KEY='$(S3_SECRET_KEY)' \
	./scripts/init-testbed.sh
