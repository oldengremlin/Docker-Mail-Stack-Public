[English](filtering-dns.md) · **Українська**

# Поштовий стек за фільтрувальним DNS

Як пустити весь DNS поштового хоста через захисний резолвер
(національний, корпоративний чи провайдерський, який підміняє відповіді
для шкідливих доменів) і не втратити при цьому DNSBL.

**Кому це потрібно:** лише тим, чий DNS мусить іти через такий резолвер.
Якщо вимоги немає, досить одного рекурсивного `unbound`.

## У чому конфлікт

SpamAssassin питає чорні й білі списки (Spamhaus, SpamCop, URIBL, dnswl)
через DNS, а списки обмежують того, хто **запитує**. Запити зі спільного
резолвера вони можуть відкидати, і частина робить це мовчки: `NXDOMAIN`
читається як «адреса чиста». Отже зони DNSBL мають іти напряму, з вашої
власної адреси, а решта — через фільтр.

Один `unbound` так не вміє. `forward-zone` для `.` охоплює все, а
повернути окрему зону до рекурсії в тому самому екземплярі не виходить
(перевірено на 1.19.2):

| Спроба | Результат |
|---|---|
| `forward-zone` для зони DNSBL без адрес | `SERVFAIL` |
| те саме з `forward-first: yes` | запит **мовчки** йде на фільтр |

Тому екземплярів два.

| Звідки | Куди |
|---|---|
| хост і контейнери | `unbound` :53 → фільтр |
| зони DNSBL | `unbound` :53 → `unbound-dnsbl` 127.0.0.1:5335 → авторитативні сервери |
| контейнер, що питає чужий DNS напряму | `nftables` хоста → `unbound` :53 |

## Адреси в прикладі

Усі вигадані, замініть на свої.

| Адреса | Що це |
|---|---|
| `203.0.113.53`, `203.0.113.54` | фільтрувальні резолвери |
| `203.0.113.99` | адреса, яку фільтр віддає замість шкідливого домену (сінкхол) |
| `198.51.100.40` | ваша зовнішня адреса |
| `192.168.0.1`, `192.168.0.10` | роутер, поштовий хост |
| `192.168.8.0/24` | мережа ipvlan з адресою групи |
| `10.10.10.0/24` | `INTERNAL_PREFIX` групи |

## 1. Допоміжний екземпляр: пряма рекурсія

Файл лежить **поза** `unbound.conf.d/`, інакше його підхопить основний.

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
# [поштовий хост]
apt install unbound
systemctl disable --now unbound-resolvconf.service   # інакше впише 127.0.0.1
systemctl daemon-reload && systemctl enable --now unbound-dnsbl
```

## 2. Які зони виносити

Брати з правил встановленого SpamAssassin, а не з пам'яті:

```bash
# [поштовий хост]
docker exec example-spamassassin sh -c "grep -rhE \
    '^[^#]*(check_rbl|urirhssub|urirhsbl|urinsrhs|uridnssub|uridnsbl[[:space:]])' \
    /var/lib/spamassassin /usr/share/spamassassin 2>/dev/null" \
  | grep -oE '([a-z0-9-]+\.)+[a-z]{2,}' | sort -u
```

Має вийти півтора десятка імен на кшталт `zen.spamhaus.org`. Якщо їх
сотні й серед них `gmail.com`, патерн зловив `uridnsbl_skip_domain` —
перелік доменів, які SpamAssassin **не** перевіряє. Виносити їх не
можна: вони пішли б повз фільтр.

## 3. Основний екземпляр

```
# /etc/unbound/unbound.conf.d/mailstack.conf
server:
    interface: 0.0.0.0
    access-control: 0.0.0.0/0 refuse
    access-control: 127.0.0.0/8 allow
    access-control: 172.16.0.0/12 allow      # типові мережі Docker
    access-control: 10.10.10.0/24 allow      # INTERNAL_PREFIX групи
    access-control: 192.168.8.0/24 allow     # мережа групи
    hide-identity: yes
    hide-version: yes
