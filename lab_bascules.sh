#!/bin/bash
# Maquette : répétition des bascules. A lancer sur l'hyperviseur, la maquette étant démarrée (lab_start.sh start).
# Chaque essai : contrôle de l'état de départ, panne provoquée, constat, remise en service, constat.
# Rien n'est lancé si l'état de départ n'est pas sain ; le script s'arrête au premier essai qui ne revient pas à la normale.
# GlusterFS : l'état sain exige aussi que chaque serveur web soit relié aux DEUX briques (gluster volume status wpdata clients).
# Un client peut mettre jusqu'à 2 min à retrouver une brique revenue (délai de connexion TCP vers une adresse qui ne répondait
# plus) ; arrêter l'autre nœud avant coupe le volume sur ce client.
# Usage : lab_bascules.sh [sain|vip|web|galera|gluster|tout]   (FORCE=1 pour passer outre la garde, voir maquette.conf)
#   sain : contrôle de l'état de départ seulement, ne touche à rien.
C=${MAQUETTE_CONF:-$(dirname "$0")/maquette.conf}
[ -r "$C" ] || { echo "configuration absente : $C (copier maquette.conf.exemple en maquette.conf)"; exit 1; }
. "$C"
set -u
export LC_ALL=C
G="mysql -N -e"
UP=${UP:-/var/www/html/wordpress/wp-content/uploads}
BRIQUE=${BRIQUE:-/data/gluster}
h() { date -u +%H:%M:%S.%3N; }
dit() { echo "$(h) $*"; }
s() { date +%s.%N; }
depuis() { awk -v a="$1" -v b="$(s)" 'BEGIN{printf "%.1f", b-a}'; }
garde() {  # garde-fou facultatif : GARDE (maquette.conf) est une commande qui doit réussir avant chaque essai
  if [ "${FORCE:-0}" = 1 ] || [ -z "${GARDE:-}" ]; then return 0; fi
  bash -c "$GARDE" >/dev/null 2>&1 || { dit "ARRET : la garde refuse ($GARDE) — FORCE=1 pour passer outre"; return 1; }
}
reseau() {  # reseau <ct> : attend la fin de networking.service et une adresse sur eth0 (5 min au plus)
  for k in $(seq 1 100); do
    pct exec $1 -- sh -c 'systemctl is-active -q networking && ip -4 -o addr show eth0 | grep -q "inet "' 2>/dev/null && return 0
    sleep 3
  done
  dit "CT$1 : reseau non monte apres 300 s"; return 1
}
wsrep() { pct exec $1 -- bash -c "$G 'show status like \"$2\"'" 2>/dev/null | awk '{print $2}'; }
vip() { for c in $H1 $H2; do pct exec $c -- sh -c "ip -4 -o addr show eth0 | grep -q ' $VIP/'" 2>/dev/null && echo -n "$c"; done; }
attend_vip() {  # attend_vip <ct> <délai max en s> : la VIP doit être portée par ce conteneur, et par lui seul
  t=$(s)
  while :; do
    v=$(vip); [ "$v" = "$1" ] && { dit "VIP sur CT$1 apres $(depuis $t) s"; return 0; }
    [ "$(depuis $t | cut -d. -f1)" -ge "$2" ] && { dit "ECHEC : VIP sur [${v:-personne}] apres $2 s"; return 1; }
    sleep 0.3
  done
}
site() { dit "site par la VIP, 4 requetes depuis CT$1 : $(for i in 1 2 3 4; do pct exec $1 -- curl -s -m 8 -o /dev/null -w '%{http_code} ' http://$VIP/ 2>/dev/null; done)"; }
journal_vrrp() { for c in $H1 $H2; do pct exec $c -- journalctl -u keepalived --since @$1 --no-pager -o short-iso-precise 2>/dev/null | grep -E "Entering|effective priority|Script" | tail -8 | sed "s/^/   CT$c | /" | cut -c1-170; done; }
ecrit() {  # ecrit <ct> <note sans apostrophe> : une ligne dans la table d'essai, écrite sur ce nœud
  timeout 90 pct exec $1 -- bash -c "$G \"insert into essai_bascule.t (quand, noeud, note) values (now(3), @@hostname, '$2')\"" && dit "ligne ecrite sur CT$1 : $2"
}
compare() { echo -n "   lignes de la table d'essai :"; for c in $M1 $M2 $M3; do echo -n " CT$c=$(pct exec $c -- bash -c "$G 'select count(*) from essai_bascule.t'" 2>&1 | cut -c1-40)"; done; echo; }
retour_galera() {  # retour_galera <ct> <instant de départ> : attend le retour du nœud SANS l'aider, puis montre comment il est revenu
  for i in $(seq 1 160); do [ "$(wsrep $1 wsrep_local_state_comment)" = Synced ] && [ "$(wsrep $1 wsrep_cluster_size)" = 3 ] && break; sleep 3; done
  dit "CT$1 : $(wsrep $1 wsrep_local_state_comment), taille $(wsrep $1 wsrep_cluster_size), apres $(depuis $2) s — sans intervention"
  pct exec $1 -- bash -c 'echo "   networking actif a $(systemctl show networking -p ActiveEnterTimestamp --value | cut -d" " -f3) ; mariadb lance a $(systemctl show mariadb -p ExecMainStartTimestamp --value | cut -d" " -f3), actif a $(systemctl show mariadb -p ActiveEnterTimestamp --value | cut -d" " -f3) ; relances $(systemctl show mariadb -p NRestarts --value) ; resultat $(systemctl show mariadb -p Result --value)"; journalctl -u mariadb -b --no-pager -o cat | grep -E "IST received|State transfer required|Requesting state transfer|SST received|rsync|JOINED -> SYNCED|unreachable" | tail -6 | sed "s/^/   /" | cut -c1-190'
}
clients() {  # clients <nœud interrogé> : liaisons « serveur web -> brique » vues par les briques ; 4 = web1 et web2 tiennent chacun les deux
  pct exec $1 -- sh -c 'gluster volume status wpdata clients 2>/dev/null' | awk -v w="$IP_W" 'BEGIN{split(w,x," "); for(i in x) web[x[i]]=1} /^Brick : /{b=$3} {split($1,a,":"); if (a[1] in web) v[b" "a[1]]=1} END{n=0; for(k in v) n++; print n}'
}
sain() {  # état de départ : tout doit être nominal
  ok=1
  [ "$(vip)" = $H1 ] || { dit "pas nominal : VIP sur [$(vip)]"; ok=0; }
  for c in $M1 $M2 $M3; do [ "$(wsrep $c wsrep_local_state_comment)" = Synced ] && [ "$(wsrep $c wsrep_cluster_size)" = 3 ] || { dit "pas nominal : Galera CT$c"; ok=0; }; done
  for c in $W1 $W2; do [ "$(pct exec $c -- curl -s -m 10 -o /dev/null -w '%{http_code}' http://127.0.0.1/ 2>/dev/null)" = 200 ] && pct exec $c -- findmnt -n $UP >/dev/null 2>&1 || { dit "pas nominal : web CT$c"; ok=0; }; done
  for c in $H1 $H2; do pct exec $c -- systemctl is-active -q haproxy 2>/dev/null && pct exec $c -- systemctl is-active -q keepalived 2>/dev/null || { dit "pas nominal : HAProxy/keepalived CT$c"; ok=0; }; done
  gl=$(pct exec $F1 -- sh -c 'gluster peer status | grep -c "(Connected)"; gluster volume status wpdata | grep "^Brick" | grep -c " Y "; gluster volume heal wpdata info | awk "/Number of entries/{n+=\$NF} END{print n+0}"' 2>/dev/null | tr '\n' ' ')
  [ "$gl" = "1 2 0 " ] || { dit "pas nominal : GlusterFS pair/briques/a-reparer = $gl"; ok=0; }
  cl=$(clients $F1); [ "$cl" = 4 ] || { dit "pas nominal : $cl liaison(s) client-brique sur 4 (un serveur web n'a pas retrouve une brique)"; ok=0; }
  [ $ok = 1 ] && dit "etat de depart sain : VIP sur CT$H1, Galera 3 Synced, web 2 x 200 + uploads, HAProxy 2, GlusterFS 2/2, 0 a reparer, clients 4/4"
  [ $ok = 1 ]
}
e_vip() {
  dit "=== ESSAI 1a — panne du service haproxy sur le maitre (CT$H1)"
  garde && sain || return 1
  e0=$(date +%s)
  pct exec $H1 -- systemctl stop haproxy; dit "haproxy arrete sur CT$H1"
  attend_vip $H2 30; r1=$?
  sleep 12; site $H2
  pct exec $H1 -- systemctl start haproxy; dit "haproxy relance sur CT$H1"
  attend_vip $H1 30; r2=$?
  sleep 8; journal_vrrp $e0
  [ $r1 = 0 ] && [ $r2 = 0 ] || return 1
  dit "=== ESSAI 1b — perte brutale du conteneur maitre (pct stop $H1)"
  garde && sain || return 1
  e0=$(date +%s)
  pct stop $H1; dit "CT$H1 arrete (equivalent d'une coupure de courant)"
  attend_vip $H2 30; r1=$?
  sleep 12; site $H2
  pct start $H1; dit "CT$H1 redemarre"; t1=$(s); reseau $H1; dit "reseau de CT$H1 monte apres $(depuis $t1) s"
  attend_vip $H1 400; r2=$?
  sleep 8; journal_vrrp $e0
  [ $r1 = 0 ] && [ $r2 = 0 ]
}
e_web() {
  dit "=== ESSAI 2 — perte d'un serveur web (CT$W1 arrete puis redemarre) ; le volume uploads doit se remonter seul"
  garde && sain || return 1
  e0=$(date +%s)
  pct shutdown $W1 --timeout 60 || pct stop $W1; dit "CT$W1 arrete"
  sleep 10; site $H1
  pct start $W1; dit "CT$W1 redemarre"; t1=$(s); reseau $W1; dit "reseau de CT$W1 monte apres $(depuis $t1) s"
  for i in $(seq 1 60); do pct exec $W1 -- findmnt -n $UP >/dev/null 2>&1 && break; sleep 3; done
  dit "uploads sur CT$W1 : $(pct exec $W1 -- findmnt -n -o FSTYPE,SOURCE $UP 2>/dev/null || echo NON-MONTE) apres $(depuis $t1) s — sans intervention"
  pct exec $W1 -- bash -c 'u=$(systemd-escape -p --suffix=mount '$UP'); echo "   networking actif a $(systemctl show networking -p ActiveEnterTimestamp --value | cut -d" " -f3) ; montage $(systemctl show "$u" -p ActiveState --value)/$(systemctl show "$u" -p Result --value) a $(systemctl show "$u" -p ActiveEnterTimestamp --value | cut -d" " -f3) ; unites en echec : $(systemctl --failed --no-legend | wc -l)"'
  for i in $(seq 1 60); do [ "$(pct exec $W1 -- curl -s -m 5 -o /dev/null -w '%{http_code}' http://127.0.0.1/ 2>/dev/null)" = 200 ] && break; sleep 3; done
  dit "site local de CT$W1 : $(pct exec $W1 -- curl -s -m 5 -o /dev/null -w '%{http_code}' http://127.0.0.1/ 2>/dev/null) apres $(depuis $t1) s"
  sleep 8
  pct exec $H1 -- journalctl -u haproxy --since @$e0 --no-pager -o short-iso-precise 2>/dev/null | grep -E "is DOWN|is UP" | sed "s/^/   CT$H1 | /" | cut -c1-210
  return 0
}
e_galera() {
  dit "=== ESSAI 3a — arret propre d'un noeud Galera (CT$M3 maria3 arrete puis redemarre) ; mariadb doit revenir seul"
  garde && sain || return 1
  e0=$(date +%s)
  pct exec $M1 -- bash -c "$G 'create database if not exists essai_bascule; create table if not exists essai_bascule.t (id int auto_increment primary key, quand datetime(3), noeud varchar(30), note varchar(80)) engine=InnoDB'"
  ecrit $M1 "avant les essais"
  pct shutdown $M3 --timeout 90 || pct stop $M3; dit "CT$M3 arrete"
  sleep 5
  dit "pendant l'absence : taille vue de maria1 = $(wsrep $M1 wsrep_cluster_size) ($(wsrep $M1 wsrep_cluster_status))"
  ecrit $M2 "pendant l absence de maria3 (arret propre)"
  site $H1
  pct start $M3; dit "CT$M3 redemarre"; t1=$(s); reseau $M3; dit "reseau de CT$M3 monte apres $(depuis $t1) s"
  retour_galera $M3 $t1
  compare
  pct exec $H1 -- journalctl -u haproxy --since @$e0 --no-pager -o short-iso-precise 2>/dev/null | grep -E "is DOWN|is UP" | sed "s/^/   CT$H1 | /" | cut -c1-210
  dit "=== ESSAI 3b — perte brutale d'un noeud Galera (pct stop $M2, maria2)"
  garde && sain || return 1
  e0=$(date +%s)
  pct stop $M2; dit "CT$M2 arrete brutalement"
  # Tant que le nœud perdu n'est pas déclaré mort par les deux autres, Galera retient les écritures : on mesure ce délai.
  t1=$(s); ecrit $M1 "juste apres la perte brutale de maria2"; dit "  -> ecriture rendue en $(depuis $t1) s"
  for i in $(seq 1 40); do [ "$(wsrep $M1 wsrep_cluster_size)" = 2 ] && break; sleep 1; done
  dit "taille vue de maria1 = $(wsrep $M1 wsrep_cluster_size) ($(wsrep $M1 wsrep_cluster_status)) $(depuis $t1) s apres la perte"
  sleep 10; site $H1
  pct start $M2; dit "CT$M2 redemarre"; t1=$(s); reseau $M2; dit "reseau de CT$M2 monte apres $(depuis $t1) s"
  retour_galera $M2 $t1
  compare
  pct exec $H1 -- journalctl -u haproxy --since @$e0 --no-pager -o short-iso-precise 2>/dev/null | grep -E "is DOWN|is UP" | sed "s/^/   CT$H1 | /" | cut -c1-210
  return 0
}
e_gluster() {
  ko=0
  for n in $F1 $F2; do
    [ $n = $F1 ] && autre=$F2 || autre=$F1
    dit "=== ESSAI 4 (CT$n) — redemarrage d'un noeud GlusterFS ; CT$autre porte seul le volume pendant ce temps"
    garde && sain || return 1
    pct shutdown $n --timeout 60 || pct stop $n; dit "CT$n arrete"
    t1=$(s); timeout 120 pct exec $W1 -- bash -c "echo \"ecrit par web1 pendant l absence de CT$n\" > $UP/essai-bascule-$n.txt" && dit "ecriture depuis web1 rendue en $(depuis $t1) s" || { dit "ECHEC : ecriture refusee sur web1 pendant l'absence de CT$n"; ko=1; }
    t1=$(s); lu=$(timeout 120 pct exec $W2 -- cat $UP/essai-bascule-$n.txt 2>&1 | cut -c1-70); dit "lecture depuis web2 : « $lu » en $(depuis $t1) s"
    [ "$lu" = "ecrit par web1 pendant l absence de CT$n" ] || { dit "ECHEC : web2 ne lit pas ce que web1 a ecrit"; ko=1; }
    if [ $n = $F1 ]; then  # montage neuf alors que le premier serveur cité dans fstab est absent
      t1=$(s); timeout 180 pct exec $W2 -- bash -c "umount $UP && mount $UP" 2>&1 | cut -c1-160
      dit "montage neuf sur web2 sans clusterfs1 : $(pct exec $W2 -- findmnt -n -o FSTYPE,SOURCE $UP 2>/dev/null || echo NON-MONTE) en $(depuis $t1) s"
    fi
    site $H1
    pct start $n; dit "CT$n redemarre"; t1=$(s); reseau $n; dit "reseau de CT$n monte apres $(depuis $t1) s"
    for i in $(seq 1 100); do
      gl=$(pct exec $autre -- sh -c 'gluster peer status | grep -c "(Connected)"; gluster volume status wpdata | grep "^Brick" | grep -c " Y "' 2>/dev/null | tr '\n' ' ')
      [ "$gl" = "1 2 " ] && break; sleep 3
    done
    dit "pair et briques (vus de CT$autre) = $gl apres $(depuis $t1) s"
    for i in $(seq 1 60); do
      r=$(pct exec $autre -- sh -c 'gluster volume heal wpdata info | awk "/Number of entries/{n+=\$NF} END{print n+0}"' 2>/dev/null)
      [ "$r" = 0 ] && break
      [ $i = 10 ] && pct exec $autre -- gluster volume heal wpdata >/dev/null 2>&1
      sleep 3
    done
    dit "reparation : ${r:-?} entree(s) en attente apres $(depuis $t1) s ; fichier sur la brique de CT$n : $(pct exec $n -- sh -c "ls -l $BRIQUE/essai-bascule-$n.txt 2>&1 | cut -c1-90")"
    dit "split-brain : $(pct exec $autre -- sh -c 'gluster volume heal wpdata info split-brain | awk "/Number of entries/{n+=\$NF} END{print n+0}"' 2>/dev/null) entree(s)"
    pct exec $W2 -- findmnt -n $UP >/dev/null 2>&1 || { dit "uploads non monte sur web2 -> remontage"; pct exec $W2 -- mount $UP 2>&1 | cut -c1-160; }
    for i in $(seq 1 80); do cl=$(clients $autre); [ "$cl" = 4 ] && break; sleep 3; done
    dit "liaisons client-brique : $cl sur 4, $(depuis $t1) s apres le redemarrage de CT$n — a attendre avant de toucher a l'autre noeud"
    [ "$cl" = 4 ] || ko=1
    sleep 5
  done
  return $ko
}
menage() {
  dit "=== menage des temoins d'essai"
  compare
  pct exec $M1 -- bash -c "$G 'drop database if exists essai_bascule'" && dit "base essai_bascule supprimee"
  pct exec $W1 -- bash -c "rm -f $UP/essai-bascule-$F1.txt $UP/essai-bascule-$F2.txt; ls $UP | grep -c essai-bascule" | sed 's/^/   fichiers temoins restants : /'
}
case "${1:-tout}" in
sain) sain ;;
vip) e_vip ;;
web) e_web ;;
galera) e_galera; rc=$?; menage; exit $rc ;;
gluster) e_gluster; rc=$?; menage; exit $rc ;;
tout)
  dit "debut de la repetition"
  e_vip && e_web && e_galera && e_gluster; rc=$?
  menage
  if sain; then dit "=== FIN : rc=$rc, etat final sain"; else dit "=== FIN : rc=$rc, ETAT FINAL A CONTROLER"; rc=3; fi
  exit $rc ;;
*) echo "Usage : $0 [sain|vip|web|galera|gluster|tout]" ;;
esac
