#!/bin/bash
set -e

update-ca-certificates --fresh

# Local accounts for mapping = KEYCLOAK (stand-in for the site directory):
# one per preferred_username, all in the shared project group.
getent group deprucio >/dev/null || groupadd deprucio
for u in ${TEAPOT_LOCAL_USERS:-}; do
  id "$u" >/dev/null 2>&1 || useradd -M -N -g deprucio -s /usr/sbin/nologin "$u"
done
usermod -aG deprucio teapot
echo "root ALL=(teapot,%deprucio) NOPASSWD: ALL" > /etc/sudoers.d/teapot-users
chmod 0440 /etc/sudoers.d/teapot-users

# Shared data area: group deprucio, setgid, group-writable by default.
chown -R teapot:deprucio /data 2>/dev/null || true
chmod -R g+rwX /data 2>/dev/null || true
find /data -type d -exec chmod g+s {} + 2>/dev/null || true
if command -v setfacl >/dev/null; then
  setfacl -R -d -m g::rwx,o::--- /data || true
fi

CONFIG=/etc/teapot/config.ini
echo "=== Teapot config ==="
grep -E "^(trusted_OP|mapping|mapping_file|Teapot_CA|hostname|port) " "$CONFIG" || true
echo "====================="

exec python3 /usr/share/teapot/teapot.py
