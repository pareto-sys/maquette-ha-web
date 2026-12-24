#!/usr/bin/env python3
"""Sonde client : coupures du site vues par un client extérieur à la maquette. Usage : python3 -I analyse_sonde.py <journal>
Une ligne par requête : heure UTC (ms), code HTTP, durée. Une coupure = suite de requêtes sans réponse 200 ;
elle est bornée par la dernière réponse 200 qui la précède et la première qui la suit."""
import sys


def sec(t):
    h, m, s = t.split(":")
    return int(h) * 3600 + int(m) * 60 + float(s)


L = []
for ligne in open(sys.argv[1], encoding="utf-8", errors="replace"):
    p = ligne.split()
    if len(p) < 2:
        continue
    try:
        L.append((p[0], sec(p[0]), p[1], float(p[2]) if len(p) > 2 else 0.0))
    except ValueError:
        continue
ok = [x for x in L if x[2] == "200"]
print(f"mesures : {len(L)} de {L[0][0]} a {L[-1][0]} UTC ; reponses 200 : {len(ok)} ; autres : {len(L) - len(ok)}")
d = sorted(x[3] for x in ok)
print(f"duree d'une reponse 200 : mediane {d[len(d) // 2]:.2f} s ; 95e centile {d[int(len(d) * 0.95)]:.2f} s ; maximum {d[-1]:.2f} s")
i = 0
n = 0
while i < len(L):
    if L[i][2] == "200":
        i += 1
        continue
    j = i
    while j < len(L) and L[j][2] != "200":
        j += 1
    avant = L[i - 1] if i else None
    apres = L[j] if j < len(L) else None
    codes = sorted({x[2] for x in L[i:j]})
    n += 1
    print(f"coupure {n} : {j - i} requete(s) sans reponse 200 (codes {codes}) ; premiere a {L[i][0]}, "
          f"derniere reponse 200 avant a {avant[0] if avant else '-'}, retour a {apres[0] if apres else 'PAS REVENU'}"
          + (f" ; duree bornee entre {L[j - 1][1] + L[j - 1][3] - L[i][1]:.1f} s et {apres[1] - avant[1]:.1f} s" if avant and apres else ""))
    i = j
print(f"coupures : {n}")
lents = [x for x in ok if x[3] > 1.0]
print(f"reponses 200 lentes (> 1 s) : {len(lents)}")
for x in lents[:40]:
    print(f"   {x[0]} {x[3]:.2f} s")
trous = [(L[k - 1], L[k]) for k in range(1, len(L)) if L[k][1] - L[k - 1][1] - L[k - 1][3] > 3.0]
print(f"trous de mesure (> 3 s sans requete) : {len(trous)}")
for a, b in trous[:10]:
    print(f"   entre {a[0]} et {b[0]}")
