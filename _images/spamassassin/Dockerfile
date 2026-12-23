# SpamAssassin: демон `spamd` плюс адаптер до Postfix `spamass-milter`.
#
# Стан (bayes, AWL, userpref) — у SQL, як на обох джерелах, де він є;
# звідси драйвери DBD на обидві СУБД.
FROM debian:trixie-slim

ENV DEBIAN_FRONTEND=noninteractive

# ┌───────────────────────────────────────────────────────────────────┐
# │ `spamd` — ОКРЕМИЙ ПАКЕТ, і це не завжди було так.                 │
# │                                                                   │
# │ Debian виніс демон із пакета `spamassassin` у власний пакет       │
# │ `spamd` (починаючи з Debian 12). У `spamassassin` лишились        │
# │ Perl-модулі, правила й `sa-learn` — тобто все, крім того, що      │
# │ власне слухає порт.                                               │
# │                                                                   │
# │ Симптом, якщо забути: `spamd: command not found`, код виходу 127, │
# │ контейнер у restart-loop. Конфіг при цьому валідний і             │
# │ `spamassassin --lint` проходить чисто — бо lint про демон нічого  │
# │ не знає.                                                          │
# └───────────────────────────────────────────────────────────────────┘
#
# spamass-milter — підключення до Postfix мілтером, а не пайпом через
# content_filter. Він сам викликає spamc, тож spamc потрібен тут, а НЕ в
# образі Postfix — саме це й було причиною відмовитись від пайпа: інакше
# межа між контейнерами розмивається.
#
# libdbd-mysql-perl / libdbd-pg-perl — під user_scores_dsn і bayes у
# SQL.
#
# socat — щоб логи мілтера взагалі існували: spamass-milter пише лише в
# syslog, якого в контейнері немає, і entrypoint зливає /dev/log у
# stderr. Та сама конструкція, що в opendkim/opendmarc.
#
# mysql-клієнт тут НЕ потрібен: схему bayes/awl/userpref застосовує
# MySQL-контейнер із mysql-init, а `mailctl db-schema` лише ЧИТАЄ
# пакетні SQL-файли з цього образу (/usr/share/doc/spamassassin/sql/).
#
# Офіційні debian:*-slim мають /etc/dpkg/dpkg.cfg.d/docker із
# `path-exclude=/usr/share/doc/*`: документація викидається при
# встановленні, щоб образ був меншим. А схеми bayes/awl/userpref
# лежать саме там — /usr/share/doc/spamassassin/sql/.
#
# Симптом був рівно такий: find по /usr не знаходить ні одного
# *.sql, а `dpkg -L spamassassin | grep sql` перелічує всі файли.
RUN printf 'path-include=/usr/share/doc/spamassassin/sql/*\n' \
        > /etc/dpkg/dpkg.cfg.d/zz-keep-spamassassin-sql

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
        spamassassin \
        spamd \
        spamass-milter \
        spamc \
        socat \
        libdbi-perl \
        libdbd-mysql-perl \
        libdbd-pg-perl \
        libmail-dkim-perl \
        libnet-dns-perl \
        ca-certificates \
 && rm -rf /var/lib/apt/lists/*

# Статичний local.cf у образ НЕ кладемо — він приходить змонтованим із
# _configs/spamassassin/ (або з перекриття групи).
COPY entrypoint.sh /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
