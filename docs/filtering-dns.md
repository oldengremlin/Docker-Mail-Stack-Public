**English** · [Українська](filtering-dns.uk.md)

# The mail stack behind a filtering DNS

How to send all DNS of the mail host through a protective resolver
(national, corporate or run by your provider, one that replaces the
answers for malicious domains) and still keep DNS blocklists working.

**Who needs this:** only those whose DNS must go through such a resolver.
Otherwise a single recursive `unbound` is enough.

## The conflict

SpamAssassin queries block and allow lists (Spamhaus, SpamCop, URIBL,
dnswl) over DNS, and the lists limit whoever **asks**. They may refuse
queries from a shared resolver, and some do so silently: `NXDOMAIN` reads
as "this address is clean". So the DNSBL zones must be queried directly,
from your own address, and everything else through the filter.

One `unbound` cannot do both. A `forward-zone` for `.` covers everything,
and a single zone cannot be returned to recursion in the same instance
(tested with 1.19.2):

| Attempt | Result |
|---|---|
| `forward-zone` for a DNSBL zone without addresses | `SERVFAIL` |
| the same with `forward-first: yes` | the query **silently** goes to the filter |

Hence two instances.

| From | To |
|---|---|
| host and containers | `unbound` :53 → filter |
| DNSBL zones | `unbound` :53 → `unbound-dnsbl` 127.0.0.1:5335 → authoritative servers |
| a container that asks a foreign DNS server directly | `nftables` on the host → `unbound` :53 |

## Addresses in the example

All of them are made up; replace them with yours.

| Address | What it is |
|---|---|
| `203.0.113.53`, `203.0.113.54` | the filtering resolvers |
| `203.0.113.99` | the address the filter returns for a malicious domain (sinkhole) |
| `198.51.100.40` | your public address |
| `192.168.0.1`, `192.168.0.10` | router, mail host |
| `192.168.8.0/24` | ipvlan network with the address of the group |
| `10.10.10.0/24` | `INTERNAL_PREFIX` of the group |

## 1. The second instance: direct recursion

Keep this file **outside** `unbound.conf.d/`, or the main instance will
load it.

```
# /etc/unbound/unbound-dnsbl.conf
server:
    interface: 127.0.0.1
    port: 5335
    access-control: 127.0.0.0/8 allow
    do-ip6: no
    module-config: "iterator"
    hide-identity: yes
    hide-version: yes

remote-control:
    control-enable: no
```

```ini
# /etc/systemd/system/unbound-dnsbl.service
[Unit]
Description=Unbound: direct recursion for DNSBL
Wants=network-online.target
After=network-online.target
Before=unbound.service

[Service]
ExecStart=/usr/sbin/unbound -d -p -c /etc/unbound/unbound-dnsbl.conf
Restart=on-failure

[Install]
WantedBy=multi-user.target
```

```bash
# on the mail host
apt install unbound
systemctl disable --now unbound-resolvconf.service   # it would write 127.0.0.1
systemctl daemon-reload && systemctl enable --now unbound-dnsbl
```

## 2. Which zones to exempt

Take them from the rules of the installed SpamAssassin, not from memory:

```bash
# on the mail host
docker exec example-spamassassin sh -c "grep -rhE \
    '^[^#]*(check_rbl|urirhssub|urirhsbl|urinsrhs|uridnssub|uridnsbl[[:space:]])' \
    /var/lib/spamassassin /usr/share/spamassassin 2>/dev/null" \
  | grep -oE '([a-z0-9-]+\.)+[a-z]{2,}' | sort -u
```

Expect about fifteen names such as `zen.spamhaus.org`. If you get
hundreds, `gmail.com` among them, the pattern has caught
`uridnsbl_skip_domain`, the list of domains SpamAssassin does **not**
check. Do not exempt those: they would bypass the filter.

## 3. The main instance

```
# /etc/unbound/unbound.conf.d/mailstack.conf
server:
    interface: 0.0.0.0
    access-control: 0.0.0.0/0 refuse
    access-control: 127.0.0.0/8 allow
    access-control: 172.16.0.0/12 allow      # default Docker networks
    access-control: 10.10.10.0/24 allow      # INTERNAL_PREFIX of the group
    access-control: 192.168.8.0/24 allow     # network of the group
    hide-identity: yes
    hide-version: yes
```

The second file is generated from the list of zones, because each zone
needs two entries:

```bash
# on the mail host
ZONES="spamhaus.org spamcop.net uribl.com surbl.org dnswl.org mailspike.net
surriel.com senderscore.com habeas.com bondedsender.org isipp.com
support-intelligence.net"
{
  printf 'server:\n    do-not-query-localhost: no\n    val-permissive-mode: yes\n'
  for z in $ZONES; do printf '    domain-insecure: "%s"\n' "$z"; done
  printf '\nforward-zone:\n    name: "."\n'
  printf '    forward-addr: %s\n' 203.0.113.53 203.0.113.54
  for z in $ZONES; do
    printf '\nforward-zone:\n    name: "%s"\n    forward-addr: 127.0.0.1@5335\n' "$z"
  done
} > /etc/unbound/unbound.conf.d/filter.conf
unbound-checkconf && systemctl restart unbound
```

