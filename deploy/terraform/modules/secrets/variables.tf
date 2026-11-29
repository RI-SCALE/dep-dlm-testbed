variable "project_id" {
  description = "GCP project ID"
  type        = string
}

variable "name_prefix" {
  description = "Prefix applied to all secret IDs (e.g. dep-dlm-staging)"
  type        = string
}

variable "secret_names" {
  description = "Logical secret names to create empty containers for (values provisioned out-of-band)."
  type        = list(string)
  default = [
    "certs",
    "secrets",
  ]
}

variable "eso_service_account_email" {
  description = "Email of the GCP service account (from modules/kubernetes) that External Secrets Operator impersonates"
  type        = string
}

# --- Inputs for rendered secret content (rucio.cfg, fts3config, etc.) ----
# Wire these from environments/<env>/main.tf using the OTHER modules'
# outputs already available in that scope:
#   rucio_db_host        = module.rucio_database.private_ip_address
#   rucio_db_password    = module.rucio_database.rucio_db_password
#   fts_db_host           = module.fts_database.private_ip_address
#   fts_db_password        = module.fts_database.fts_db_password
#   token_mode             = var.token_mode (new var on environments/<env> —
#                             mirrors the sandbox's existing TOKEN_MODE
#                             concept; add with a default of "managed")

variable "rucio_db_host" {
  description = "Private IP of the rucio Cloud SQL instance (module.rucio_database.private_ip_address)"
  type        = string
}

variable "rucio_db_password" {
  description = "rucio DB user password (module.rucio_database.rucio_db_password) — sensitive, lands in this module's plan/state same as the password itself already does upstream"
  type        = string
  sensitive   = true
}

variable "rucio_host" {
  description = "Base URL the rucio client/auth host point at"
  type        = string
  default     = "http://rucio-server"
}

variable "bootstrap_userpass_pwd" {
  description = "Bootstrap ddmlab userpass password baked into rucio.cfg's [client]/[bootstrap] sections"
  type        = string
  sensitive   = true
}

variable "oidc_issuer" {
  description = "OIDC issuer URL shared by rucio.cfg, fts3config and idpsecrets.json"
  type        = string
}

variable "oidc_client_id" {
  description = "OIDC client ID owned by idpsecrets.json"
  type        = string
}

variable "oidc_client_secret" {
  description = "OIDC client secret owned by idpsecrets.json"
  type        = string
  sensitive   = true
}

variable "oidc_expected_scope" {
  description = "Space-separated scope string rucio.cfg's [oidc] expected_scope validates incoming tokens against. Must match what idpsecrets.json's capabilities.scope_map actually produces for this issuer (e.g. EGI: 'storage.read:/ storage.modify:/' if scope_map keys are used as-is, or 'read:/ write:/' if scope_map remaps them — check the issuer's idpsecrets.json before overriding). Differs per OIDC profile the same way oidc_issuer does."
  type        = string
  default     = "openid offline_access storage.read:/ storage.modify:/"
}

variable "oidc_client_account" {
  description = "Rucio account oidc-client.cfg authenticates as for interactive CLI use (rucio whoami/upload/download). Distinct from rucio.cfg's [client] account (root, used for internal bootstrap/admin calls)."
  type        = string
  default     = "randomaccount"
}

variable "userpass_username" {
  type    = string
  default = "ddmlab"
}
variable "userpass_account" {
  type    = string
  default = "ddmlab"
}
variable "userpass_password" {
  type      = string
  sensitive = true
}

variable "token_mode" {
  description = "managed (exchange, FTS manages token lifecycle) | unmanaged (client_credentials, AllowNonManagedTokens=True) — mirrors the sandbox's TOKEN_MODE"
  type        = string
  default     = "managed"
  validation {
    condition     = contains(["managed", "unmanaged"], var.token_mode)
    error_message = "token_mode must be 'managed' or 'unmanaged'."
  }
}

variable "site_name" {
  description = "FTS SiteName / rucio SiteName-equivalent"
  type        = string
  default     = "DOCKER"
}

variable "fts_db_host" {
  description = "Private IP of the fts Cloud SQL (MySQL) instance (module.fts_database.private_ip_address)"
  type        = string
}

variable "fts_db_password" {
  description = "fts DB user password (module.fts_database.fts_db_password) — sensitive"
  type        = string
  sensitive   = true
}

variable "storage_ip" {
  description = "Public IP of the validation-storage VM (staging only; null where there is none)"
  type        = string
  default     = null

  validation {
    condition     = var.storage_ip == null ? true : can(cidrhost("${var.storage_ip}/32", 0))
    error_message = "storage_ip must be a valid IPv4 address."
  }
}

variable "scope_profile" {
  description = "IdP profile under configs/rucio/ (e.g. egi-dev, ls-aai-dev); its idpsecrets.json.example supplies scope and capabilities, so staging matches the sandbox profile."
  type        = string
}

variable "oidc_expected_audience" {
  description = "Audience rucio.cfg's [oidc] expected_audience validates, and the resource Rucio requests its initial token for. Same logical name as the sandbox's external profiles (configs/rucio/<profile>/server.*.cfg); IdPs like LS AAI accept only absolute URIs here."
  type        = string
  default     = "https://fts.example.org/"
}

variable "reporter_rucio_client_secret" {
  description = "Usage reporter's client_credentials secret (testbed-secrets key usage-reporter-client-secret); human-provided, not generated by Terraform"
  type        = string
  sensitive   = true
  default     = ""
}

variable "reporter_rucio" {
  description = "Usage reporter's Rucio OIDC client (non-secret, resolved per scope_profile in mk/config.mk)"
  type = object({
    token_url = string
    client_id = string
    scope     = string
    resource  = string
  })
  default = { token_url = "", client_id = "", scope = "", resource = "" }
}
