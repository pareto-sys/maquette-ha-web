#!/bin/bash
# Pare-feu Proxmox de la maquette : flux de service entre les neuf conteneurs (même segment : ils ne passent par aucun routeur).
# web x2, HAProxy x2, Galera x3, GlusterFS x2. A lancer sur UN seul nœud : /etc/pve/firewall est partagé par le cluster.
# Usage : lab_fw.sh [controle|pose]
#   controle (défaut) : liste les règles manquantes, n'écrit rien ;
#   pose              : ajoute les règles manquantes (copie du .fw avant, jamais de doublon).
# Une règle est tenue pour présente si elle figure déjà dans le .fw, quel que soit son commentaire.
# Le .fw de chaque conteneur doit exister (pare-feu activé, policy_in: DROP) : le script n'en crée pas.
# GlusterFS 11 : chaque brique prend un port au hasard entre base-port et max-port (49152-60999 par défaut). La plage est
# donc réduite à 49152-49160 dans /etc/glusterfs/glusterd.vol des deux nœuds, pour pouvoir ouvrir une plage précise.
set -eu
C=${MAQUETTE_CONF:-$(dirname "$0")/maquette.conf}
[ -r "$C" ] || { echo "configuration absente : $C (copier maquette.conf.exemple en maquette.conf)"; exit 1; }
. "$C"
MODE=${1:-controle}
FW=${FW_DIR:-/etc/pve/firewall}
S=${FW_COPIE:-/root/fw-avant-lab-$(date +%Y%m%d)}
manque=0
ajoute() {  # ajoute <vmid> <règle>
  f=$FW/$1.fw
  sed 's/ *#.*//' $f | grep -qxF "${2%% #*}" && return 0
  manque=$((manque + 1))
  if [ "$MODE" = pose ]; then
    mkdir -p $S; [ -f $S/$1.fw ] || cp -p $f $S/$1.fw
    printf '%s\n' "$2" >> $f; echo "CT$1 : ajoutee  : $2"
  else
    echo "CT$1 : MANQUE   : $2"
  fi
}
G=$(echo $IP_M | tr ' ' ',')   # les trois noeuds Galera
H=$(echo $IP_H | tr ' ' ',')   # les deux HAProxy (la VIP n'est jamais une source)
W=$(echo $IP_W | tr ' ' ',')   # les deux serveurs web
F=$(echo $IP_F | tr ' ' ',')   # les deux noeuds GlusterFS
for c in $M1 $M2 $M3; do
  ajoute $c "IN ACCEPT -source $G -p tcp -dport 4567,4568,4444 # Galera : replication, IST, SST entre les trois noeuds"
  ajoute $c "IN ACCEPT -source $H -p tcp -dport 3306 # HAProxy vers MariaDB"
done
for c in $H1 $H2; do
  ajoute $c "IN ACCEPT -source $CLIENTS -p tcp -dport 80 # clients vers la VIP web"
  ajoute $c "IN ACCEPT -source $W -p tcp -dport 3306 # WordPress vers la VIP base $VIP"
  ajoute $c "IN ACCEPT -source $H -p vrrp # keepalived entre les deux HAProxy"
done
for c in $W1 $W2; do
  ajoute $c "IN ACCEPT -source $H -p tcp -dport 80 # HAProxy vers le web"
done
for c in $F1 $F2; do
  ajoute $c "IN ACCEPT -source $F -p tcp -dport 24007,49152:49160 # GlusterFS : gestion (24007) et briques entre les deux noeuds"
  ajoute $c "IN ACCEPT -source $W -p tcp -dport 24007,49152:49160 # serveurs web : montage du volume wpdata"
done
echo "mode $MODE : $manque regle(s) manquante(s) sur 18"
command -v pve-firewall >/dev/null || exit 0
pve-firewall compile >/dev/null 2>/tmp/fwc.err; echo "compile rc=$? $(grep -ci 'error\|warn' /tmp/fwc.err) alerte(s)"; grep -i 'error\|warn' /tmp/fwc.err | head -5; rm -f /tmp/fwc.err
