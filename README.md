# maquette-ha-web

Une maquette de site web **sans point de panne unique**, en neuf conteneurs LXC sur Proxmox VE, avec les scripts
qui la démarrent dans le bon ordre, **provoquent les pannes une par une et mesurent ce que voit un client**.

Le montage est classique (HAProxy + keepalived, MariaDB Galera, GlusterFS, WordPress). L'intérêt du dépôt est
ailleurs : l'ordre de démarrage, les répétitions de bascule, les pièges rencontrés et les limites mesurées — y
compris celles qui ne sont pas corrigées.

```
        clients (autre réseau)
               │ HTTP
               ▼
        VIP 10.0.40.30 ── keepalived (VRRP)
        ┌────────────┬────────────┐
        │ HAProxy 1  │ HAProxy 2  │      web : répartition sur les deux serveurs
        │  (maître)  │ (secours)  │      base : la même VIP, port 3306
        └─────┬──────┴─────┬──────┘
      ┌───────┴──┐      ┌──┴───────┐
      │  web1    │      │  web2    │     nginx + PHP-FPM + WordPress
      └──┬────┬──┘      └──┬────┬──┘
         │    └─────┬──────┘    │
         │   médias │ (montage) │  base (par la VIP)
         │          ▼           ▼
         │   GlusterFS ×2    MariaDB Galera ×3
         │   volume wpdata   maria1, maria2, maria3
         └── réplica 2       réplication synchrone
```

| Conteneurs (exemple) | Rôle | Adresses (exemple) |
|---|---|---|
| 301, 302, 303 | MariaDB Galera (`maria1`, `maria2`, `maria3`) | `10.0.40.11`, `.12`, `.13` |
| 311, 312 | HAProxy + keepalived | `10.0.40.31`, `.32`, VIP `10.0.40.30` |
| 321, 322 | nginx + WordPress (`web1`, `web2`) | `10.0.40.21`, `.22` |
| 331, 332 | GlusterFS, volume `wpdata` (`clusterfs1`, `clusterfs2`) | `10.0.40.41`, `.42` |

Les identifiants et les adresses se règlent dans un seul fichier, [`maquette.conf.exemple`](maquette.conf.exemple).

## Ce que contient le dépôt

| Fichier | Rôle |
|---|---|
| [`lab_start.sh`](lab_start.sh) `stop\|start\|etat` | arrêt propre et démarrage ordonné des neuf conteneurs ; `etat` ne fait que lire |
| [`lab_bascules.sh`](lab_bascules.sh) `[sain\|vip\|web\|galera\|gluster\|tout]` | répétition des bascules : contrôle de l'état de départ, panne provoquée, constat, remise en service, constat |
| [`lab_fw.sh`](lab_fw.sh) `controle\|pose` | les 18 règles du pare-feu Proxmox des neuf conteneurs (flux internes à la maquette) |
| [`lab_ordre.sh`](lab_ordre.sh) | fait attendre le réseau à MariaDB et au montage GlusterFS (à passer une fois) |
| [`sonde_client.sh`](sonde_client.sh) `pose\|mesure\|arret\|retire\|etat` | client d'essai temporaire dans le réseau des clients : une requête toutes les 0,5 s vers la VIP |
| [`analyse_sonde.py`](analyse_sonde.py) `<journal>` | dépouille le journal de la sonde : coupures, codes, temps de réponse |
| [`arp_libre.py`](arp_libre.py) `<interface> <adresse>` | sonde ARP (RFC 5227) : l'adresse est-elle déjà prise sur le segment ? |
| [`conf/`](conf) | les fichiers de configuration de chaque rôle, tels qu'en service (adresses d'exemple) |
| [`tests/essai.sh`](tests/essai.sh) | essais sans maquette : syntaxe, règles de pare-feu, dépouillement |

Tous les scripts `lab_*.sh` se lancent sur l'hyperviseur, en `root` : ils pilotent les conteneurs par `pct`.

## Ce qu'il faut avoir construit

La création des conteneurs et l'installation des paquets **ne sont pas scriptées** : ce dépôt part d'une maquette
montée. Ce qui était en service quand les mesures ont été prises (Debian 13, conteneurs en `onboot=0`) :

