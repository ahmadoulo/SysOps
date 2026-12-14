# lxc-deploy

Déploiement rapide de LXC Proxmox (Redis, PostgreSQL, Debian) via les
[community-scripts](https://github.com/community-scripts/ProxmoxVE) : IP fixe,
bridge, mots de passe aléatoires, nom du serveur en majuscules.

## Installation (sur le nœud Proxmox, en root)

```bash
git clone <url-du-depot> /root/lxc && cd /root/lxc/lxc-deploy
cp lxc.conf.example lxc.conf && nano lxc.conf   # passerelle, bridge, préfixe d'IP
chmod +x *.sh
```

## Utilisation

```bash
./lxc-redis.sh      # interactif
./lxc-postgres.sh   # interactif
./lxc-debian.sh     # interactif

# ou avec arguments : <CTID> <HOSTNAME> <IP/CIDR> [GATEWAY] [BRIDGE] [VLAN]
./lxc-redis.sh 153 ACMEREDISPROD 192.168.1.48/24
```

Les identifiants générés sont écrits dans `/root/lxc-credentials/<nom>.txt`
(lecture root uniquement, hors dépôt).
