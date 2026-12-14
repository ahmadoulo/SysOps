#!/usr/bin/env bash
# =============================================================================
# lxc-postgres.sh — LXC PostgreSQL (community-script) : IP fixe, version, base,
# utilisateur dédié, Adminer optionnel, nom en majuscules.
#
#   ./lxc-postgres.sh                                → mode interactif
#   ./lxc-postgres.sh <CTID> <HOSTNAME> <IP/CIDR> [GATEWAY] [BRIDGE] [VLAN]
#   ex: DB_NAME=acme_db DB_USER=acme PG_VERSION=17 ADMINER=n \
#       ./lxc-postgres.sh 152 ACMEDBPROD 192.168.1.47/24
#
# Variables optionnelles : PG_VERSION (15|16|17|18), DB_NAME, DB_USER, ADMINER (y|n),
#                          ALLOW_CIDR, RAM, DISK, CORES, DNS, FW=1
# =============================================================================
set -euo pipefail
# shellcheck source=lxc-common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lxc-common.sh"

APP_LABEL="PostgreSQL"; NAME_SUFFIX="DB"
DEF_RAM=2048; DEF_DISK=32; DEF_CORES=1

PG_VERSION="${PG_VERSION:-}"; DB_NAME="${DB_NAME:-}"; DB_USER="${DB_USER:-}"
ADMINER="${ADMINER:-}"; ALLOW_CIDR="${ALLOW_CIDR:-}"

v_pgver() { [[ $1 =~ ^(15|16|17|18)$ ]]; }
v_ident() { [[ $1 == "-" || $1 =~ ^[a-z_][a-z0-9_]{0,62}$ ]]; }

lxc_init "$@"

if [ "$INTERACTIVE" -eq 1 ]; then
  ask PG_VERSION "Version PostgreSQL (15/16/17/18)" "${PG_VERSION:-17}" v_pgver "Choisis 15, 16, 17 ou 18."
  ask DB_NAME "Nom de la base ('-' = aucune)" "${DB_NAME:-${CLIENT_LC}_db}" v_ident "Minuscules, chiffres, '_' (commence par une lettre)."
  ask DB_USER "Utilisateur de la base ('-' = aucun)" "${DB_USER:-${CLIENT_LC}}" v_ident "Minuscules, chiffres, '_' (commence par une lettre)."
  ask ADMINER "Installer Adminer ? (y/n)" "${ADMINER:-n}" v_yn "Réponds y ou n."
fi

PG_VERSION=${PG_VERSION:-17}
ADMINER=$(yn_norm "${ADMINER:-n}")
[ "$DB_NAME" = "-" ] && DB_NAME=""
[ "$DB_USER" = "-" ] && DB_USER=""
v_pgver "$PG_VERSION" || die "version PostgreSQL '$PG_VERSION' invalide (15/16/17/18)."
[ -z "$DB_NAME" ] || v_ident "$DB_NAME" || die "nom de base invalide."
[ -z "$DB_USER" ] || v_ident "$DB_USER" || die "nom d'utilisateur invalide."
if [ -n "$DB_USER" ] && [ -z "$DB_NAME" ]; then DB_NAME=$DB_USER; fi

lxc_validate
ALLOW_CIDR=${ALLOW_CIDR:-${IPONLY%.*}.0/24}

SUMMARY_EXTRA=" PostgreSQL  : v${PG_VERSION} | base: ${DB_NAME:-aucune} | user: ${DB_USER:-aucun} | Adminer: ${ADMINER}
 pg_hba      : accès autorisé depuis ${ALLOW_CIDR}"
lxc_confirm

PASS=$(openssl rand -hex 24)       # admin (postgres)
PASS_APP=$(openssl rand -hex 24)   # utilisateur applicatif

lxc_create postgresql var_postgresql_version="$PG_VERSION" var_postgresql_adminer="$ADMINER"
lxc_network

pct exec "$CTID" -- bash -s <<EOF
set -e
q() { su postgres -c "psql -v ON_ERROR_STOP=1 -c \"\$1\""; }
q "ALTER USER postgres PASSWORD '${PASS}';"
q "ALTER SYSTEM SET listen_addresses='*';"
if [ -n "${DB_USER}" ]; then q "CREATE USER ${DB_USER} WITH PASSWORD '${PASS_APP}';"; fi
if [ -n "${DB_NAME}" ]; then q "CREATE DATABASE ${DB_NAME} OWNER ${DB_USER:-postgres};"; fi
HBA=\$(su postgres -c "psql -tAc 'SHOW hba_file'")
grep -qF "${ALLOW_CIDR}" "\$HBA" || echo 'host all all ${ALLOW_CIDR} scram-sha-256' >> "\$HBA"
systemctl restart postgresql
EOF
sleep 2
CHECK="PostgreSQL $(pct exec "$CTID" -- su postgres -c "psql -tAc 'SHOW server_version'" 2>&1 || true)"

lxc_creds_open
{
  echo "port=5432"
  echo "version=${PG_VERSION}"
  echo "admin_user=postgres"
  echo "admin_password=${PASS}"
  if [ -n "$DB_USER" ]; then echo "user=${DB_USER}"; echo "password=${PASS_APP}"; fi
  if [ -n "$DB_NAME" ]; then echo "database=${DB_NAME}"; fi
  if [ -n "$DB_USER" ]; then echo "url=postgresql://${DB_USER}:${PASS_APP}@${IPONLY}:5432/${DB_NAME}"; fi
  if [ "$ADMINER" = "y" ]; then echo "adminer=http://${IPONLY}/adminer"; fi
} >> "$CREDS"
lxc_done 5432
