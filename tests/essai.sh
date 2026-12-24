#!/bin/bash
# Essais sans maquette : syntaxe des scripts, refus sans configuration, regles de pare-feu (sur un dossier jetable),
# depouillement d'un journal de sonde fabrique. Rien n'est demarre, rien n'est ecrit hors d'un dossier temporaire.
# Les bascules elles-memes ne s'essaient que sur une vraie maquette : lab_bascules.sh sain, puis tout.
# Usage : tests/essai.sh        (code de retour 0 = tous les controles passent)
set -u
ICI=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
ok=0; ko=0
attend() { if [ "$2" = "$3" ]; then ok=$((ok + 1)); echo "  ok   $1"; else ko=$((ko + 1)); echo "  ECHEC $1 : obtenu « $2 », attendu « $3 »"; fi; }

echo "== syntaxe"
for f in lab_start.sh lab_bascules.sh lab_fw.sh lab_ordre.sh sonde_client.sh; do bash -n "$ICI/$f"; attend "bash -n $f" $? 0; done
for f in analyse_sonde.py arp_libre.py; do python3 -I -c "import ast,sys; ast.parse(open(sys.argv[1]).read())" "$ICI/$f"; attend "syntaxe $f" $? 0; done

echo "== sans configuration"
for f in lab_start.sh lab_bascules.sh lab_fw.sh lab_ordre.sh sonde_client.sh; do
  MAQUETTE_CONF=$T/absent.conf "$ICI/$f" etat >/dev/null 2>&1; attend "$f refuse de tourner (code 1)" $? 1
done

echo "== pare-feu (dossier jetable)"
export MAQUETTE_CONF=$ICI/maquette.conf.exemple FW_DIR=$T/fw FW_COPIE=$T/copie
mkdir -p "$T/fw"; . "$MAQUETTE_CONF"
for c in $M1 $M2 $M3 $H1 $H2 $W1 $W2 $F1 $F2; do printf '[OPTIONS]\nenable: 1\npolicy_in: DROP\n\n[RULES]\n' > "$T/fw/$c.fw"; done
attend "controle : 18 regles manquent" "$("$ICI/lab_fw.sh" controle | grep -c MANQUE)" 18
attend "le controle n'ecrit rien" "$(cat "$T"/fw/*.fw | grep -c '^IN ')" 0
"$ICI/lab_fw.sh" pose >/dev/null; attend "pose (code 0)" $? 0
attend "18 regles posees" "$(cat "$T"/fw/*.fw | grep -c '^IN ACCEPT')" 18
attend "copie des 9 fichiers d'origine" "$(ls "$T/copie" | wc -l)" 9
attend "controle apres pose : rien ne manque" "$("$ICI/lab_fw.sh" controle | grep -c MANQUE)" 0
"$ICI/lab_fw.sh" pose >/dev/null; attend "seconde pose : aucun doublon" "$(cat "$T"/fw/*.fw | grep -c '^IN ACCEPT')" 18
sed -i 's/ # .*//' "$T/fw/$H1.fw"
attend "regle reconnue sans son commentaire" "$("$ICI/lab_fw.sh" controle | grep -c MANQUE)" 0
attend "Galera : replication entre les trois noeuds" "$(grep -c -- "-source 10.0.40.11,10.0.40.12,10.0.40.13 -p tcp -dport 4567,4568,4444" "$T/fw/$M2.fw")" 1
attend "HAProxy : VRRP entre les deux" "$(grep -c -- "-source 10.0.40.31,10.0.40.32 -p vrrp" "$T/fw/$H2.fw")" 1
attend "HAProxy : HTTP depuis le reseau des clients" "$(grep -c -- "-source 10.0.30.0/24 -p tcp -dport 80" "$T/fw/$H1.fw")" 1

echo "== depouillement d'un journal de sonde"
{ for i in 0 1 2 3 4 5 6 7 8 9; do echo "10:00:0$i.000 200 0.150"; done
  for i in 0 1 2; do echo "10:00:1$i.000 000 2.000"; done
  echo "10:00:13.500 503 0.010"
  for i in 5 6 7 8 9; do echo "10:00:1$i.000 200 0.200"; done
  echo "10:00:20.000 200 1.500"; echo "ligne abimee"; } > "$T/sonde.log"
r=$(python3 -I "$ICI/analyse_sonde.py" "$T/sonde.log")
attend "mesures et reponses 200" "$(echo "$r" | sed -n 1p | grep -c 'mesures : 20 .* reponses 200 : 16 ; autres : 4')" 1
attend "une coupure" "$(echo "$r" | grep -c '^coupures : 1$')" 1
attend "la coupure compte 4 requetes, codes 000 et 503" "$(echo "$r" | grep -c "coupure 1 : 4 requete(s) sans reponse 200 (codes \['000', '503'\])")" 1
attend "une reponse lente" "$(echo "$r" | grep -c 'lentes (> 1 s) : 1$')" 1

echo "== $ok controle(s) passe(s), $ko en echec"
[ "$ko" -eq 0 ]
