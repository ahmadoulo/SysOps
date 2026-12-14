#!/usr/bin/env bash
# =============================================================================
# lxc-common.sh — fonctions communes aux scripts lxc-redis.sh, lxc-postgres.sh
# et lxc-debian.sh. À placer dans le MÊME dossier que ces scripts.
# Ne se lance pas directement : il est chargé par les autres scripts.
# =============================================================================
set -euo pipefail

# ---------- Réglages propres à ton infra ---------------------------------------
# Les valeurs réelles vont dans lxc.conf (même dossier, NON versionné — voir
# lxc.conf.example). Sans lxc.conf, ces défauts génériques s'appliquent.
LXC_CONF="${LXC_CONF:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lxc.conf}"
# shellcheck disable=SC1090
[ -f "$LXC_CONF" ] && source "$LXC_CONF"
DEFAULT_GW="${DEFAULT_GW:-192.168.1.1}"
DEFAULT_BRIDGE="${DEFAULT_BRIDGE:-vmbr0}"
NET_PREFIX="${NET_PREFIX:-192.168.1.}"   # sert à suggérer la prochaine IP libre
NAME_PREFIX="${NAME_PREFIX:-}"           # préfixe de tes noms de serveurs (optionnel)
BASE_URL="https://raw.githubusercontent.com/community-scripts/ProxmoxVE/main/ct"
CREDS_DIR="/root/lxc-credentials"
DNS="${DNS:-1.1.1.1}"
FW="${FW:-0}"

# Variables remplies par lxc_init
CTID=""; HOST=""; IP=""; GW=""; BR=""; VLAN=""
CLIENT=""; CLIENT_UC=""; CLIENT_LC=""
RAM="${RAM:-}"; DISK="${DISK:-}"; CORES="${CORES:-}"
INTERACTIVE=0
SUMMARY_EXTRA=""

die() { echo "ERREUR : $*" >&2; exit 1; }

