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
NET_PREFIX="${NET_PREFIX:-192.168.1.}"   # ancien réglage mono-réseau (repli)
NAME_PREFIX="${NAME_PREFIX:-}"           # préfixe de tes noms de serveurs (optionnel)

# Profils réseau (un par subnet) : "nom|bridge|passerelle|réseau/CIDR|vlan"
# À définir dans lxc.conf. Sans NETWORKS, un profil unique est construit
# à partir de DEFAULT_BRIDGE / DEFAULT_GW / NET_PREFIX.
if ! declare -p NETWORKS &>/dev/null || [ "${#NETWORKS[@]}" -eq 0 ]; then
  NETWORKS=("défaut|${DEFAULT_BRIDGE}|${DEFAULT_GW}|${NET_PREFIX}0/24|")
fi

BASE_URL="https://raw.githubusercontent.com/community-scripts/ProxmoxVE/main/ct"
CREDS_DIR="/root/lxc-credentials"
DNS="${DNS:-1.1.1.1}"
FW="${FW:-0}"

# Variables remplies par lxc_init
CTID=""; HOST=""; IP=""; GW=""; BR=""; VLAN=""
CLIENT=""; CLIENT_UC=""; CLIENT_LC=""
NET_NAME=""; NET_CIDR=""; PROFILE=""
RAM="${RAM:-}"; DISK="${DISK:-}"; CORES="${CORES:-}"
INTERACTIVE=0
SUMMARY_EXTRA=""

die() { echo "ERREUR : $*" >&2; exit 1; }
warn() { echo "ATTENTION : $*" >&2; }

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

