#!/bin/bash
# Sur l'hyperviseur : dans les conteneurs de la maquette, faire attendre le reseau a mariadb (Galera) et au montage
# GlusterFS (web). A passer UNE fois, apres la construction ; rejouable (une ligne fstab deja modifiee est laissee).
# Constat : networking.service (ifupdown2) n'est ordonne avant aucune cible reseau ; quand il est lent,
# mariadb part sans adresse (« Network is unreachable ») et le montage du volume wpdata echoue.
set -u
C=${MAQUETTE_CONF:-$(dirname "$0")/maquette.conf}
[ -r "$C" ] || { echo "configuration absente : $C (copier maquette.conf.exemple en maquette.conf)"; exit 1; }
. "$C"
D=$(date +%Y%m%d)
UP=${UP:-/var/www/html/wordpress/wp-content/uploads}
SRC=$(echo $IP_F | tr ' ' ','):/wpdata   # premier champ de la ligne fstab des serveurs web
if [ "${FORCE:-0}" != 1 ] && [ -n "${GARDE:-}" ]; then
  bash -c "$GARDE" >/dev/null 2>&1 || { echo "ARRET : la garde refuse ($GARDE) — FORCE=1 pour passer outre"; exit 1; }
fi
echo "== $(date -u '+%F %T') UTC"
echo "--- 1. Galera : mariadb apres networking.service"
for c in $M1 $M2 $M3; do
  pct exec $c -- bash -c '
    d=/etc/systemd/system/mariadb.service.d; mkdir -p $d
    printf "%s\n" "# Maquette : networking.service (ifupdown2) n est ordonne avant aucune cible reseau." \
                  "# Sans cette ligne, mariadb peut demarrer avant que eth0 ait son adresse (Galera : Network is unreachable)." \
                  "[Unit]" "After=networking.service eth0-up-lab.service" > $d/10-apres-reseau.conf
    systemctl daemon-reload
    echo "CT'$c' : After contient [$(systemctl show mariadb -p After --value | tr " " "\n" | grep -E "^(networking|eth0-up-lab)\.service$" | sort | tr "\n" " ")] ; mariadb $(systemctl is-active mariadb) ; $(ls -l $d/10-apres-reseau.conf | cut -d" " -f1,3,4,5)"'
done
echo "--- 2. web : montage du volume apres networking.service (option x-systemd.after dans fstab)"
for c in $W1 $W2; do
  pct exec $c -- bash -c '
    f=/etc/fstab; O="defaults,_netdev,x-systemd.after=networking.service,x-systemd.after=eth0-up-lab.service"
    n=$(awk "\$1==\"'$SRC'\" && \$3==\"glusterfs\" && \$4==\"defaults,_netdev\"" $f | wc -l)
    if [ "$n" = 1 ]; then
      [ -e $f.avant-ordre-'$D' ] || cp -p $f $f.avant-ordre-'$D'
      t=$(mktemp); awk -v o="$O" "\$1==\"'$SRC'\" && \$3==\"glusterfs\" && \$4==\"defaults,_netdev\" {\$4=o} {print}" $f > $t && cat $t > $f; rm -f $t; echo "CT'$c' : fstab modifie"
    else echo "CT'$c' : ligne attendue trouvee $n fois -> fstab laisse tel quel"; fi
    grep -n wpdata $f | cut -c1-230; echo "difference : $(diff $f.avant-ordre-'$D' $f 2>/dev/null | grep -c "^[<>]") ligne(s)"
    systemctl daemon-reload
    u=$(systemd-escape -p --suffix=mount '$UP')
    echo "unite : After contient [$(systemctl show "$u" -p After --value | tr " " "\n" | grep -E "^(networking|eth0-up-lab)\.service$" | sort | tr "\n" " ")] ; etat $(systemctl is-active "$u")"
    echo "essai des options par un demontage/remontage :"
    if umount '$UP' 2>&1; then mount '$UP' 2>&1 | cut -c1-200; fi
    echo "  -> $(findmnt -n -o FSTYPE,SOURCE '$UP' 2>/dev/null || echo NON-MONTE) ; unite $(systemctl is-active "$u") ; clients glusterfs : $(pgrep -c glusterfs) ; ecriture : $(touch '$UP'/.essai-ordre 2>&1 && rm -f '$UP'/.essai-ordre && echo ok)"
    echo "  site local : $(curl -s -m 10 -o /dev/null -w "%{http_code}" http://127.0.0.1/)"'
done
echo "== fin $(date -u '+%T')"
