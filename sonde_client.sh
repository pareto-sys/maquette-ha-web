#!/bin/bash
# Client d'essai TEMPORAIRE dans le reseau des clients (espace de noms + paire veth sur un pont de l'hyperviseur)
# pour mesurer, vu d'un vrai client, la continuite du site de la maquette (http://<VIP>/) pendant les bascules.
# A lancer sur un hyperviseur qui a un pont dans le reseau des clients ; reglages SONDE_* dans maquette.conf.
# Aucune ecriture de configuration ; tout disparait avec « retire ».
# Usage : sonde_client.sh pose | mesure | arret | retire | etat
C=${MAQUETTE_CONF:-$(dirname "$0")/maquette.conf}
[ -r "$C" ] || { echo "configuration absente : $C (copier maquette.conf.exemple en maquette.conf)"; exit 1; }
. "$C"
ICI=$(cd "$(dirname "$0")" && pwd)
N=sondelab; IP=$SONDE_IP; GW=$SONDE_GW; BR=$SONDE_PONT; A=vesonda; B=vesondb; J=${SONDE_JOURNAL:-/root/sonde-lab.log}
ports() { bridge link show | grep "master $BR" | awk '{print $2}' | sort | tr '\n' ' '; }
case "${1:-etat}" in
pose)
  ip netns list | grep -q "^$N" && { echo "ARRET : l'espace $N existe deja"; exit 1; }
  ip link show $A >/dev/null 2>&1 && { echo "ARRET : $A existe deja"; exit 1; }
  m0=$(cat /sys/class/net/$BR/mtu); p0=$(ports); echo "avant : $BR mtu $m0 ; ports : $p0"
  ip netns add $N && ip link add $A mtu $m0 type veth peer name $B mtu $m0 && ip link set $B netns $N || { echo "ECHEC creation"; ip netns del $N 2>/dev/null; exit 1; }
  ip link set $A master $BR up
  ip netns exec $N ip link set lo up; ip netns exec $N ip link set $B up
  echo "apres rattachement : $BR mtu $(cat /sys/class/net/$BR/mtu) (doit rester $m0) ; cote pont $A mtu $(cat /sys/class/net/$A/mtu)"
  [ "$(cat /sys/class/net/$BR/mtu)" = "$m0" ] || { echo "ARRET : le MTU du pont a bouge -> retrait"; ip netns del $N; ip link set $BR mtu $m0; exit 1; }
  sleep 1
  r=$(ip netns exec $N python3 -I "$ICI/arp_libre.py" $B $IP 2>&1); echo "adresse $IP : $r"
  [ "$r" = LIBRE ] || { echo "ARRET : adresse non libre -> retrait"; ip netns del $N; exit 1; }
  ip netns exec $N ip addr add $IP/${SONDE_MASQUE:-24} dev $B && ip netns exec $N ip route add default via $GW
  ip netns exec $N ping -c 2 -W 1 $GW 2>&1 | tail -2 | head -1
  echo "passerelle : $(ip netns exec $N ip neigh show $GW | cut -c1-70)"
  echo "ports apres : $(ports)" ;;
mesure)
  # une requete toutes les 0,5 s environ ; une ligne par requete : heure UTC (ms), code HTTP, duree
  systemctl is-active -q sondelab && { echo "deja en cours"; exit 0; }
  : > $J
  systemd-run --unit=sondelab --collect --description="Sonde client vers la VIP de la maquette" ip netns exec $N bash -c \
   'while :; do t=$(date -u +%H:%M:%S.%3N); r=$(curl -s -m 2 -o /dev/null -w "%{http_code} %{time_total}" http://'$VIP'/ 2>/dev/null); echo "$t $r"; sleep 0.4; done >> '$J
  sleep 3; echo "sonde lancee : $(systemctl is-active sondelab) ; $(tail -2 $J | tr '\n' '|')" ;;
arret)
  systemctl stop sondelab 2>/dev/null; echo "sonde : $(systemctl is-active sondelab) ; $(wc -l < $J) mesures dans $J" ;;
retire)
  systemctl stop sondelab 2>/dev/null
  m0=$(cat /sys/class/net/$BR/mtu)
  ip netns del $N 2>/dev/null; sleep 1
  ip link show $A >/dev/null 2>&1 && ip link del $A
  echo "espace : $(ip netns list | grep -c "^$N") ; $A : $(ip link show $A 2>/dev/null | wc -l) ; $BR mtu $(cat /sys/class/net/$BR/mtu) (avant retrait $m0) ; ports : $(ports)" ;;
etat)
  echo "espace : $(ip netns list | grep -c "^$N") ; sonde : $(systemctl is-active sondelab) ; $BR mtu $(cat /sys/class/net/$BR/mtu) ; ports : $(ports)"
  [ -f $J ] && echo "mesures : $(wc -l < $J) ; dernieres : $(tail -2 $J | tr '\n' '|')" ;;
esac
