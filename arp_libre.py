#!/usr/bin/env python3
"""Sonde ARP (RFC 5227) : l'adresse est-elle deja utilisee sur le segment ? Usage : arp_libre.py <interface> <adresse>
Sortie : LIBRE (code 0) ou OCCUPEE par <mac> (code 1). N'attribue aucune adresse : l'emetteur annonce 0.0.0.0."""
import socket, struct, sys, time, select
ifn, cible = sys.argv[1], sys.argv[2]
s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x0806))
s.bind((ifn, 0))
mac = s.getsockname()[4]
tip = socket.inet_aton(cible)
trame = b"\xff" * 6 + mac + struct.pack("!H", 0x0806) + struct.pack("!HHBBH", 1, 0x0800, 6, 4, 1) + mac + b"\x00" * 4 + b"\x00" * 6 + tip
fin = time.time() + 3.0
envoi = 0
while time.time() < fin:
    if time.time() >= envoi:
        s.send(trame); envoi = time.time() + 1.0
    r, _, _ = select.select([s], [], [], 0.2)
    if not r:
        continue
    p = s.recv(1500)
    if len(p) >= 42 and p[12:14] == b"\x08\x06" and p[28:32] == tip and p[22:28] != mac:
        print("OCCUPEE par", ":".join("%02x" % b for b in p[22:28])); sys.exit(1)
print("LIBRE"); sys.exit(0)