```

Другий файл генерується зі списку зон, бо для кожної потрібні два записи:

```bash
# [поштовий хост]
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

- **`do-not-query-localhost: no`** — без нього `unbound` не звертається
  до `127.0.0.1@5335`.
- **`val-permissive-mode: yes`** — підмінена відповідь не має чинного
  підпису DNSSEC, і сувора перевірка віддає `SERVFAIL` замість адреси
  сінкхола. Ціна: відповідь із хибним підписом теж дійде до клієнта,
  лише без прапорця `AD`.
- **`forward-first` не вмикати:** за збою фільтра запити пішли б в обхід.

## 4. Контейнери

```bash
# [поштовий хост]
echo 'nameserver 192.168.0.10' > /etc/resolv.conf
./mailctl reload example.net
```

Адреса мусить бути справжньою адресою хоста: `127.0.0.1` Docker
всередині контейнерів замінює на `8.8.8.8`. Резолвер контейнер
запам'ятовує при **створенні**, тому `reload`, а не `restart`.

**Обхід фільтра.** Контейнер у bridge-мережі, який запитає `8.8.8.8`
напряму, виходить з адреси хоста. Якщо хост на роутері у винятку (крок
5), винятком користується й контейнер. Закриває це правило на хості:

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
# [поштовий хост]
systemctl daemon-reload && systemctl enable --now container-dns
```

У `/etc/nftables.conf` це не вносити: типовий файл починається з
`flush ruleset` і при перезавантаженні стер би правила Docker. Мережі
ipvlan правило не потрібне, бо роутер бачить справжні адреси контейнерів.

## 5. Роутер

Якщо роутер завертає весь порт 53 на себе, він перехопить і запити
`unbound-dnsbl` до авторитативних серверів. Рекурсія тоді мовчки
перестає бути прямою. Поштовому хосту потрібен виняток, і лише на порт
53. Для MikroTik:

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

- `use-doh-server` мусить бути порожнім: поки він заданий, RouterOS
  ігнорує `servers`.
- Старі правила redirect без винятку треба прибрати: спрацьовує перше.
- Якщо роутер ще й блокує DNS у `forward`, виняток потрібен і там, для
  UDP і TCP 53.

## 6. Перевірка

Правильна відповідь Spamhaus **не доводить**, що рекурсія пряма: така
сама приходить і через фільтр. Доводять перші дві команди.

```bash
# [поштовий хост]
dig +short TXT o-o.myaddr.l.google.com @127.0.0.1 -p 5335   # ваша зовнішня адреса: 198.51.100.40
dig +norec . SOA @198.41.0.4 | grep flags                   # серед прапорців є aa
dig +short 2.0.0.127.zen.spamhaus.org @127.0.0.1            # 127.0.0.2, .4, .10
dig +short <тестовий-домен-фільтра> @127.0.0.1              # адреса сінкхола
systemctl is-active unbound unbound-dnsbl container-dns     # тричі active
```

`<тестовий-домен-фільтра>` дає оператор резолвера. Той самий домен
показує, чи не обходять фільтр контейнери, навіть питаючи чужий DNS:

```bash
# [поштовий хост]
docker exec example-spamassassin getent ahostsv4 2.0.0.127.zen.spamhaus.org
docker run --rm --network example_internal alpine nslookup <тестовий-домен-фільтра> 8.8.8.8   # сінкхол
```

Останній доказ — заголовки листа від великого відправника:
`RCVD_IN_DNSWL_*` без суфікса `_BLOCKED`
(`./mailctl headers example.net ivan@example.net`).

## Про що ще подумати

- **SpamAssassin резолвить домени зі спаму.** Для оператора фільтра це
  виглядає як заражена машина у вашій мережі. Попередьте його, що за
  цією адресою поштовий сервер.
- **Фільтр стає частиною пошти.** Якщо він недоступний, не резолвляться
  MX отримувачів, і вихідна пошта чекає в черзі. Тому адрес дві.
