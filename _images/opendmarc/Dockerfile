# OpenDMARC — перевірка DMARC на вхідній пошті. На жодному з джерел не
# підключений; вмикаємо свідомо.
FROM debian:trixie-slim

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
        opendmarc \
        libswitch-perl \
        libjson-perl \
        libhttp-message-perl \
        libdbi-perl \
        libdbd-mysql-perl \
        publicsuffix \
        socat \
        ca-certificates \
 && rm -rf /var/lib/apt/lists/*

# publicsuffix — НЕ «на всяк випадок». DMARC у режимі relaxed вирівнює
# домени до ОРГАНІЗАЦІЙНОГО, і без цього списку OpenDMARC вважає таким
# другий рівень. Для .com.ua, .kiev.ua, .org.ua це хибно: публічний
# суфікс там сам двоскладовий. Без списку example.kiev.ua звівся б
# до kiev.ua, тобто будь-який домен у .kiev.ua вважався б вирівняним із
# нашим — DMARC перестав би робити те єдине, для чого існує, причому
# мовчки. Пакет дає файл з apt, тож оновлюється з образом.
#
# socat — щоб логи демона взагалі існували: OpenDMARC пише лише в
# syslog, якого в контейнері немає, і entrypoint зливає /dev/log у
# stderr.
#
# Друга половина DMARC — агрегатні звіти на `rua=`. Сам мілтер лише
# ПЕРЕВІРЯЄ чужу пошту; звіти збирає й розсилає `opendmarc-reports` із
# історії, яку демон пише у `HistoryFile`. Без цього ми DMARC-звіти
# читаємо (Google шле щодня), а самі не шлемо нікому.
#
# ТРИ МОДУЛІ, яких немає в core Perl, і без кожного утиліти падають на
# старті. Перевірено на зібраному образі, не з пам'яті:
#   libswitch-perl        `use Switch`     — import:14, reports:15
#   libjson-perl          `require JSON`   — import:21
#   libhttp-message-perl  `require HTTP::Request` — reports:31
# Останній не зайвий: DMARC дозволяє `rua=https://…`, тобто доставку
# звіту HTTP-POST-ом, і reports її вміє.
# Решта з 16 їхніх залежностей — core: DBI, File::Basename, Fcntl,
# Getopt::Long, POSIX, File::Temp, Net::Domain, IO::Handle,
# IO::Compress::Zip, MIME::Base64, Net::SMTP, Time::Local.
#
# Клас «модуль поїхав в окремий пакет» у цьому проєкті стріляв уже
# чотири рази: `spamd` окремим пакетом, postgrey без `IO::Multiplex`,
# `spamc` окремим пакетом, тепер ці три.
#
# Схема бази історії в образі ВІДСУТНЯ як файл: `debian:*-slim` вирізає
# `/usr/share/doc/*` (path-exclude), лишаючи лише `copyright`. `dpkg -L`
# при цьому друкує `README.schema`, бо читає базу пакета, а не диск —
# на цьому легко зробити хибний висновок.
#
# ГІРШЕ: у binary-пакеті її немає ВЗАГАЛІ — ні `schema.mysql`, ні
# `db/`, хоч обидва README на неї посилаються (звірено
# `dpkg-deb --fsys-tarfile`, перелік файлів під doc: README.schema є,
# самої схеми немає). Це баг пакування Debian, а не наслідок slim.
#
# `mkdmarc` із того ж каталогу — НЕ вона: він створює таблиці
# `report`/`rptrecord`/`failure` у базі `dmarc`, тобто схему rddmarc
# для ПРИЙМАННЯ чужих звітів. Наша історія — зовсім інші дев'ять
# таблиць.
#
# `opendmarc-reports` шле через `Net::SMTP` (звірено на образі),
# дефолт `127.0.0.1:25`, є `--smtp-server`/`--smtp-port`. Отже
# `/usr/sbin/sendmail` у образі НЕ потрібен — пастки, що була з
# `redirect` у Dovecot, тут немає.

# ── Схема бази історії: дістаємо з SOURCE-пакета ПІД ЧАС ЗБІРКИ ──────
#
# `|| true` на sed НЕМА свідомо: якщо формат sources у базовому образі
# зміниться, краще впасти тут, ніж зібрати образ без схеми.
RUN set -eu; \
    if [ -f /etc/apt/sources.list.d/debian.sources ]; then \
        sed -i 's/^Types: deb$/Types: deb deb-src/' \
            /etc/apt/sources.list.d/debian.sources; \
    else \
        . /etc/os-release; \
        echo "deb-src http://deb.debian.org/debian $VERSION_CODENAME main" \
            >> /etc/apt/sources.list; \
    fi; \
    apt-get update; \
    cd /tmp; \
    apt-get source --download-only opendmarc; \
    mkdir -p /usr/share/opendmarc; \
    tar -xOf opendmarc_*.orig.tar.gz --wildcards '*/db/schema.mysql' \
        > /usr/share/opendmarc/schema.mysql; \
    test -s /usr/share/opendmarc/schema.mysql; \
    grep -q 'CREATE TABLE.*messages' /usr/share/opendmarc/schema.mysql; \
    rm -f /tmp/opendmarc_*; \
    rm -rf /var/lib/apt/lists/*

# Статичний opendmarc.conf у образ НЕ кладемо — він приходить
# змонтованим із _configs/opendmarc/ (або з перекриття групи).
COPY entrypoint.sh /entrypoint.sh

# Ротація history-файла + заливка в базу. Окремим скриптом в образі, а
# не рядком у mailctl: послідовність mv -> import -> rm мусить бути
# атомарною з погляду того, хто її читає, а помилка тут означає тихо
# втрачену добу даних. Чому не пакетний `opendmarc-importstats` —
# у заголовку самого скрипта.
COPY dmarc-import.sh /usr/local/bin/dmarc-import
RUN chmod 0755 /usr/local/bin/dmarc-import && sh -n /usr/local/bin/dmarc-import

ENTRYPOINT ["/entrypoint.sh"]
