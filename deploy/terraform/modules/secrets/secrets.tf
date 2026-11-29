locals {
  # The profile's single entry; the issuer key, client id/secret are placeholders there.
  idp_profile = one(values(jsondecode(file(
    "${path.module}/../../../../configs/rucio/${var.scope_profile}/idpsecrets.json.example"
  ))))
  # FTS token-exchange profile from the sandbox profile's fts3config (e.g. lsaai); empty if unset.
  fts_resource_profile = try(regex(
    "OidcResourceIndicatorProfile=(\\S+)",
    file("${path.module}/../../../../configs/fts/${var.scope_profile}/fts3config")
  )[0], "")
}

resource "google_secret_manager_secret_version" "secrets" {
  secret = google_secret_manager_secret.this["secrets"].id
  secret_data = jsonencode({
    "server.cfg" = templatefile("${path.module}/templates/rucio.cfg.tftpl", {
      rucio_db_host          = var.rucio_db_host
      rucio_db_password      = var.rucio_db_password
      rucio_host             = var.rucio_host
      rucio_internal_host    = "http://localhost"
      bootstrap_userpass_pwd = var.bootstrap_userpass_pwd
      oidc_issuer            = var.oidc_issuer
      oidc_token_strategy    = var.token_mode == "managed" ? "exchange" : "client_credentials"
      # EGI Check-in never grants offline_access to client_credentials tokens
      # (the usage reporter's); configs/rucio/egi-dev/server.*.cfg validate
      # without it. LS AAI keeps it, as configs/rucio/ls-aai-dev/ does.
      oidc_expected_scope    = var.scope_profile == "egi-dev" ? join(" ", [for s in split(" ", var.oidc_expected_scope) : s if s != "offline_access"]) : var.oidc_expected_scope
      oidc_expected_audience = var.oidc_expected_audience
    })
    "alembic.ini" = templatefile("${path.module}/templates/alembic.ini.tftpl", {
      rucio_db_host     = var.rucio_db_host
      rucio_db_password = var.rucio_db_password
    })
    "idpsecrets.json" = templatefile("${path.module}/templates/idpsecrets.json.tftpl", {
      oidc_issuer           = var.oidc_issuer
      oidc_client_id        = var.oidc_client_id
      oidc_client_secret    = var.oidc_client_secret
      rucio_public_hostname = var.rucio_host
      idp_scope             = local.idp_profile.scope
      idp_capabilities      = local.idp_profile.capabilities
    })
    "oidc-client.cfg" = templatefile("${path.module}/templates/oidc-client.cfg.tftpl", {
      rucio_host          = var.rucio_host
      oidc_issuer         = var.oidc_issuer
      oidc_expected_scope = var.oidc_expected_scope
      oidc_client_account = var.oidc_client_account
    })
    "userpass-client.cfg" = templatefile("${path.module}/templates/userpass-client.cfg.tftpl", {
      rucio_host        = var.rucio_host
      userpass_username = var.userpass_username
      userpass_password = var.userpass_password
      userpass_account  = var.userpass_account
    })
    "fts3restconfig" = templatefile("${path.module}/templates/fts3restconfig.tftpl", {
      site_name                = var.site_name
      fts_db_host              = var.fts_db_host
      fts_db_password          = var.fts_db_password
      oidc_issuer              = var.oidc_issuer
      allow_non_managed_tokens = var.token_mode == "unmanaged"
    })
    "fts3config" = templatefile("${path.module}/templates/fts3config.tftpl", {
      site_name            = var.site_name
      fts_db_host          = var.fts_db_host
      fts_db_password      = var.fts_db_password
      fts_resource_profile = local.fts_resource_profile
    })
    "docker-entrypoint.sh" = templatefile("${path.module}/templates/fts3-docker-entrypoint.sh.tftpl", {
      fts_db_host = var.fts_db_host
    })
    "valstorage-ip" = var.storage_ip
    # sql_exporter DSNs (design doc 005), read by the observability chart's
    # exporters via exporters.<db>.dsnSecret. Passwords are URL-encoded.
    "rucio-db-dsn"                 = "postgres://rucio:${urlencode(var.rucio_db_password)}@${var.rucio_db_host}:5432/rucio?sslmode=disable"
    "fts-db-dsn"                   = "mysql://fts:${urlencode(var.fts_db_password)}@${var.fts_db_host}:3306/fts"
    "usage-reporter-client-secret" = var.reporter_rucio_client_secret
    "usage-reporter-token-url"     = var.reporter_rucio.token_url
    "usage-reporter-client-id"     = var.reporter_rucio.client_id
    "usage-reporter-scope"         = var.reporter_rucio.scope
    "usage-reporter-resource"      = var.reporter_rucio.resource
  })
}