# ---------- Calcul réseau -----------------------------------------------------
ip2int() { local a b c d; IFS=. read -r a b c d <<<"$1"; echo $(( (10#$a << 24) + (10#$b << 16) + (10#$c << 8) + 10#$d )); }
int2ip() { local n=$1; echo "$(( (n >> 24) & 255 )).$(( (n >> 16) & 255 )).$(( (n >> 8) & 255 )).$(( n & 255 ))"; }
# ip_in_cidr <ip[/masque]> <réseau/CIDR> : l'IP appartient-elle à ce réseau ?
ip_in_cidr() {
  local ip=${1%/*} net=${2%/*} m=${2#*/} mask
  mask=$(( (0xFFFFFFFF << (32 - m)) & 0xFFFFFFFF ))
  (( ($(ip2int "$ip") & mask) == ($(ip2int "$net") & mask) ))
}
# default_gw <réseau/CIDR ou IP/CIDR> : passerelle par défaut = adresse du réseau + 254
# (pour un /24 : x.x.x.254 ; pour un masque plus petit, dernière adresse utilisable)
default_gw() {
  local net=${1%/*} m=${1#*/} mask base last cand
  mask=$(( (0xFFFFFFFF << (32 - m)) & 0xFFFFFFFF ))
  base=$(( $(ip2int "$net") & mask )); last=$(( base | (~mask & 0xFFFFFFFF) ))
  cand=$(( base + 254 )); if (( cand >= last )); then cand=$(( last - 1 )); fi
  int2ip "$cand"
}
# net_field <0-4> "<profil>" : 0 nom, 1 bridge, 2 passerelle, 3 réseau/CIDR, 4 vlan
net_field() { local f; IFS='|' read -ra f <<<"$2"; echo "${f[$1]:-}"; }
# net_gw "<profil>" : passerelle du profil (champ vide = .254 du subnet)
net_gw() { local g; g=$(net_field 2 "$1"); if [ -n "$g" ]; then echo "$g"; else default_gw "$(net_field 3 "$1")"; fi; }
# profile_for_ip <ip> : affiche le profil dont le réseau contient l'IP
profile_for_ip() {
  local p
  for p in "${NETWORKS[@]}"; do
    if ip_in_cidr "$1" "$(net_field 3 "$p")"; then echo "$p"; return 0; fi
  done
  return 1
}

# Prochaine IP libre du réseau <réseau/CIDR> (plus haute IP utilisée + 1, hors passerelle)
suggest_ip() {
  local cidr=$1 gw=${2:-} net m mask base last max=0 u ip
  net=${cidr%/*}; m=${cidr#*/}
  mask=$(( (0xFFFFFFFF << (32 - m)) & 0xFFFFFFFF ))
  base=$(( $(ip2int "$net") & mask )); last=$(( base | (~mask & 0xFFFFFFFF) ))
  while read -r ip; do
    valid_ip4 "$ip" || continue
    u=$(ip2int "$ip")
    if (( u > base && u < last && u > max )); then max=$u; fi
  done < <(grep -rhoE 'ip=[0-9]{1,3}(\.[0-9]{1,3}){3}/' /etc/pve/lxc /etc/pve/qemu-server 2>/dev/null \
           | sed -E 's/^ip=//; s#/$##' || true)
  if (( max > 0 && max + 1 < last )); then
    if [ -z "$gw" ] || (( max + 1 != $(ip2int "$gw") )); then
      echo "$(int2ip $((max + 1)))/${m}"
    fi
  fi
}

v_client() { [[ $1 =~ ^[A-Za-z0-9]{1,12}$ ]]; }
v_host()   { [[ $1 =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]; }
v_ctid()   { [[ $1 =~ ^[0-9]{3,9}$ ]] && ! ct_exists "$1"; }
v_ip()     { valid_cidr "$1" && ! ip_used "$1"; }
v_ip_net() { v_ip "$1" && ip_in_cidr "$1" "$NET_CIDR"; }
v_gw()     { valid_ip4 "$1"; }
v_bridge() { bridge_ok "$1"; }
v_vlan()   { [[ -z $1 ]] || { [[ $1 =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= 4094 )); }; }
v_num()    { [[ $1 =~ ^[0-9]+$ ]] && (( $1 >= 1 )); }
v_netchoice() { [[ $1 =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= ${#NETWORKS[@]} )); }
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

lxc_preflight() {
  [ "$(id -u)" -eq 0 ] || die "à lancer en root sur le nœud Proxmox."
  command -v pct >/dev/null || die "commande 'pct' introuvable (pas un nœud Proxmox ?)."
  command -v openssl >/dev/null || die "openssl introuvable."
}

# Choix du réseau (interactif) : remplit PROFILE, NET_NAME, NET_CIDR
choose_network() {
  local i=1 p choice
  if [ "${#NETWORKS[@]}" -eq 1 ]; then
    PROFILE=${NETWORKS[0]}
  else
    echo "Réseaux disponibles :"
    for p in "${NETWORKS[@]}"; do
      printf '  %d) %-14s %-18s gw %-15s bridge %s%s\n' "$i" "$(net_field 0 "$p")" "$(net_field 3 "$p")" \
        "$(net_gw "$p")" "$(net_field 1 "$p")" "$([ -n "$(net_field 4 "$p")" ] && echo " vlan $(net_field 4 "$p")")"
      i=$((i + 1))
    done
    ask choice "Réseau (numéro)" "1" v_netchoice "Numéro entre 1 et ${#NETWORKS[@]}."
    PROFILE=${NETWORKS[$((choice - 1))]}
  fi
  NET_NAME=$(net_field 0 "$PROFILE"); NET_CIDR=$(net_field 3 "$PROFILE")
}

# ---------- Saisie commune ----------------------------------------------------
# Utilise : NAME_SUFFIX (ex: REDIS), DEF_RAM, DEF_DISK, DEF_CORES
#   sans argument            → mode interactif
#   <CTID> <HOSTNAME> <IP/CIDR> [GW] [BRIDGE] [VLAN] → mode arguments (GW vide = .254 du subnet)
#     (GW, bridge et VLAN sont déduits du réseau de l'IP si elle correspond
#      à un profil NETWORKS ; sinon ils sont obligatoires)
lxc_init() {
  lxc_preflight
  if [ $# -ge 3 ]; then
    CTID=$1; HOST=$2; IP=$3; GW=${4:-}; BR=${5:-}; VLAN=${6:-}
    PROFILE=""
    if valid_cidr "$IP"; then PROFILE=$(profile_for_ip "$IP" || true); fi
    if [ -n "$PROFILE" ]; then
      [ -n "$GW" ]   || GW=$(net_gw "$PROFILE")
      [ -n "$BR" ]   || BR=$(net_field 1 "$PROFILE")
      [ -n "$VLAN" ] || VLAN=$(net_field 4 "$PROFILE")
      NET_NAME=$(net_field 0 "$PROFILE"); NET_CIDR=$(net_field 3 "$PROFILE")
    elif [ -z "$BR" ]; then
      die "l'IP ${IP} ne correspond à aucun réseau de lxc.conf (NETWORKS). Précise le bridge : ${0##*/} <CTID> <HOSTNAME> <IP/CIDR> \"\" <BRIDGE> [VLAN]  (passerelle vide = .254 du subnet)"
    fi
    if [ -z "$GW" ] && valid_cidr "$IP"; then GW=$(default_gw "$IP"); fi
  elif [ $# -eq 0 ] && [ -t 0 ]; then
    INTERACTIVE=1
    echo "=== Déploiement LXC : ${APP_LABEL} ==="
    ask CLIENT "Code client (ex: ACME)" "" v_client "Lettres/chiffres uniquement (12 max)."
    CLIENT_UC=${CLIENT^^}; CLIENT_LC=${CLIENT,,}
    ask HOST "Nom du serveur" "${NAME_PREFIX}${CLIENT_UC}${NAME_SUFFIX}PROD" v_host \
        "Lettres, chiffres et tirets uniquement (pas de '_')."
    ask CTID "CTID" "$(pvesh get /cluster/nextid 2>/dev/null || true)" v_ctid "CTID invalide ou déjà utilisé."
    choose_network
    ask IP "IP/CIDR dans ${NET_CIDR}" "$(suggest_ip "$NET_CIDR" "$(net_gw "$PROFILE")")" v_ip_net \
        "IP invalide, déjà assignée à un guest Proxmox, ou hors du réseau ${NET_CIDR}."
    ask GW "Passerelle" "$(net_gw "$PROFILE")" v_gw "Adresse IPv4 invalide."
    ask BR "Bridge" "$(net_field 1 "$PROFILE")" v_bridge "Bridge introuvable dans /etc/network/interfaces."
    ask VLAN "VLAN (vide = aucun)" "$(net_field 4 "$PROFILE")" v_vlan "VLAN entre 1 et 4094."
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
  ip_in_cidr "$GW" "$IP" || die "la passerelle $GW n'est pas dans le même réseau que $IP : vérifie l'IP et la passerelle."
  v_bridge "$BR"      || die "bridge '$BR' introuvable dans /etc/network/interfaces."
  v_vlan "$VLAN"      || die "VLAN '$VLAN' invalide."
  v_num "$RAM" && v_num "$DISK" && v_num "$CORES" || die "RAM/DISK/CORES doivent être des entiers."

  # Cohérence avec le profil réseau connu pour cette IP (avertissement seulement)
  PROFILE=$(profile_for_ip "$IP" || true)
  if [ -n "$PROFILE" ]; then
    NET_NAME=$(net_field 0 "$PROFILE"); NET_CIDR=$(net_field 3 "$PROFILE")
    [ "$BR" = "$(net_field 1 "$PROFILE")" ] || warn "bridge '$BR' différent de celui du réseau ${NET_NAME} ($(net_field 1 "$PROFILE"))."
    [ "$GW" = "$(net_gw "$PROFILE")" ] || warn "passerelle '$GW' différente de celle du réseau ${NET_NAME} ($(net_gw "$PROFILE"))."
  else
    warn "${IP%/*} n'appartient à aucun réseau défini dans lxc.conf (NETWORKS)."
  fi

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
  echo " Réseau      : ${NET_NAME:+[$NET_NAME] }$IP gw $GW | $BR${VLAN:+ vlan $VLAN} | DNS $DNS"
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
    echo "network=${NET_NAME:-?}"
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
