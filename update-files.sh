#!/bin/sh

wget https://www.internic.net/domain/named.root -O files/unbound/root.hints
wget https://www.internic.net/domain/root.zone -O files/unbound/zones/root.zone
wget https://www.internic.net/domain/root-servers.net.zone -O files/unbound/zones/root-servers.net.zone
wget https://www.internic.net/domain/arpa.zone -O files/unbound/zones/arpa.zone
wget https://www.internic.net/domain/in-addr.arpa.zone -O files/unbound/zones/in-addr.arpa.zone
wget https://www.internic.net/domain/ip6.arpa.zone -O files/unbound/zones/ip6.arpa.zone

