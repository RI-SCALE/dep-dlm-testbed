# Backlog

The testbed validates the DEP DLM architecture; validated patterns are
promoted into `dep-dlm-deployment` for partner deployments. Sections follow
that path, from validation to adoption.

## 1. Architecture validation

- [x] E2E tests: transfers (XRootD, Teapot WebDAV, XRootD→Storm-WebDAV, Copernicus S3), datasets, rule deletion lifecycle via the daemons
- [x] `DAEMON_MODE` (direct | daemons) on Compose and Kubernetes
- [x] Identity providers: EGI Check-In Dev and LS AAI (Perun), managed and unmanaged token modes — [runbook 05](docs/runbooks/05-adding-a-new-idp-profile.md)
- [x] Authorization: Rucio delegates to OPA via the `rucio_opa_v1_policy` package, reusing [rucio-opa-policy-package](https://github.com/RI-SCALE/rucio-opa-policy-package/tree/main); enabled on sandbox and staging
- [x] Map EGI user entitlements (e.g. `ri-scale-*` groups) to ODRL tiers
- [x] Map LS AAI user entitlements to ODRL tiers
- [ ] Storage authorization hardening ([ADR-007](docs/adrs/adr-007-identity-mapping-on-hpc-storage.md), [Design-006](docs/design/design-doc-006-storage-identity-mapping.md)): per-user accounts (username claim on Keycloak, `sub` mapping on external IdPs) and entitlement-based path rules instead of Teapot's shared `teapot` mapping and XRootD's `u * /data a`
- [x] External storage: testbed-owned XRootD/Teapot VM with public endpoint, registered as RSEs, e2e tests run against it
- [x] Upstream compatibility: minimal patches to Rucio, FTS, Teapot documented in [docs/patches.md](docs/patches.md); FTS manages the token lifecycle (token exchange)

## 2. Production architecture validation

- [x] GitOps with Argo CD and Flux (sandbox, staging), upstream charts with DEP DLM overlays
- [x] Terraform on GCP: GKE, Cloud SQL, Secret Manager + External Secrets, Gateway API public endpoints; full rebuild validated in CI
- [x] Observability: Managed Prometheus, Cloud Logging, Cloud Monitoring dashboards and alert policies — [design doc 005](docs/design/design-doc-005-observability.md)
- [ ] Decide whether transfer events are needed beyond metrics and logs (design-005 phase 3: Hermes to the log backend vs ActiveMQ/OpenSearch)
- [ ] Production reference environment applied and validated end to end
- [ ] Check-In demo/prod: split the Rucio OIDC client into a user client (authorization code, token exchange) and a client_credentials-only service client; patch `request_token`'s cc path to use the `SCIM` entry
- [ ] TLS and trust: align with the CERN Rucio instance and the partner documentation (Confluence); partners bring a private PKI or a public CA for Rucio/FTS host certificates and public TLS on the Gateway (cert-manager); FTS and storage trust the IGTF/public CAs of real RSEs
- [ ] On-premises: single-node reference validated in `dep-dlm-deployment` (kubeadm, PostgreSQL, Vault); open: partner ownership of Kubernetes, databases and Vault; fleet offerings (GKE Enterprise, Azure Arc, EKS Anywhere) and GitOps against attached clusters
- [x] Usage reporting: nightly reporter (Rucio → ARGO Accounting), dry-run on Compose, Helm, Flux and Argo CD; read-only OPA tier `rucio:reporter` — [design doc 009](docs/design/design-doc-009-dep-dlm-transfer-usage-reporter-for-argo-accounting.md)
- [x] Usage reporter on external IdPs (EGI Check-In Dev, LS AAI): client_credentials tokens carry no entitlement; asked both IdPs, bridge is an `iss` + `sub` whitelist in OPA
- [ ] Usage reporter writes to ARGO devel, then staging and production (needs GRNET credentials)

## 3. Production enablement

Tracked in [dep-dlm-deployment](https://github.com/RI-SCALE/dep-dlm-deployment) (curated Terraform/GitOps, deployment CI, promotion, upgrades).
Testbed side:

- [ ] Partner runbooks: [01–07](docs/runbooks/) done; open: TLS and trust (once decided, section 2)

## 4. Technology evolution

- [ ] FTS: FTS-EGI (FTS3) is decommissioned from March 2027; move the CERN instance to an FTS3 instance carrying our patches (planned at DESY) and to FTS4 once it supports S3
- [ ] **Optional:** second hyperscaler (EKS/AKS) and Vault-backed secrets on a hyperscaler
- [ ] Additional storage technologies, as use cases require

## 5. Research infrastructure adoption

- [x] Third-party copies from public RI holdings (ENES_DKRZ, EBI_BIA_BIOSTUDIES): HTTP-TPC pull into TEAPOT1 and XRD3, as on the CERN RI-SCALE instance (`make test-public-ri-transfers`)
- [ ] Third-party copies from RI S3 storage that rejects bearer tokens (e.g. EBI LivingObjects, WEKA S3): read-only S3 keys on the source, token on the destination (MUSICA); validate in the testbed with the RI's credentials, then on the production FTS once it carries the patches (fts3 !98, Rucio `s3s`)
- [ ] Third-party copies from token-protected RI storage (e.g. EISCAT WebDAV): clarify the accepted issuer/audience, then an E2E test that uploads its own test file first
- [ ] e-infra trial (from mid-January): deploy `dep-dlm-deployment` on a single node at an e-infra site to validate the e-infra deployment model (KPI05); e-infra or RI operators then replicate it from the docs alone, and findings go back into the docs
- [ ] WP3 alignment: assess extending `dep-dlm-deployment` to the WP3 frameworks (containers deployed via interLink), as a fixed core (Rucio, FTS) plus pluggable components; collect per RI/use case the components needed and the operator (RI or e-infra)
- [ ] Operational handover to partners, after the e-infra trial