| Rôle | Paquets | Configuration |
|---|---|---|
| Galera | `mariadb-server` 11.8, `galera-4` | [`conf/60-galera.cnf`](conf/60-galera.cnf) sur les trois nœuds ; un compte `haproxy` sans mot de passe ni droit, pour le contrôle de HAProxy |
| HAProxy | `haproxy` 3.0, `keepalived` 2.3 | [`conf/haproxy.cfg`](conf/haproxy.cfg) sur les deux ; [`conf/keepalived-maitre.conf`](conf/keepalived-maitre.conf) et [`conf/keepalived-secours.conf`](conf/keepalived-secours.conf) |
| Web | `nginx` 1.26, `php8.4-fpm`, WordPress, `glusterfs-client` | [`conf/nginx-wordpress.conf`](conf/nginx-wordpress.conf) ; `DB_HOST` = la VIP ; [`conf/fstab.web`](conf/fstab.web) |
| GlusterFS | `glusterfs-server` 11.1 | volume `wpdata` en réplica 2, une brique `/data/gluster` par nœud ; [`conf/glusterd.vol`](conf/glusterd.vol) |

Dans `conf/`, deux valeurs sont à remplacer avant usage : `auth_pass` de keepalived (8 caractères au plus) et
`stats auth` de HAProxy.

Ensuite :

```bash
cp maquette.conf.exemple maquette.conf      # identifiants et adresses réels
./lab_fw.sh controle                        # liste les règles de pare-feu manquantes, n'écrit rien
./lab_fw.sh pose                            # les ajoute (copie de chaque .fw avant, jamais de doublon)
./lab_ordre.sh                              # MariaDB et le montage attendent le réseau
./lab_start.sh etat
```

## Démarrer, contrôler, arrêter

```bash
./lab_start.sh start    # GlusterFS, puis Galera (maria1 amorcé, maria2, maria3), puis HAProxy et web
./lab_start.sh etat     # Galera, GlusterFS, HAProxy/keepalived, porteur de la VIP, réponses web, montages
./lab_start.sh stop     # arrêt dans l'ordre inverse : maria1 s'arrête en dernier
```

Attendu après `start` : `wsrep_cluster_size=3`, `Synced` sur les trois nœuds, GlusterFS à 2 briques, `uploads`
monté sur les deux serveurs web, `200` par la VIP.

L'ordre compte :

1. **GlusterFS d'abord** : les serveurs web montent `wpdata` sur `wp-content/uploads` à leur démarrage.
2. **Galera** : le nœud arrêté en dernier porte `safe_to_bootstrap: 1`, c'est lui qu'on amorce avec
   `galera_new_cluster`. Le script arrête donc toujours `maria1` en dernier, le démarre en premier, puis fait
   entrer `maria2` et `maria3` un par un en attendant `Synced`.
3. **HAProxy et keepalived, puis les deux serveurs web.**

Garde-fous du script :

- `start` refuse si un nœud Galera tourne déjà : un second amorçage couperait le cluster en deux ;
- `start` refuse d'amorcer si `maria1` n'est pas marqué « sûr à amorcer » (arrêt non ordonné) : il faut alors
  comparer les `seqno` des trois nœuds (`galera_recovery`) avant tout amorçage forcé ;
- la variable `_WSREP_NEW_CLUSTER` est retirée après l'amorçage : restée en place, elle ferait amorcer un second
  cluster au prochain redémarrage de MariaDB ;
