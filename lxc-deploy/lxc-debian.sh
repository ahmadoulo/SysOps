#!/usr/bin/env bash
# =============================================================================
# lxc-debian.sh — LXC Debian (community-script) : IP fixe, mot de passe root,
# SSH root optionnel (avec clé publique optionnelle), Docker optionnel,
# nom en majuscules.
# Ressources par défaut : 4 cœurs, 8192 MiB, 96 Go.
#
#   ./lxc-debian.sh                                  → mode interactif
#   ./lxc-debian.sh <CTID> <HOSTNAME> <IP/CIDR> [GATEWAY] [BRIDGE] [VLAN]
#   ex: SSH_ROOT=y PUBKEY="ssh-ed25519 AAAA... mykey" \
#       ./lxc-debian.sh 160 ACMEAPPPROD 192.168.1.60/24
#   ex: DOCKER=y ./lxc-debian.sh 161 ACMEDOCKPROD 192.168.1.61/24
#
# Variables optionnelles : SSH_ROOT (y|n), PUBKEY, DOCKER (y|n), RAM, DISK, CORES, DNS, FW=1
# =============================================================================
set -euo pipefail
# shellcheck source=lxc-common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lxc-common.sh"

APP_LABEL="Debian"; NAME_SUFFIX="APP"
DEF_RAM=8192; DEF_DISK=96; DEF_CORES=4

SSH_ROOT="${SSH_ROOT:-}"; PUBKEY="${PUBKEY:-}"; DOCKER="${DOCKER:-}"

v_pubkey() { [[ -z $1 || $1 =~ ^(ssh-(ed25519|rsa)|ecdsa-sha2-nistp[0-9]+)\ [A-Za-z0-9+/=]+(\ .*)?$ ]]; }

lxc_init "$@"

if [ "$INTERACTIVE" -eq 1 ]; then
  ask SSH_ROOT "Activer l'accès SSH root ? (y/n)" "${SSH_ROOT:-n}" v_yn "Réponds y ou n."
  if [ "$(yn_norm "$SSH_ROOT")" = "y" ]; then
    ask PUBKEY "Clé publique SSH à autoriser (vide = aucune)" "$PUBKEY" v_pubkey "Format de clé publique invalide."
  fi
  ask DOCKER "Installer Docker ? (y/n)" "${DOCKER:-n}" v_yn "Réponds y ou n."
fi

SSH_ROOT=$(yn_norm "${SSH_ROOT:-n}")
DOCKER=$(yn_norm "${DOCKER:-n}")
v_pubkey "$PUBKEY" || die "clé publique invalide."

lxc_validate

if [ "$SSH_ROOT" = "y" ]; then
  if [ -n "$PUBKEY" ]; then SSH_MODE="prohibit-password"; else SSH_MODE="yes"; fi
  SUMMARY_EXTRA=" SSH root     : activé (PermitRootLogin ${SSH_MODE})${PUBKEY:+, clé publique ajoutée}"
else
  SUMMARY_EXTRA=" SSH root     : non configuré"
fi
if [ "$DOCKER" = "y" ]; then
  SUMMARY_EXTRA="${SUMMARY_EXTRA}
 Docker       : installé (get.docker.com) + options LXC nesting=1,keyctl=1"
else
  SUMMARY_EXTRA="${SUMMARY_EXTRA}
 Docker       : non"
fi
lxc_confirm

PASS=$(openssl rand -hex 24)

lxc_create debian

# Docker dans un LXC non privilégié exige nesting + keyctl (appliqués au redémarrage
# effectué par lxc_network)
if [ "$DOCKER" = "y" ]; then
  pct set "$CTID" -features nesting=1,keyctl=1
fi
lxc_network

pct exec "$CTID" -- bash -c "echo 'root:${PASS}' | chpasswd"

if [ "$SSH_ROOT" = "y" ]; then
  pct exec "$CTID" -- bash -s <<EOF
set -e
command -v sshd >/dev/null || { apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq openssh-server; }
mkdir -p /etc/ssh/sshd_config.d
printf 'PermitRootLogin ${SSH_MODE}\nPubkeyAuthentication yes\n' > /etc/ssh/sshd_config.d/00-lxc.conf
if [ -n "${PUBKEY}" ]; then
  install -d -m 700 /root/.ssh
  grep -qF '${PUBKEY}' /root/.ssh/authorized_keys 2>/dev/null || echo '${PUBKEY}' >> /root/.ssh/authorized_keys
  chmod 600 /root/.ssh/authorized_keys
fi
sshd -t
systemctl enable --now ssh
systemctl restart ssh
EOF
  CHECK="SSH : $(pct exec "$CTID" -- systemctl is-active ssh 2>&1 || true)"
else
  CHECK="Debian $(pct exec "$CTID" -- cat /etc/debian_version 2>&1 || true)"
fi

if [ "$DOCKER" = "y" ]; then
  echo ">>> Installation de Docker..."
  pct exec "$CTID" -- bash -c '
    set -e
    command -v curl >/dev/null || { apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl ca-certificates; }
    curl -fsSL https://get.docker.com | sh
    systemctl enable --now docker
  ' || die "l'installation de Docker a échoué (voir la sortie ci-dessus)."
  DOCKER_V=$(pct exec "$CTID" -- docker --version 2>&1 || true)
  CHECK="${CHECK} | ${DOCKER_V}"
fi

lxc_creds_open
{
  echo "user=root"
  echo "password=${PASS}"
  if [ "$SSH_ROOT" = "y" ]; then echo "ssh=ssh root@${IPONLY}  (PermitRootLogin ${SSH_MODE})"; fi
  if [ "$DOCKER" = "y" ]; then echo "docker=${DOCKER_V:-installé}"; fi
} >> "$CREDS"
lxc_done