# ---------- Validateurs -------------------------------------------------------
valid_ip4() {
  local ip=$1 o _o
  [[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  IFS=. read -ra _o <<<"$ip"
  for o in "${_o[@]}"; do (( 10#$o <= 255 )) || return 1; done
  return 0
}
valid_cidr() {
  [[ $1 == */* ]] || return 1
  valid_ip4 "${1%/*}" || return 1
  [[ ${1#*/} =~ ^[0-9]+$ ]] && (( ${1#*/} >= 8 && ${1#*/} <= 30 ))
}
ip_used()   { grep -rqE "ip=${1%/*}/" /etc/pve/lxc/ /etc/pve/qemu-server/ 2>/dev/null; }
ct_exists() { pct status "$1" &>/dev/null || [ -e "/etc/pve/qemu-server/$1.conf" ]; }
bridge_ok() { grep -qE "^iface $1\b" /etc/network/interfaces 2>/dev/null; }

v_client() { [[ $1 =~ ^[A-Za-z0-9]{1,12}$ ]]; }
v_host()   { [[ $1 =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]; }
v_ctid()   { [[ $1 =~ ^[0-9]{3,9}$ ]] && ! ct_exists "$1"; }
v_ip()     { valid_cidr "$1" && ! ip_used "$1"; }
v_gw()     { valid_ip4 "$1"; }
v_bridge() { bridge_ok "$1"; }
v_vlan()   { [[ -z $1 ]] || { [[ $1 =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= 4094 )); }; }
v_num()    { [[ $1 =~ ^[0-9]+$ ]] && (( $1 >= 1 )); }
v_yn()     { [[ ${1,,} =~ ^(y|yes|n|no|o|oui)$ ]]; }
v_any()    { return 0; }

# yn_norm "<valeur>" → y ou n
yn_norm() { case "${1,,}" in y|yes|o|oui) echo y ;; *) echo n ;; esac; }

# ask VAR "Question" "défaut" validateur "message d'erreur"
ask() {
  local var=$1 q=$2 def=${3:-} val=$4 err=${5:-Valeur invalide} reply
  while true; do
    read -r -p "${q}${def:+ [${def}]} : " reply
    reply=${reply:-$def}
    if "$val" "$reply"; then printf -v "$var" '%s' "$reply"; return 0; fi
    echo "  -> $err"
  done
}

# Prochaine IP libre : plus haut dernier octet utilisé sur NET_PREFIX, + 1
suggest_ip() {
  local max=0 o
  while read -r o; do
    [[ $o =~ ^[0-9]+$ ]] || continue
    if (( o > max )); then max=$o; fi
  done < <(grep -rhoE "ip=${NET_PREFIX//./\\.}[0-9]+/" /etc/pve/lxc /etc/pve/qemu-server 2>/dev/null \
           | sed -E 's/.*\.([0-9]+)\//\1/' || true)
  if (( max > 0 && max < 253 )); then echo "${NET_PREFIX}$((max + 1))/24"; fi
}

lxc_preflight() {
  [ "$(id -u)" -eq 0 ] || die "à lancer en root sur le nœud Proxmox."
  command -v pct >/dev/null || die "commande 'pct' introuvable (pas un nœud Proxmox ?)."
  command -v openssl >/dev/null || die "openssl introuvable."
}

# ---------- Saisie commune ----------------------------------------------------
# Utilise : NAME_SUFFIX (ex: REDIS), DEF_RAM, DEF_DISK, DEF_CORES
#   sans argument            → mode interactif
#   <CTID> <HOSTNAME> <IP/CIDR> [GW] [BRIDGE] [VLAN] → mode arguments
lxc_init() {
  lxc_preflight
  if [ $# -ge 3 ]; then
    CTID=$1; HOST=$2; IP=$3; GW=${4:-$DEFAULT_GW}; BR=${5:-$DEFAULT_BRIDGE}; VLAN=${6:-}
  elif [ $# -eq 0 ] && [ -t 0 ]; then
    INTERACTIVE=1
    echo "=== Déploiement LXC : ${APP_LABEL} ==="
    ask CLIENT "Code client (ex: ACME)" "" v_client "Lettres/chiffres uniquement (12 max)."
    CLIENT_UC=${CLIENT^^}; CLIENT_LC=${CLIENT,,}
    ask HOST "Nom du serveur" "${NAME_PREFIX}${CLIENT_UC}${NAME_SUFFIX}PROD" v_host \
        "Lettres, chiffres et tirets uniquement (pas de '_')."
    ask CTID "CTID" "$(pvesh get /cluster/nextid 2>/dev/null || true)" v_ctid "CTID invalide ou déjà utilisé."
    ask IP "IP/CIDR (ex: 192.168.1.47/24)" "$(suggest_ip)" v_ip "IP invalide, ou déjà assignée à un guest Proxmox."
    ask GW "Passerelle" "$DEFAULT_GW" v_gw "Adresse IPv4 invalide."
    ask BR "Bridge" "$DEFAULT_BRIDGE" v_bridge "Bridge introuvable dans /etc/network/interfaces."
    ask VLAN "VLAN (vide = aucun)" "" v_vlan "VLAN entre 1 et 4094."
    ask RAM "RAM (MiB)" "${RAM:-$DEF_RAM}" v_num "Nombre entier requis."
    ask DISK "Disque (Go)" "${DISK:-$DEF_DISK}" v_num "Nombre entier requis."
    ask CORES "Cœurs CPU" "${CORES:-$DEF_CORES}" v_num "Nombre entier requis."
  else
    die "usage : ${0##*/}   (interactif)   ou   ${0##*/} <CTID> <HOSTNAME> <IP/CIDR> [GATEWAY] [BRIDGE] [VLAN]"
  fi
  RAM=${RAM:-$DEF_RAM}; DISK=${DISK:-$DEF_DISK}; CORES=${CORES:-$DEF_CORES}
}

# Validation finale (identique pour les deux modes)
lxc_validate() {
  v_host "$HOST"      || die "hostname '$HOST' invalide (lettres, chiffres, tirets)."
  v_ctid "$CTID"      || die "CTID '$CTID' invalide ou déjà utilisé."
  valid_cidr "$IP"    || die "IP '$IP' invalide (format CIDR attendu, ex: 192.168.1.46/24)."
  if ip_used "$IP"; then die "${IP%/*} est déjà assignée à un guest Proxmox."; fi
  v_gw "$GW"          || die "passerelle '$GW' invalide."
  v_bridge "$BR"      || die "bridge '$BR' introuvable dans /etc/network/interfaces."
  v_vlan "$VLAN"      || die "VLAN '$VLAN' invalide."
  v_num "$RAM" && v_num "$DISK" && v_num "$CORES" || die "RAM/DISK/CORES doivent être des entiers."
  IPONLY=${IP%/*}
  HOST_LC=${HOST,,}                       # le community-script force les minuscules
  CREDS="${CREDS_DIR}/${HOST}.txt"
}

# Récapitulatif + confirmation (en mode interactif)
lxc_confirm() {
  echo
  echo "---------------- Récapitulatif ----------------"
  echo " Application : ${APP_LABEL}"
  echo " Nom         : $HOST (CTID $CTID)"
  echo " Réseau      : $IP gw $GW | $BR${VLAN:+ vlan $VLAN} | DNS $DNS"
  echo " Ressources  : ${CORES} cœur(s), ${RAM} MiB, ${DISK} Go"
  [ -n "$SUMMARY_EXTRA" ] && printf '%s\n' "$SUMMARY_EXTRA"
  echo "-----------------------------------------------"
  if [ "$INTERACTIVE" -eq 1 ]; then
    local go; read -r -p "Lancer le déploiement ? (y/N) : " go
    [[ ${go,,} =~ ^(y|yes|o|oui)$ ]] || { echo "Annulé."; exit 0; }
  fi
}

# ---------- Création via community-script ------------------------------------
# lxc_create <script> [VAR=valeur ...]   (variables var_* supplémentaires)
lxc_create() {
  local script=$1; shift
  env var_ctid="$CTID" var_hostname="$HOST_LC" var_ram="$RAM" var_disk="$DISK" \
      var_cpu="$CORES" var_os=debian var_unprivileged=1 \
      var_brg="$BR" var_net="$IP" var_gateway="$GW" var_ns="$DNS" \
      "$@" \
      bash -c "$(curl -fsSL "${BASE_URL}/${script}.sh")"
  pct status "$CTID" &>/dev/null || die "le LXC $CTID n'a pas été créé."
}

# Réseau fixe + nom (majuscules) + attente de l'IP
lxc_network() {
  local net="name=eth0,bridge=${BR},ip=${IP},gw=${GW},firewall=${FW}" ready=0
  [ -n "$VLAN" ] && net="${net},tag=${VLAN}"
  pct set "$CTID" -net0 "$net" -nameserver "$DNS" -hostname "$HOST"
  pct status "$CTID" | grep -q running || pct start "$CTID"
  pct reboot "$CTID"
  echo ">>> Attente du réseau du conteneur..."
  for _ in $(seq 1 30); do
    if pct exec "$CTID" -- ip -4 addr show eth0 2>/dev/null | grep -q "inet ${IPONLY}/"; then
      ready=1; break
    fi
    sleep 2
  done
  [ "$ready" -eq 1 ] || die "${IPONLY} n'est pas apparue sur eth0 du CT $CTID."
}

# Fichier d'identifiants : lxc_creds_open puis les scripts ajoutent leurs lignes avec >> "$CREDS"
lxc_creds_open() {
  mkdir -p "$CREDS_DIR" && chmod 700 "$CREDS_DIR"
  umask 077
  {
    echo "app=${APP_LABEL}"
    echo "ctid=${CTID}"
    echo "hostname=${HOST}"
    echo "ip=${IPONLY}"
    echo "bridge=${BR}${VLAN:+ (vlan ${VLAN})}"
  } > "$CREDS"
}

lxc_done() {
  chmod 600 "$CREDS"
  echo
  echo "=============================================================="
  echo " OK : ${APP_LABEL} prêt — ${HOST} (CT ${CTID}) ${IPONLY}${1:+:$1}"
  [ -n "${CHECK:-}" ] && echo " Vérification : ${CHECK}"
  echo " Identifiants : ${CREDS}"
  echo "=============================================================="
}
