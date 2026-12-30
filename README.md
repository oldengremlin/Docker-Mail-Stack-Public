**English** · [Українська](README.uk.md)

# Docker Mail Stack

A complete mail server in Docker Compose: Postfix, Dovecot, MariaDB,
Roundcube, SpamAssassin, ClamAV, OpenDKIM, OpenDMARC, Postgrey and
Let's Encrypt, driven by a single command, `mailctl`.

One host can run several independent **groups**. A group is a full mail
server of its own, with its own address, database, users, filters and
webmail. It can serve one domain or many.

**What you get**

- SMTP on 25, 587 (STARTTLS) and 465 (TLS); POP3, IMAP and ManageSieve
- Webmail with filters, password change and a "Junk" button that trains
  the spam filter for that user
- Viruses rejected with `550` during the SMTP session, spam marked in the
  headers (or filed into Junk)
- DKIM signing with keys generated for you, DMARC and SPF checks, and
  aggregate DMARC reports to other domains if you want to send them
- Greylisting, postscreen, per-client rate limits, temporary blocks with
  an expiry time, recipient-domain blocklists
- Backup MX for other domains, aliases, sender rewriting, quotas, an
  "All Mail" folder
- Certificates issued and renewed over HTTP-01 or DNS-01 (Cloudflare)
- `mailctl health`, which checks that every part really answers rather
  than that its container is running

