#!/bin/bash
# Maquette : arrêt propre puis démarrage ordonné des neuf conteneurs. A lancer sur l'hyperviseur Proxmox qui les porte.
#   1. GlusterFS : les serveurs web montent le volume wpdata sur wp-content/uploads à leur démarrage ;
#   2. Galera : amorcé sur maria1 (dernier arrêté), puis maria2 et maria3, un nœud à la fois ;
#   3. HAProxy + keepalived, puis les deux serveurs web.
# Les disques de la maquette sont sur un disque lent et partagé : la mise en réseau d'un conteneur (ifupdown2) peut y
# prendre plus de deux minutes. Le script attend donc le réseau de chaque nœud avant de lui demander quoi que ce soit.
# Usage : lab_start.sh stop | start | etat        (FORCE=1 pour passer outre la garde, voir maquette.conf)
C=${MAQUETTE_CONF:-$(dirname "$0")/maquette.conf}
[ -r "$C" ] || { echo "configuration absente : $C (copier maquette.conf.exemple en maquette.conf)"; exit 1; }
. "$C"
G="mysql -N -e"
UP=${UP:-/var/www/html/wordpress/wp-content/uploads}
garde() {  # garde-fou facultatif : GARDE (maquette.conf) est une commande qui doit réussir avant tout arrêt ou démarrage
  if [ "${FORCE:-0}" = 1 ] || [ -z "${GARDE:-}" ]; then return 0; fi
  bash -c "$GARDE" >/dev/null 2>&1 || { echo "ARRET : la garde refuse ($GARDE) — FORCE=1 pour passer outre"; exit 1; }
}
pret() {  # pret <ct> : attend que systemd ait fini de démarrer
  for k in $(seq 1 40); do pct exec $1 -- systemctl is-system-running 2>/dev/null | grep -q "running\|degraded" && return 0; sleep 3; done
  return 1
}
reseau() {  # reseau <ct> : attend la fin de networking.service et une adresse sur eth0 (5 min au plus)
  for k in $(seq 1 100); do
    pct exec $1 -- sh -c 'systemctl is-active -q networking && ip -4 -o addr show eth0 | grep -q "inet "' 2>/dev/null && return 0
    sleep 3
  done
  echo "CT$1 : reseau non monte apres 300 s"; return 1
}
wsrep() {  # wsrep <ct> <variable> : valeur d'une variable d'état Galera (vide si mariadb ne répond pas)
  pct exec $1 -- bash -c "$G 'show status like \"$2\"'" 2>/dev/null | awk '{print $2}'
}
joint() {  # joint <ct> <taille attendue> : démarre un nœud Galera et attend qu'il soit synchronisé (8 min au plus)
  t0=$(date +%s); relance=0
  pct start $1; reseau $1
  for i in $(seq 1 96); do
    s=$(wsrep $1 wsrep_local_state_comment); n=$(wsrep $1 wsrep_cluster_size)
    [ "$s" = Synced ] && [ "$n" = "$2" ] && break
    # Filet : mariadb en échec alors que le réseau est monté -> une relance, une seule.
    if [ $relance = 0 ] && pct exec $1 -- systemctl is-failed -q mariadb 2>/dev/null; then
      relance=1; echo "CT$1 : mariadb en echec au demarrage, relance"
      pct exec $1 -- systemctl reset-failed mariadb; pct exec $1 -- timeout 300 systemctl start mariadb
    fi
    sleep 5
  done
  echo "CT$1 : etat=${s:-?} taille=${n:-?} apres $(( $(date +%s) - t0 )) s"
  [ "$s" = Synced ] && [ "$n" = "$2" ]
}
gluster() {  # pair connecté et briques en ligne, vus de CT$F1
  p=$(pct exec $F1 -- sh -c 'gluster peer status 2>/dev/null | grep -c "(Connected)"' 2>/dev/null)
  b=$(pct exec $F1 -- sh -c 'gluster volume status wpdata 2>/dev/null | grep "^Brick" | grep -c " Y "' 2>/dev/null)
}
etat() {
  for c in $F1 $F2; do
    echo "$c $(pct status $c | cut -d' ' -f2) glusterd=$(pct exec $c -- systemctl is-active glusterd 2>&1) pair=$(pct exec $c -- sh -c 'gluster peer status 2>/dev/null | grep -o "(Connected)\|(Disconnected)" | tr -d "()"' 2>&1) briques=$(pct exec $c -- sh -c 'gluster volume status wpdata 2>/dev/null | grep "^Brick" | grep -c " Y "' 2>&1)/2 a-reparer=$(pct exec $c -- sh -c 'gluster volume heal wpdata info 2>/dev/null | awk "/Number of entries/{n+=\$NF} END{print n+0}"' 2>&1)"
  done
  for c in $M1 $M2 $M3; do
    echo "$c $(pct status $c | cut -d' ' -f2) $(pct exec $c -- bash -c "$G 'show status where Variable_name in (\"wsrep_cluster_size\",\"wsrep_local_state_comment\")' 2>&1 | tr '\t' '=' | tr '\n' ' '" 2>&1 | cut -c1-90)"
  done
  for c in $H1 $H2; do
    echo "$c $(pct status $c | cut -d' ' -f2) haproxy=$(pct exec $c -- systemctl is-active haproxy 2>&1) keepalived=$(pct exec $c -- systemctl is-active keepalived 2>&1) vip=$(pct exec $c -- sh -c "ip -4 -o addr show eth0 | grep -c ' $VIP/'" 2>&1)"
  done
  for c in $W1 $W2; do
    echo "$c $(pct status $c | cut -d' ' -f2) nginx=$(pct exec $c -- systemctl is-active nginx 2>&1) wp-local=$(pct exec $c -- curl -s -m 10 -o /dev/null -w '%{http_code}' http://127.0.0.1/ 2>&1) uploads=$(pct exec $c -- findmnt -n -o FSTYPE $UP 2>/dev/null || echo NON-MONTE)"
  done
  for h in $H1 $H2; do
    [ "$(pct status $h)" = "status: running" ] || continue
    pct exec $h -- bash -c "for i in 1 2 3 4; do curl -s -m 10 -o /dev/null -w 'vip-web=%{http_code} ' http://$VIP/; done; echo"; break
  done
}
case "${1:-etat}" in
stop)
  garde
  echo "$(date -u +%T) UTC — arret"
  for c in $W1 $W2 $H1 $H2 $M3 $M2; do pct shutdown $c --timeout 60 || pct stop $c; done
  # maria1 s'arrête le dernier : c'est lui que Galera marque « sûr à amorcer » (safe_to_bootstrap: 1).
  pct exec $M1 -- systemctl stop mariadb
  pct exec $M1 -- grep safe_to /var/lib/mysql/grastate.dat
  pct shutdown $M1 --timeout 60
  # GlusterFS en dernier : les serveurs web ont démonté le volume en s'arrêtant.
  for c in $F2 $F1; do pct shutdown $c --timeout 60 || pct stop $c; done
  for c in $F1 $F2 $M1 $M2 $M3 $H1 $H2 $W1 $W2; do echo -n "$c $(pct status $c | cut -d' ' -f2) | "; done; echo
  echo "$(date -u +%T) UTC — fin de l'arret" ;;