- le script attend le réseau de chaque conteneur avant de lui demander quoi que ce soit (sur un disque lent, la
  mise en réseau d'un conteneur a pris plus de deux minutes) ;
- `GARDE`, dans `maquette.conf`, est une commande facultative qui doit réussir avant tout arrêt ou démarrage
  (par exemple « pas pendant une sauvegarde ») ; `FORCE=1` passe outre.

Ordre de grandeur, sur un disque dur partagé et lent : arrêt en 87 s, démarrage complet en 6 min 18 s
(`maria2` `Synced` en 78 s, `maria3` en 82 s), sans intervention.

## Répéter les bascules

```bash
./lab_bascules.sh sain      # contrôle de l'état de départ, ne touche à rien
./lab_bascules.sh tout      # les quatre familles d'essais, à la suite
```

Chaque essai commence par vérifier que tout est nominal, et le script s'arrête au premier essai qui ne revient
pas à la normale. Les témoins (une base `essai_bascule`, deux fichiers dans `uploads`) sont supprimés à la fin.

| Essai | Geste | Résultat mesuré |
|---|---|---|
| VIP, arrêt du service | `systemctl stop haproxy` sur le maître | VIP sur le secours en 6,3 s ; retour 4,2 s après la relance |
| VIP, perte du conteneur | `pct stop` du maître | VIP sur le secours en 1,9 s ; reprise 2,0 s après le retour du réseau du maître |
| Serveur web | arrêt puis redémarrage de `web1` | HAProxy le sort (`web1 is DOWN`), le site répond ; `uploads` remonté seul |
| Galera, arrêt propre | arrêt de `maria3` | cluster à 2 `Primary`, écritures acceptées ; retour `Synced` à 3 en 184 s |
| Galera, perte brutale | `pct stop` de `maria2` | écriture rendue en 3,5 s ; retour `Synced` en 142 s |
| GlusterFS | arrêt d'un nœud, puis de l'autre | lecture et écriture maintenues, aucune divergence (`split-brain`) |

### Vu d'un vrai client

Les essais ci-dessus regardent la maquette de l'intérieur. `sonde_client.sh` crée, sur un hyperviseur, un client
temporaire dans le réseau des clients (espace de noms réseau + paire veth sur le pont) : ses requêtes suivent le
même chemin que celles d'un poste, routeur et pare-feu compris.

```bash
./sonde_client.sh pose       # vérifie par ARP que l'adresse est libre, puis la prend
./sonde_client.sh mesure     # une requête toutes les 0,5 s environ, en tâche de fond
./lab_bascules.sh tout       # (sur l'hyperviseur de la maquette)
./sonde_client.sh arret
python3 -I analyse_sonde.py /root/sonde-lab.log
./sonde_client.sh retire     # tout disparaît : espace de noms, veth
```

Mesure sur 23 minutes de répétition : 1 832 réponses `200` sur 1 908, médiane 0,19 s. Une bascule de la VIP coûte
2 à 5,5 s sans réponse.

## Limites connues (constatées, non corrigées)

- **`wpdata` est un réplica 2 sans quorum.** Après le retour d'un nœud GlusterFS, un client met jusqu'à deux
  minutes à retrouver sa brique ; arrêter le second nœud avant coupe le volume sur ce client (13,7 s d'`uploads`
  hors ligne). `lab_bascules.sh` attend donc 4 liaisons client-brique sur 4 avant l'essai suivant. Un troisième
  nœud arbitre lèverait la limite.
- **Erreurs 500 au retour d'un nœud Galera** (environ une requête sur trois pendant 26 à 60 s) :
  `option mysql-check` remet le nœud en service dès que MariaDB accepte les connexions, alors qu'il n'est `Synced`
  que 26 à 67 s plus tard. Correctif possible : un contrôle qui lit `wsrep_local_state`.
- **Requêtes perdues au retour d'un serveur web** (une sur deux pendant ~20 s) : `back_web` n'a qu'un contrôle de
  niveau 4, le port 80 s'ouvre avant que WordPress réponde. Correctif possible : `option httpchk`.
- **Détection d'une panne** : une requête sur deux perdue pendant 8 à 11 s, faute d'`option redispatch`.
- **Les serveurs web ne peuvent pas être sauvegardés par `vzdump`** tant que le volume est monté (voir plus bas).

## Pièges rencontrés

1. **Liste `gcomm://` fausse** : une adresse qui ne correspond à aucun nœud, et le nœud reste seul.
2. **Pare-feu Proxmox des conteneurs** : avec `policy_in: DROP`, la réplication ne passe pas. Règles précises, par
   rôle (`lab_fw.sh`) :
   - Galera : 4567, 4568 et 4444 entre les trois nœuds seulement ; 3306 depuis les HAProxy ;
   - HAProxy : 80 depuis le réseau des clients, 3306 depuis les deux serveurs web (WordPress passe par la VIP),
     VRRP entre les deux HAProxy ;
   - web : 80 depuis les HAProxy ;
   - GlusterFS : 24007 et la plage des briques, depuis les deux nœuds et les deux serveurs web.
3. **Dix secondes d'attente à chaque connexion** : le serveur DNS déclaré dans les conteneurs ne répondait pas, et
   MariaDB comme `sshd` font une résolution inverse. Mesure qui a mis sur la piste : `time getent hosts <adresse>`
   → 10,07 s. Correction : un `nameserver` joignable (`pct set <id> -nameserver <adresse>`).
4. **Conflit d'adresse** : un nœud portait une adresse déjà prise par un autre équipement du segment. Avant
   d'attribuer une adresse : `python3 arp_libre.py <interface> <adresse>` (`LIBRE`, ou `OCCUPEE par <mac>`).
5. **GlusterFS ne se voyait plus** (pairs `Disconnected`) : GlusterFS 11 donne à chaque brique un port au hasard
   entre 49152 et 60999. La plage est réduite à 49152–49160 dans `glusterd.vol`, ce qui permet une règle précise.
6. **MariaDB partait sans réseau** (`Network is unreachable`) et le montage `wpdata` échouait : dans ces
   conteneurs, `networking.service` (ifupdown2) n'est ordonné avant aucune cible réseau. `lab_ordre.sh` pose
   l'attente dans les unités concernées (un drop-in pour `mariadb`, `x-systemd.after` dans `fstab`).
7. **Sauvegarde bloquée 9 h 41 sur un serveur web.** Pour sauvegarder un conteneur, `vzdump` le gèle puis
   synchronise ses systèmes de fichiers ; or le montage GlusterFS est un montage FUSE servi par un processus **du
   conteneur lui-même**, gelé avec lui : la synchronisation n'aboutit jamais. Vérification : sur le conteneur
   gelé, `sync -f` du montage reste bloqué ; non gelé, il rend en 0,02 s. Le mode `snapshot` passe par le même
   gel. Les deux serveurs web sont donc exclus de la sauvegarde — leur contenu utile est ailleurs : la base dans
   Galera, les médias dans GlusterFS. En cas de blocage, dégeler le conteneur et la tâche reprend :
   `echo 0 > /sys/fs/cgroup/lxc/<id>/ns/cgroup.freeze`.
8. **Supervision** : un conteneur LXC lit la charge de l'hyperviseur, pas la sienne. Un seuil de charge par cœur
   réglé pour une machine seule se déclenche à tort.

## Essais

```bash
./tests/essai.sh
```

Sans maquette : syntaxe des scripts, refus de tourner sans configuration, pose et contrôle des 18 règles de
pare-feu dans un dossier jetable (ni doublon, ni écriture en mode `controle`), dépouillement d'un journal de sonde
fabriqué. 27 contrôles.

Ce qui a été vérifié sur une vraie maquette avec les scripts de ce dépôt : `lab_start.sh etat`,
`lab_bascules.sh sain` et `lab_fw.sh controle` (trois lectures). Les mesures du tableau viennent des scripts
d'origine, à numéros de conteneurs et adresses fixes ; leur version à fichier de configuration publiée ici n'a pas
rejoué `start`, `stop`, les bascules, `lab_ordre.sh` ni `sonde_client.sh`. Commencer par `etat` et `sain`.

## Limites du dépôt

- Proxmox VE et conteneurs LXC seulement (`pct`) ; écrit pour Debian 13 dans les conteneurs.
- Le nom du volume (`wpdata`) et l'interface des conteneurs (`eth0`) sont fixes dans les scripts.
- Une maquette : mots de passe d'exemple à changer, HTTP sans TLS, page de statistiques HAProxy ouverte sur le
  segment. Ce n'est pas une base de production.
- Textes et messages en français.

## Licence

MIT — voir [`LICENSE`](LICENSE).