> The output of `mailctl` and the comments in the code are in Ukrainian.
> A [short glossary](#reading-the-output-of-mailctl) is below.

**Contents:**
[Requirements](#requirements) ·
[Quick start](#quick-start) ·
[Network layouts](#network-layouts) ·
[Certificates](#certificates) ·
[Daily work](#daily-work) ·
[Settings](#settings) ·
[Troubleshooting](#troubleshooting) ·
[Maintenance](#maintenance) ·
[How it works](#how-it-works) ·
[Your own program for incoming mail](#your-own-program-for-incoming-mail) ·
[Limits](#limits)

## Requirements

**Check these three things first.** No configuration can replace them.

1. **Outgoing port 25 is open.** Many cloud providers block it. Test from
   the future mail host; it must print a `220` line:

   ```bash
   timeout 10 bash -c 'head -1 < /dev/tcp/gmail-smtp-in.l.google.com/25'
   ```

2. **You can set reverse DNS (PTR) for the address**, usually in the
   provider's control panel. It must equal the server name, for example
   `mail.example.org`. Without it large providers distrust your mail.
3. **You can edit the DNS of your domain.**

**Host**

- Linux with Docker Engine 28 or newer and Compose v2.33.1 or newer
  (`gw_priority` is used)
- About 4 GB of RAM for the first group and 2 GB for each further one:
  ClamAV alone keeps more than 1 GB of signatures in memory per group
- About 10 GB of disk for the images and signatures, plus the mail
- Perl, two of its modules, and OpenSSL:

  ```bash
  sudo apt install perl libdbi-perl libdbd-mariadb-perl openssl iproute2 dnsutils
  ```

  On Ubuntu 24.04 the MariaDB driver is not packaged; install
  `libdbd-mysql-perl` instead, which works as well.
- Your user in the `docker` group. `mailctl netns` also needs `sudo`.

A resolver of its own (`unbound`, for example) is strongly recommended:
[DNS blocklists do not answer public resolvers](#spam-filtering-and-your-resolver).

## Quick start

The example sets up `example.org` on a typical VPS with **one public
address**, `198.51.100.10`. For several addresses or NAT, take step 2
from [Network layouts](#network-layouts); everything else is the same.

### 1. Get the code and build the images

```bash
git clone https://github.com/oldengremlin/Docker-Mail-Stack-Public.git
cd Docker-Mail-Stack-Public
./mailctl build
```

Once per host; it takes several minutes.

### 2. Describe the network

`host.json` describes the host. The group gets an address in a private
Docker network, and the host forwards the mail ports to it.

```bash
cat > host.json <<'JSON'
{
  "proxy": { "bind": "198.51.100.10" },
  "networks": {
    "public": {
      "driver":  "bridge",
      "subnet":  "172.30.0.0/24",
      "gateway": "172.30.0.1"
    }
  }
}
JSON
./mailctl net up
```

`proxy.bind` is your public address, as shown by `ip -4 addr`. nginx will
publish the webmail on it.

Forward the mail ports from the public address to the group address, here
`172.30.0.10`:

```bash
sudo tee /etc/systemd/system/mailstack-dnat.service >/dev/null <<'UNIT'
[Unit]
Description=Forward mail ports to the mail group
After=docker.service
Requires=docker.service
PartOf=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
Environment=PUB=198.51.100.10 GRP=172.30.0.10 PORTS=25,465,587,110,995,143,993,4190
ExecStart=/usr/sbin/iptables -t nat -I PREROUTING -d ${PUB} -p tcp -m multiport --dports ${PORTS} -j DNAT --to-destination ${GRP}
ExecStart=/usr/sbin/iptables -I DOCKER-USER -d ${GRP} -p tcp -m multiport --dports ${PORTS} -j ACCEPT
ExecStop=/usr/sbin/iptables -t nat -D PREROUTING -d ${PUB} -p tcp -m multiport --dports ${PORTS} -j DNAT --to-destination ${GRP}
ExecStop=/usr/sbin/iptables -D DOCKER-USER -d ${GRP} -p tcp -m multiport --dports ${PORTS} -j ACCEPT

[Install]
WantedBy=multi-user.target
UNIT
sudo systemctl daemon-reload
sudo systemctl enable --now mailstack-dnat
```

Client addresses are preserved, which the filters depend on. If the
provider has its own firewall, open the same ports there, plus 80 and 443.

### 3. Create the group

```bash
cp -r groups/sample.domain.group groups/example.org
cp groups/example.org/group.env.example groups/example.org/group.env
chmod 600 groups/example.org/group.env

# generate all passwords
for v in MYSQL_ROOT_PASSWORD MYSQL_MAIL_PASSWORD SA_DB_PASSWORD ROUNDCUBE_DB_PASSWORD; do
  sed -i "s|^$v=.*|$v=$(openssl rand -hex 16)|" groups/example.org/group.env
done
sed -i "s|^ROUNDCUBE_DES_KEY=.*|ROUNDCUBE_DES_KEY=$(openssl rand -hex 12)|" groups/example.org/group.env

$EDITOR groups/example.org/group.env
```

Set these lines:

```ini
GROUP_CONFIG_DIR=../groups/example.org
GROUP_NAME=example
MAIL_HOSTNAME=mail.example.org
POSTMASTER_ADDRESS=postmaster@example.org
ADDRESSES=public:172.30.0.10
WEBMAIL_FQDN=webmail.example.org
```

`MAIL_HOSTNAME` is the name of the **server**, not the domain. It goes
into PTR, the certificate and your users' mail clients.

```bash
./mailctl check example.org      # validates, starts nothing
```

### 4. Start it

```bash
./mailctl db-schema example.org       # must come BEFORE the first "up"
./mailctl up        example.org
./mailctl health    example.org --wait=600
```

The first start takes a few minutes: MariaDB initialises itself and ClamAV
downloads its signatures. `up` may therefore end with a complaint about
`clamav:7357`; `health --wait` waits until it is ready.

### 5. Add the domain and the first mailbox

```bash
./mailctl domain add example.org example.org
./mailctl reload     example.org opendkim          # creates the DKIM key
./mailctl user   add example.org alice@example.org --random
./mailctl alias  add example.org postmaster@example.org alice@example.org
```

In every command the first argument is the **group** (the directory name
in `groups/`). `--random` prints the new password once.

### 6. Publish DNS

```bash
./mailctl dns example.org
```

prints all the records, ready to copy. With this layout **replace the
group address in the `A` and PTR lines with your public address**;
everything else is correct as printed.

| Record | Example | When |
|---|---|---|
| `A mail.example.org` | `198.51.100.10` | now |
| `A webmail.example.org` | `198.51.100.10` | now |
| PTR of the address | `mail.example.org` | now, at your provider |
| `TXT mail.example.org` | SPF of the host name | now |
| `TXT example.org` | SPF | now |
| `TXT <selector>._domainkey.example.org` | DKIM key | now |
| `TXT _dmarc.example.org` | `v=DMARC1; p=none; …` | now |
| `MX example.org` | `10 mail.example.org.` | **last**, after testing |

### 7. Webmail and certificates

```bash
./mailctl proxy attach example.org       # also writes the nginx vhost
./mailctl proxy up
./mailctl certs example.org --proxy      # certificate of the webmail
```

The certificate of the mail server is checked by Let's Encrypt on port 80
of `mail.example.org`. With a single address that port belongs to nginx,
so let nginx pass the challenge on. `172.28.10` is `INTERNAL_PREFIX`:

```bash
cat > _proxy/nginx-config/conf.d/example-acme.conf <<'NGINX'
server {
    listen 80;
    server_name mail.example.org;
    location /.well-known/acme-challenge/ { proxy_pass http://172.28.10.10:80; }
    location / { return 404; }
}
NGINX
./mailctl proxy reload
./mailctl certs example.org --dry-run && ./mailctl certs example.org
```

Until this step the group uses a self-signed certificate: mail flows, but
clients warn about it, and **webmail cannot log in**, because it verifies
the certificate of the mail server.

### 8. Test

```bash
./mailctl health example.org
```

Then sign in at `https://webmail.example.org`, write to an account at a
large provider and check that it shows `spf=pass`, `dkim=pass` and
`dmarc=pass`. When all of that works, publish the MX record.

**Mail client settings**

| | Server | Port | Security |
|---|---|---|---|
| IMAP | `mail.example.org` | 993 / 143 | TLS / STARTTLS |
| POP3 | `mail.example.org` | 995 / 110 | TLS / STARTTLS |
| SMTP | `mail.example.org` | 465 / 587 | TLS / STARTTLS |

The user name is the full address, and the authentication method is
"normal password". Encrypted-password methods such as CRAM-MD5 are not
offered.

### 9. Put renewal on a timer

```cron
# crontab -e, of a user in the docker group
17 4 * * *  cd /opt/Docker-Mail-Stack-Public && ./mailctl certs && ./mailctl certs --proxy
```

It does nothing until a certificate is close to expiry.

## Network layouts

Mail wants one stable address that both receives and sends, because
reverse DNS and SPF describe it. `host.json` describes the networks of the
host, and `ADDRESSES` in `group.env` takes addresses from them.

| | One public address | Routed block | Behind a router |
|---|---|---|---|
| `driver` | `bridge` | `ipvlan`, mode `l3` | `ipvlan`, mode `l3`, or `bridge` |
| Group address | private, DNAT on the host | public, directly on the container | private, DNAT on the router |
| Groups per host | one, unless you add addresses | one per address | one per public address |
| Certificate of the mail server | through nginx, or DNS-01 | HTTP-01 works as is | usually DNS-01 |
| `A` and PTR point to | the host | the group | the router |

### One public address

This is the [quick start](#quick-start). A second public address on the
same host allows a second group: another `172.30.0.x` address and a second
copy of the unit with its own `PUB` and `GRP`.

### A block routed to the host

The cleanest layout: every group has a real public address, with no NAT
and no published ports.

```json
{
  "proxy": { "bind": "198.51.100.10" },
  "networks": {
    "public": {
      "driver": "ipvlan", "mode": "l3", "iface": "eno1",
      "subnet": "203.0.113.80/28", "gateway": "203.0.113.81"
    }
  }
}
```

```ini
ADDRESSES=public:203.0.113.82
```

- `subnet` is the block routed to the host, not the link network.
- The host has to forward packets: `net.ipv4.ip_forward=1`.
- **The host itself cannot reach the group addresses.** That is how
  ipvlan works, not a fault. Test from another machine, or with
  `./mailctl netns example.org`.
- `WEBMAIL_FQDN` still points to the host address (`proxy.bind`).

If the provider only gives extra addresses on the same segment instead of
routing them, use `ipvlan` with mode `l2`, or `macvlan`. Many providers
filter unknown MAC addresses, which rules `macvlan` out.

### Behind a router

The group gets a private address, and the router holds the public one.

```json
{
  "proxy": { "bind": "192.168.0.10" },
  "networks": {
    "mail": {
      "driver": "ipvlan", "mode": "l3", "iface": "ens192",
      "subnet": "192.168.8.0/24", "gateway": "192.168.8.1"
    }
  }
}
```

```ini
ADDRESSES=mail:192.168.8.10
```

The router needs four things: a route to the group network through the
host, the mail ports forwarded to the **group**, 80 and 443 forwarded to
the **host**, and outgoing mail leaving from the public address. On a
MikroTik (RouterOS 7), with `198.51.100.40` as the public address:

```
/ip route
add dst-address=192.168.8.0/24 gateway=192.168.0.10

/ip firewall nat
add chain=dstnat dst-address=198.51.100.40 protocol=tcp \
    dst-port=25,465,587,110,995,143,993,4190 \
    action=dst-nat to-addresses=192.168.8.10 comment="mail group"
add chain=dstnat dst-address=198.51.100.40 protocol=tcp dst-port=80,443 \
    action=dst-nat to-addresses=192.168.0.10 comment="webmail"
add chain=srcnat src-address=192.168.8.0/24 out-interface-list=WAN \
    action=src-nat to-addresses=198.51.100.40 comment="mail group out"

/ip dns static
add name=mail.example.org    address=192.168.8.10
add name=webmail.example.org address=192.168.0.10
```

Adapt it to your router: the `srcnat` rule goes above the general
masquerade rule, and the `forward` chain must allow the forwarded
connections.

- **Do not masquerade incoming connections.** The server must see the real
  client addresses; otherwise every filter that works by address sees
  only the router.
- **DNS**: `A` and PTR describe the router's public address, so replace
  the group address in the first two lines printed by `mailctl dns`. SPF,
  DKIM and DMARC are correct as printed.
- **Inside the LAN** the names must resolve to the private addresses,
  hence the static records. Without them, local clients connect to the
  router itself and are refused.
- **Ports 80 and 443 already taken** by another server behind the same
  router? Use [DNS-01](#certificates) for both certificates and publish
  the webmail on another external port.
- **Give the host and the group clearly different addresses.**
  `192.168.0.10` and `192.168.8.10` are easy to confuse in router rules.
- If the router forwards DNS to a public resolver, read
  [Spam filtering and your resolver](#spam-filtering-and-your-resolver).

### A second address in an office network

Local clients can reach the server without leaving the office:

```ini
ADDRESSES=public:203.0.113.82,office:192.168.50.10
PRIMARY_NET=public
```

`office` is a `macvlan` network, as in `host.json.example`. `PRIMARY_NET`
is the network that outgoing mail uses. Make sure that nothing else in the
office uses the same address: with a duplicate, some clients silently talk
to the wrong machine.

## Certificates

```bash
./mailctl certs example.org               # mail server (MAIL_HOSTNAME)
./mailctl certs example.org --proxy       # webmail (WEBMAIL_FQDN)
./mailctl certs                           # renew all running groups
./mailctl certs example.org --dry-run     # rehearse, store nothing
./mailctl certs example.org --staging     # test CA
```

Services are reloaded only when a certificate really changed. Rehearse
first: Let's Encrypt limits failed attempts.

**HTTP-01** is the default. Port 80 of the name must reach the group (or
nginx, for the webmail).

**DNS-01 with Cloudflare** needs no open port, so it also works behind NAT
and before the `A` record points to this server:

```ini
# group.env
ACME_METHOD=dns-cloudflare
# and, if port 80 of the webmail is not reachable either:
WEBMAIL_ACME_METHOD=dns-cloudflare
```

```ini
# groups/example.org/acme.ini, mode 600; token with Zone:DNS:Edit
dns_cloudflare_api_token = ...
```

**The domain is hosted elsewhere?** You do not have to move it. Ask for
one permanent record that points into any zone you do have on Cloudflare,
and issue a token for that zone:

```
_acme-challenge.mail.example.org.  CNAME  mail-example.acme.your-zone.net.
```

## Daily work

The commands below take the group as the first argument.

### Domains and mailboxes

```bash
./mailctl domain add  example.org example.net       # one more domain
./mailctl reload      example.org opendkim          # its DKIM key
./mailctl dns         example.org                   # its DNS records
./mailctl domain list example.org

./mailctl user add     example.org bob@example.org --random
./mailctl user passwd  example.org bob@example.org --random
./mailctl user list    example.org
./mailctl user disable example.org bob@example.org  # "enable" reverts it
./mailctl user del     example.org bob@example.org  # --purge removes the mail too
```

Without `--random` the password is asked for on the terminal or read from
standard input. There is no `--password=` option, because arguments are
visible in `ps`. Users can log in with the full address or with the short
login (the part before `@`, or `--login=NAME`).

### Aliases

```bash
./mailctl alias add  example.org info@example.org alice@example.org,bob@example.org
./mailctl alias add  example.org @example.org alice@example.org   # catch-all
./mailctl alias test example.org info@example.org
./mailctl alias del  example.org info@example.org --yes
```

`add` replaces the whole list of an existing alias and asks for
`--replace` to do it.

The command refuses an alias to an **external** address, because the
original sender would fail SPF at the destination. Create a mailbox and
add a redirect filter to it in the webmail instead: Dovecot then sends
the copy from that mailbox's own address.

### Blocking

```bash
# who may not send through or to us, for a limited time
./mailctl block add example.org 203.0.113.7       --for=3d --reason='spam'
./mailctl block add example.org user@example.net  --for=12h
./mailctl block list example.org

# which domains our users may not send to, permanently
./mailctl policy add    example.org casino.example --comment='complaint'
./mailctl policy import example.org --source=blocklist domains.txt
```

A block ends by itself. Networks can only be `/8`, `/16`, `/24` or `/32`.
`policy import` synchronises only the records of its own `--source`.

`block` covers SMTP. It does not stop password guessing over IMAP or POP3;
use a firewall or fail2ban for that.

### Quotas and cleaning up

```bash
./mailctl report  example.org --sort=size                     # one line per mailbox
./mailctl quota   example.org bob@example.org --set=10240 --yes  # 10 GiB
./mailctl retention example.org bob@example.org 365           # shows what would go
./mailctl retention example.org bob@example.org 365 --yes     # deletes mail older than a year
```

`QUOTA_DEFAULT` in `group.env` sets the limit for everyone, in MiB. When a
mailbox is full, senders get a temporary `452` and their servers retry, so
nothing is lost. Setting a limit below the current size stops delivery at
once; `--set` without `--yes` only shows the effect.

Mailboxes listed in a file `keep.txt` next to `mailctl`, one
`domain/localpart` per line, are never touched by `retention` or
`user del --purge`.

### Backup MX

```bash
./mailctl domain add example.org partner.example --type=RELAY
```

The group now accepts mail for `partner.example` and delivers it to that
domain's main server according to its MX records. In the partner's zone
add an MX with a **worse** priority that names exactly your
`MAIL_HOSTNAME`. Recipients are verified against the main server, so the
backup does not accept mail for addresses that do not exist.

### Rewriting senders of internal machines

Machines such as `root@node.lan` have no valid domain, and other servers
refuse their mail. Rewrite the address on the way out:

```bash
./mailctl generic add example.org @node.lan node@example.org
```

### Fetching mail from another server

If a mailbox is left on an old or a third-party server, the stack can
collect its mail. The messages enter through SMTP like any other mail, so
they pass the virus scanner, the spam filter, your rules and the quota.

```bash
./mailctl fetch add  example.org old --host=imap.example.net \
    --user=bob@example.net --to=bob@example.org
./mailctl fetch test example.org old    # checks login and TLS, takes nothing
./mailctl fetch run  example.org old
./mailctl fetch status example.org
```

`old` is a name of your choice. The password is asked for or read from
standard input, and is kept in `groups/<group>/fetch.json` (mode 600, not
in git). The default is IMAP with STARTTLS. Other options:

| Option | Meaning |
|---|---|
| `--proto=POP3` | POP3 instead of IMAP |
| `--ssl=wrapper` | TLS from the first byte (ports 993, 995) |
| `--folder=NAME` | another IMAP folder instead of `INBOX` |
| `--with-delete` | delete a message from the source once it is delivered |
| `--cert-name=NAME` | the name in the certificate, if it differs from `--host`; common on shared hosting |
| `--ciphers='DEFAULT:!DH'` | for old servers that fail with `dh key too small` |

Change one option later with `fetch set`; it does not ask for the
password.

What to expect:

- **Only unread mail is taken from IMAP**, and it is then marked as read.
  For a mailbox with years of read mail, run `fetch run … --all` **once**:
  without `--with-delete`, a second `--all` brings everything again.
- **What the stack refuses stays on the source.** A message with a virus is
  not delivered and is tried again on every run.
- **The spam filter sees the source server as the sender** and checks SPF
  against it. Put the address of that server into `SA_TRUSTED_NETWORKS`
  and reload `spamassassin`.
- **Sieve rules** on the original recipient must look at the `To:` header,
  because the envelope already names your mailbox:
  `address :is "to" "bob@example.net"`.

Run it from a timer, for example in cron:

```cron
*/15 * * * *  cd /opt/Docker-Mail-Stack-Public && ./mailctl fetch run example.org
```

`health` reports a failure when a source has had no successful run for a
week. Usually the password was changed or revoked on the other side.

### Aggregate DMARC reports

Reading reports about your own domains needs nothing but the `rua=`
address in DNS. To **send** reports to other domains:

1. In `group.env` set `DMARC_REPORTS=yes`, `DMARC_DB_PASSWORD`,
   `DMARC_REPORT_EMAIL`, `DMARC_REPORT_ORG` and `DMARC_IGNORE_MAILTO`
   (your own report addresses).
2. `./mailctl db-schema example.org --apply`
3. `./mailctl reload example.org opendmarc`
4. Add two timers, for example in cron:

   ```cron
   */5 * * * *  cd /opt/Docker-Mail-Stack-Public && ./mailctl dmarc import example.org
   40 0 * * *   cd /opt/Docker-Mail-Stack-Public && ./mailctl dmarc report example.org --send
   ```

`./mailctl dmarc report example.org` without `--send` is a dry run, and
`dmarc show` prints the reports before they leave.

## Settings

Everything about a group is in `groups/<group>/group.env`, and
`group.env.example` explains every line. The ones most often changed:

| Variable | Meaning | Default |
|---|---|---|
| `MYNETWORKS` | networks that may relay **without a password** | none |
| `CLEARTEXT_NETWORKS` | networks that may send the password without TLS | none |
| `GREYLIST` | delay the first message from an unknown sender | `yes` |
| `SPAM_TO_JUNK` | file spam into Junk for everyone | `no` |
| `SA_DNSBL` | use DNS blocklists | `yes` |
| `SA_TRUSTED_NETWORKS` | servers you [fetch](#fetching-mail-from-another-server) mail from, trusted in `Received` headers | none |
| `RECIPIENT_LIMIT` | recipients in one message | 25 |
| `QUOTA_DEFAULT` | mailbox limit in MiB, 0 = none | 0 |
| `VIRTUAL_ALL` | "All Mail" folder | `no` |
| `ANVIL` | per-client rate limits | `yes` |
| `OUTBOUND_ROUTES` | send mail through another node, by sender | none |

After a change run `./mailctl reload example.org`. `up` is not enough:
the services read their settings only when their container starts.

**Service configuration** is in `_configs/<service>/` and is shared by all
groups. To change it for one group only, put your own copy of the file
into `groups/<group>/<service>-config/`. From then on that group no longer
follows the shared file. `./mailctl config example.org postfix` prints the
effective configuration in a throw-away container, which also makes it a
safe way to test an edit before `reload`.

### Spam filtering and your resolver

Containers use the DNS resolver of the host. Spamhaus and other blocklists
refuse queries that come from public resolvers such as 8.8.8.8, and some
do so silently, so the lists seem to work and never match anything. Run a
recursive resolver of your own, or set `SA_DNSBL=no`.

With `unbound` on the host, point `/etc/resolv.conf` at a real address of
the host. Docker replaces `127.0.0.1` with `8.8.8.8` inside containers.
Allow the Docker networks in `access-control`, then `reload` the group.

A resolver of your own that **forwards** everything to another one is not
enough: the lists see the address of the other resolver. If your DNS must
go through a filtering resolver (national, corporate or your provider's),
see [The mail stack behind a filtering DNS](docs/filtering-dns.md).

## Troubleshooting

**Start with `./mailctl health example.org`.** It checks every port, SQL
map and process from the place where it is used. It does not check when
certificates expire. Then:

| Symptom | Look here |
|---|---|
| A container restarts in a loop | `./mailctl config <group> <service>` shows the line with the error |
| An edit has no effect | `./mailctl reload <group>` |
| Accepted (`250 queued`) but not in the inbox | `./mailctl sieve <group> <email>`: a filter moved it, or its folder does not exist |
| `Relay access denied` for your own domain | the domain is not in `./mailctl domain list <group>` |
| First message from someone is late | greylisting, about 20 seconds plus the sender's retry interval |
| "Wrong password" with a correct password | the client uses CRAM-MD5 or sends the password without TLS |
| A mailing reaches only some recipients | `RECIPIENT_LIMIT` |
| Webmail cannot connect to the server | the certificate of the mail server is self-signed or expired |
| Mail lands in spam at large providers | PTR, SPF, DKIM, DMARC: compare DNS with `./mailctl dns <group>` |
| Outgoing mail stays in the queue | port 25 is blocked by the provider |
| Cannot connect to a group address from the host | expected with ipvlan, see [above](#a-block-routed-to-the-host) |

Useful commands:

```bash
./mailctl logs example.org postfix --no-follow --since=1h
./mailctl headers  example.org alice@example.org         # headers of the last message
./mailctl lastauth example.org alice@example.org         # when, and from where
./mailctl debug postfix enable example.org 203.0.113.7   # full SMTP dialogue of one client
docker exec example-postfix postqueue -p                 # the queue
```

### Reading the output of mailctl

| Output | Meaning |
|---|---|
| `ok` | works |
| `ЗБІЙ` | failure |
| `увага`, `УВАГА` | warning |
| `--` | switched off or not applicable |
| `усе на місці` | everything is in place |
| `сухий прогін` | dry run: nothing was changed, repeat with `--yes` |
| `немає` | does not exist |
| `не заданий` | not set |
| `мусить бути` | must be |

`./mailctl` without arguments lists all commands.

## Maintenance

**Backups.** The stack does not make them. Save `host.json`, the
`groups/<group>/` directory, the volumes `<GROUP_NAME>_vmail-data` (mail)
and `<GROUP_NAME>_dkim-keys` (DKIM keys), and a database dump:

```bash
docker exec example-mysql sh -c \
  'exec mariadb-dump --all-databases -uroot -p"$MYSQL_ROOT_PASSWORD"' > example.sql
```

**Updates.**

```bash
git pull
./mailctl build
./mailctl reload example.org
./mailctl health example.org --wait
```

If `health` says that a table or a column is missing, it also prints the
`db-load` command with the right file from `_schemas/upgrade/`.

**Moving from another server.** Import the users with their existing
password hashes, each with its scheme in front, such as
`{SHA512-CRYPT}$6$…`, through `./mailctl db-load <group> users.sql`. Copy
the Maildirs to `/var/mail/<domain>/<localpart>` in the `vmail-data`
volume, keep their numeric owner and put it into `VMAIL_UID` and
`VMAIL_GID`. MD5 and DES hashes also need `AUTH_ALLOW_WEAK_SCHEMES=yes`.

**Stopping.** `./mailctl down example.org` keeps all data.
`down --volumes` deletes the mail and the database of the group.

## How it works

```mermaid
flowchart TB
    world(("Internet"))
    subgraph host["Host"]
      nginx["nginx<br>80 · 443 on the host address"]
      subgraph grp["Group: one Compose project"]
        subgraph ns["one network namespace, the group address"]
          postfix["postfix<br>25 · 465 · 587"]
          dovecot["dovecot<br>110 · 995 · 143 · 993 · 4190"]
        end
        rc["roundcube"]
        db[("mariadb")]
        milters["milters<br>opendkim · opendmarc<br>clamav · spamassassin"]
        grey["postgrey"]
      end
    end
    world --> postfix
    world --> dovecot
    world --> nginx --> rc --> dovecot
    rc --> postfix
    postfix --> grey
    postfix --> milters
    postfix --> db
    postfix -- LMTP --> dovecot
    dovecot --> db
    dovecot -. "learn spam / ham" .-> milters
```

An incoming message passes these checks, cheapest first:

1. **postscreen** waits six seconds before the greeting. Bots that talk
   first are refused.
2. **Restrictions**: valid recipient, blocklists, quota, your own networks
   and authenticated users, sender domain, backup MX, greylisting.
3. **Milters, during the session**: OpenDKIM, OpenDMARC, ClamAV (rejects),
   SpamAssassin (marks).
4. **Dovecot** delivers through LMTP and runs the user's Sieve filters.

Because decisions are made while the sender is still connected, the
server never accepts a message and then bounces it to a forged address.

If a milter is down, mail is delivered **unchecked** rather than refused.
That is a deliberate choice, and one more reason to run `health` from a
timer.

| Path | Contents |
|---|---|
| `mailctl` | the only entry point (Perl) |
| `host.json` | networks of this host; not in git |
| `groups/<group>/` | settings, passwords and overrides of a group; not in git |
| `_configs/` | service configuration shared by all groups |
| `_images/` | Dockerfiles and entrypoints |
| `_template/` | the Compose template every group is started from |
| `_schemas/` | database schema, and upgrades for running groups |
| `_proxy/` | the shared nginx for webmail |

Start groups only through `mailctl up`: part of the Compose configuration
is generated.

## Your own program for incoming mail

Sometimes mail to one address should be handled by a program: open a
ticket from a letter to `support@`, hand attachments to an accounting
system, notify a chat, tell senders that a person has left the company.
There is no ready-made feature for this, because the logic is different
everywhere, but the mechanism is already in place. The spam training
works the same way.

**1. The program** gets the message on standard input. A non-zero exit
code means failure. Save it as `_images/dovecot/hooks/ticket-hook`:

```sh
#!/bin/sh
exec curl -fsS --max-time 20 --data-binary @- \
     -H 'Content-Type: message/rfc822' https://tickets.example.org/inbound
```

**2. A Sieve script** limited to one address,
`_images/dovecot/hooks/ticket.sieve`:

```sieve
require ["envelope", "copy", "vnd.dovecot.pipe"];
if envelope :is "to" "support@example.org" {
    pipe :copy "ticket-hook";
}
```

`:copy` also keeps the message in the mailbox.

**3. Add both to the image**, in `_images/dovecot/Dockerfile` before
`COPY entrypoint.sh`:

```dockerfile
RUN apt-get update && apt-get install -y --no-install-recommends curl \
 && rm -rf /var/lib/apt/lists/*
COPY --chmod=0755 hooks/ticket-hook  /usr/share/dovecot-pigeonhole/sieve/
COPY --chmod=0644 hooks/ticket.sieve /etc/dovecot/sieve/
```

**4. Connect it** at the end of `_configs/dovecot/dovecot.conf`:

```
sieve_script ticket {
  type   = before
  driver = file
  path   = /etc/dovecot/sieve/ticket.sieve
}
```

**5. Apply:** `./mailctl build && ./mailctl reload example.org dovecot`

Good to know:

- If the program fails, the message is still delivered to the mailbox and
  the error is in `./mailctl logs example.org dovecot`.
- Only such global scripts may start programs. Users' own filters cannot.
- The shared configuration applies to all groups. For one group only, put
  the changed `dovecot.conf` into `groups/<group>/dovecot-config/`.
- A program that **answers** mail must use an empty envelope sender, set
  `Auto-Submitted: auto-replied`, and stay silent on automatic messages,
  mailing lists and bounces. Otherwise two autoresponders will write to
  each other forever.
- For a plain automatic reply you need no program: use the vacation filter
  in the webmail.

## Limits

- Groups on one shared `ipvlan` or `macvlan` network can reach each other
  directly, bypassing the firewall of the host.
- No ARC: a message forwarded to an external address may be refused if the
  original sender's domain has a strict DMARC policy.
- IPv6 is not covered by this guide and has not been tested.
- No built-in backups, and no command to move a group to another host.

## License

[GPL-2.0](LICENSE)