start)
  garde
  # Un second amorçage (galera_new_cluster) pendant que le cluster tourne le couperait en deux : on refuse.
  for c in $M1 $M2 $M3; do
    [ "$(pct status $c)" = "status: stopped" ] || { echo "ARRET : CT$c tourne deja. Faire « etat », ou « stop » puis « start »."; exit 1; }
  done
  echo "$(date -u +%T) UTC — demarrage"
  for c in $F1 $F2; do [ "$(pct status $c)" = "status: running" ] || pct start $c; done
  for c in $F1 $F2; do reseau $c; pret $c; done
  for i in $(seq 1 40); do gluster; [ "$p" = 1 ] && [ "$b" = 2 ] && break; sleep 3; done
  echo "glusterfs pair=$p briques=$b/2 apres $(((i-1)*3)) s"
  # Galera, amorçage sur maria1. Au démarrage du conteneur, mariadb cherche à rejoindre un cluster qui n'existe pas
  # encore : on arrête cette tentative, puis on amorce — seulement si maria1 est bien marqué « sûr à amorcer ».
  pct start $M1; reseau $M1
  pct exec $M1 -- systemctl stop mariadb
  sb=$(pct exec $M1 -- awk '/^safe_to_bootstrap/{print $2}' /var/lib/mysql/grastate.dat)
  echo "maria1 : safe_to_bootstrap=${sb:-?}"
  [ "$sb" = 1 ] || { echo "ARRET : maria1 n'est pas marque sur a amorcer (arret non ordonne ?). Comparer les seqno des trois noeuds (galera_recovery) avant tout amorcage force — voir le README."; exit 2; }
  # La variable _WSREP_NEW_CLUSTER est retirée quoi qu'il arrive : restée en place, elle ferait amorcer un second
  # cluster au prochain redémarrage de mariadb sur maria1.
  pct exec $M1 -- bash -c 'timeout 300 galera_new_cluster; r=$?; systemctl unset-environment _WSREP_NEW_CLUSTER; echo "amorcage rc=$r mariadb=$(systemctl is-active mariadb)"'
  joint $M2 2
  joint $M3 3
  echo "galera taille=$(wsrep $M1 wsrep_cluster_size)"
  for c in $H1 $H2 $W1 $W2; do pct start $c; done
  for c in $H1 $H2 $W1 $W2; do reseau $c; done
  for i in $(seq 1 60); do pct exec $W1 -- systemctl is-active nginx 2>/dev/null | grep -qx active && pct exec $H1 -- systemctl is-active haproxy 2>/dev/null | grep -qx active && break; sleep 5; done
  # Volume partagé : filet si le montage du démarrage (fstab) n'a pas pris.
  for c in $W1 $W2; do
    pret $c
    pct exec $c -- findmnt -n $UP >/dev/null 2>&1 || { echo "$c : uploads non monte au demarrage, nouvelle tentative"; pct exec $c -- mount $UP 2>&1 | cut -c1-160; }
  done
  # WordPress est à la racine du site (pas sous /wordpress/) ; il ne répond qu'une fois Galera vu « UP » par HAProxy.
  ok=non
  for i in $(seq 1 30); do [ "$(pct exec $H1 -- curl -s -m 10 -o /dev/null -w '%{http_code}' http://$VIP/ 2>/dev/null)" = 200 ] && { ok=oui; break; }; sleep 5; done
  echo "site par la VIP : reponse 200 = $ok (attente $(((i-1)*5)) s)"
  echo "$(date -u +%T) UTC — fin du demarrage"
  etat ;;
etat) etat ;;
*) echo "Usage : $0 stop | start | etat" ;;
esac
