#!/bin/bash
# Local accounts for token username mapping (stand-in for the site directory).
# Usage: local-accounts.sh <data-dir> [service-user]
set -e
DATA=${1:-/data}
SVC=${2:-}
USERS=${LOCAL_USERS:-}

getent group deprucio >/dev/null || groupadd deprucio
for u in $USERS; do
  id "$u" >/dev/null 2>&1 || useradd -M -N -g deprucio -s /usr/sbin/nologin "$u"
done
if [ -n "$SVC" ]; then
  usermod -aG deprucio "$SVC"
fi

# Shared data area: group deprucio, setgid, group-writable by default.
chown -R "${SVC:-root}:deprucio" "$DATA" 2>/dev/null || true
chmod -R g+rwX "$DATA" 2>/dev/null || true
find "$DATA" -type d -exec chmod g+s {} + 2>/dev/null || true
if command -v setfacl >/dev/null; then
  setfacl -R -d -m g::rwx,o::--- "$DATA" || true
fi
