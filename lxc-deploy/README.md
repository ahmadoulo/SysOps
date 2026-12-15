# lxc-deploy

Déploiement rapide de LXC Proxmox (Redis, PostgreSQL, Debian) via les
[community-scripts](https://github.com/community-scripts/ProxmoxVE) : IP fixe,
bridge, mots de passe aléatoires, nom du serveur en majuscules.

## Installation (sur le nœud Proxmox, en root)

```bash
git clone <url-du-depot> /root/lxc && cd /root/lxc/lxc-deploy
cp lxc.conf.example lxc.conf && nano lxc.conf   # profils réseau (NETWORKS), préfixe de noms
chmod +x *.sh
```

## Utilisation

```bash
./lxc-redis.sh      # interactif
./lxc-postgres.sh   # interactif
./lxc-debian.sh     # interactif (SSH root et Docker en option)

# ou avec arguments : <CTID> <HOSTNAME> <IP/CIDR> [GATEWAY] [BRIDGE] [VLAN]
./lxc-redis.sh 153 ACMEREDISPROD 192.168.1.48/24
```

Les identifiants générés sont écrits dans `/root/lxc-credentials/<nom>.txt`
(lecture root uniquement, hors dépôt).

## Plusieurs réseaux

Définis un profil par subnet dans `lxc.conf` (`NETWORKS=( "nom|bridge|passerelle|réseau/CIDR|vlan" )`). La passerelle peut rester vide : c'est alors le `.254` du subnet.
En mode interactif, le script demande quel réseau utiliser. En mode arguments, bridge et passerelle
sont déduits de l'IP donnée ; une IP hors de tous les profils exige de les préciser.
