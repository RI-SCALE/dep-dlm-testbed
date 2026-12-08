#!/bin/bash
set -e

update-ca-certificates --fresh

/usr/local/bin/local-accounts.sh /data teapot
echo "root ALL=(teapot,%deprucio) NOPASSWD: ALL" > /etc/sudoers.d/teapot-users
chmod 0440 /etc/sudoers.d/teapot-users

CONFIG=/etc/teapot/config.ini
echo "=== Teapot config ==="
grep -E "^(trusted_OP|mapping|mapping_file|Teapot_CA|hostname|port) " "$CONFIG" || true
echo "====================="

exec python3 /usr/share/teapot/teapot.py
