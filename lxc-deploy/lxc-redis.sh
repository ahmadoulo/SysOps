#!/usr/bin/env bash
# =============================================================================
# lxc-redis.sh — LXC Redis (community-script) : IP fixe, requirepass, nom en majuscules
#
#   ./lxc-redis.sh                                   → mode interactif
#   ./lxc-redis.sh <CTID> <HOSTNAME> <IP/CIDR> [GATEWAY] [BRIDGE] [VLAN]
#   ex: ./lxc-redis.sh 153 ACMEREDISPROD 192.168.1.48/24
#
# Variables optionnelles : RAM, DISK, CORES, DNS, FW=1
# =============================================================================
set -euo pipefail
# shellcheck source=lxc-common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lxc-common.sh"

APP_LABEL="Redis"; NAME_SUFFIX="REDIS"
DEF_RAM=2048; DEF_DISK=32; DEF_CORES=1

lxc_init "$@"
lxc_validate
lxc_confirm

PASS=$(openssl rand -hex 24)

lxc_create redis
lxc_network

pct exec "$CTID" -- bash -s <<EOF
set -e
CONF=/etc/redis/redis.conf
sed -i '/^requirepass /d' "\$CONF"
echo 'requirepass ${PASS}' >> "\$CONF"
sed -i 's/^bind .*/bind 0.0.0.0/' "\$CONF"
systemctl restart redis-server
EOF
sleep 2
CHECK=$(pct exec "$CTID" -- env REDISCLI_AUTH="$PASS" redis-cli ping 2>&1 || true)

lxc_creds_open
{
  echo "port=6379"
  echo "password=${PASS}"
  echo "test=REDISCLI_AUTH='<mot de passe>' redis-cli -h ${IPONLY} ping"
} >> "$CREDS"
lxc_done 6379
