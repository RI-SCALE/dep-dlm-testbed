#!/usr/bin/env bash
set -euo pipefail

echo "Preparing host TLS certs..."

# Create directory for host certs (internal to container)
mkdir -vp /etc/grid-security/xrd

# Copy from RO mount to writable location
if [[ -f /tmp/xrdcert.pem ]]; then
    cp /tmp/xrdcert.pem /etc/grid-security/xrd/xrdcert.pem
fi

if [[ -f /tmp/xrdkey.pem ]]; then
    cp /tmp/xrdkey.pem /etc/grid-security/xrd/xrdkey.pem
    chmod 400 /etc/grid-security/xrd/xrdkey.pem
fi

# Ownership is handled by fsGroup 1000 usually, but we ensure it here
chown -R xrootd:xrootd /etc/grid-security/xrd || true

echo "✔ CA trust bundle already prepared by init container"

mkdir -p /data
# Local accounts for xrootd-multiuser (stand-in for the site directory, Design-006);
# images without the helper (e.g. upstream on the validation VM) keep the old ownership.
if [[ -x /usr/local/bin/local-accounts.sh ]]; then
    /usr/local/bin/local-accounts.sh /data xrootd
else
    chown -R xrootd:xrootd /data || true
fi

# Check for specific CA hash if needed for debugging
ls /etc/grid-security/certificates/5fca1cb1* 2>/dev/null || true
ls /etc/grid-security/certificates/b96dc756* 2>/dev/null || true

update-ca-trust 2>/dev/null || true

if [ -z "${SCITOKEN_CONFIG_VALIDATION_IGNORED_CLAIMS:-}" ] && [ -s /etc/xrootd/ignored-claims ]; then
  SCITOKEN_CONFIG_VALIDATION_IGNORED_CLAIMS="$(tr -d '[:space:]' < /etc/xrootd/ignored-claims)"
  export SCITOKEN_CONFIG_VALIDATION_IGNORED_CLAIMS
fi

exec /docker-entrypoint.sh