- **`do-not-query-localhost: no`**: without it `unbound` does not contact
  `127.0.0.1@5335`.
- **`val-permissive-mode: yes`**: a replaced answer has no valid DNSSEC
  signature, and strict validation returns `SERVFAIL` instead of the
  sinkhole address. The price: an answer with a bad signature also reaches
  the client, only without the `AD` flag.
- **Do not enable `forward-first`**: if the filter failed, queries would
  bypass it.

## 4. Containers

```bash
# on the mail host
echo 'nameserver 192.168.0.10' > /etc/resolv.conf
./mailctl reload example.net
```

It must be a real address of the host: Docker replaces `127.0.0.1` with
`8.8.8.8` inside containers. A container remembers the resolver when it is
**created**, hence `reload` and not `restart`.

**Bypassing the filter.** A container on a bridge network that asks
`8.8.8.8` directly leaves with the address of the host. If the router
exempts the host (step 5), the container benefits from that too. A rule on
the host closes the gap:

```
# /etc/nftables-container-dns.nft
table ip container_dns
delete table ip container_dns
table ip container_dns {
    chain prerouting {
        type nat hook prerouting priority dstnat - 10; policy accept;
        ip saddr { 10.10.10.0/24, 172.16.0.0/12 } fib daddr type != local meta l4proto { tcp, udp } th dport 53 counter redirect to :53
    }
}
```

```ini
# /etc/systemd/system/container-dns.service
[Unit]
Description=Redirect container DNS to local unbound
After=nftables.service docker.service
PartOf=nftables.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f /etc/nftables-container-dns.nft
ExecStop=/usr/sbin/nft delete table ip container_dns

[Install]
WantedBy=multi-user.target
```

```bash
# on the mail host
systemctl daemon-reload && systemctl enable --now container-dns
```

Do not put this into `/etc/nftables.conf`: the default file starts with
`flush ruleset` and would erase the rules of Docker on reload. An ipvlan
network does not need the rule, because the router sees the real addresses
of the containers.

## 5. The router

If the router redirects all of port 53 to itself, it also catches the
queries of `unbound-dnsbl` to the authoritative servers, and recursion
silently stops being direct. The mail host needs an exemption, for port 53
only. On a MikroTik:

```
/ip dns set servers=203.0.113.53,203.0.113.54 use-doh-server="" verify-doh-cert=no
/ip dhcp-client set [find interface=ether1] use-peer-dns=no
/ip dns cache flush

/ip firewall address-list
add list=DNS-EXEMPT address=192.168.0.10 comment="mail host: DNSBL recursion"

/ip firewall nat
add chain=dstnat action=redirect to-ports=53 protocol=udp dst-port=53 \
    dst-address-type=!local in-interface-list=LAN src-address-list=!DNS-EXEMPT
add chain=dstnat action=redirect to-ports=53 protocol=tcp dst-port=53 \
    dst-address-type=!local in-interface-list=LAN src-address-list=!DNS-EXEMPT
```

- `use-doh-server` must be empty: while it is set, RouterOS ignores
  `servers`.
- Remove older redirect rules without the exemption: the first match wins.
- If the router also blocks DNS in `forward`, add the exemption there as
  well, for UDP and TCP 53.

## 6. Checking

A correct answer from Spamhaus **does not prove** that recursion is
direct: the same answer can arrive through the filter. The first two
commands do prove it.

```bash
# on the mail host
dig +short TXT o-o.myaddr.l.google.com @127.0.0.1 -p 5335   # your public address: 198.51.100.40
dig +norec . SOA @198.41.0.4 | grep flags                   # the flags include aa
dig +short 2.0.0.127.zen.spamhaus.org @127.0.0.1            # 127.0.0.2, .4, .10
dig +short <filter-test-domain> @127.0.0.1              # the sinkhole address
systemctl is-active unbound unbound-dnsbl container-dns     # active three times
```

The operator of the resolver can tell you a `<filter-test-domain>`. The
same domain shows whether containers can bypass the filter, even when they
ask a foreign DNS server:

```bash
# on the mail host
docker exec example-spamassassin getent ahostsv4 2.0.0.127.zen.spamhaus.org
docker run --rm --network example_internal alpine nslookup <filter-test-domain> 8.8.8.8   # sinkhole
```

The final proof is in the headers of a message from a large sender:
`RCVD_IN_DNSWL_*` without the suffix `_BLOCKED`
(`./mailctl headers example.net ivan@example.net`).

## Also consider

- **SpamAssassin resolves domains found in spam.** To the operator of the
  filter this looks like an infected machine on your network. Tell them
  that this address is a mail server.
- **The filter becomes part of your mail.** While it is unavailable, the
  MX records of recipients do not resolve and outgoing mail waits in the
  queue. That is why there are two addresses.
