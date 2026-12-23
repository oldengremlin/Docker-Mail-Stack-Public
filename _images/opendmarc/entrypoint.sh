#!/bin/sh
# ─────────────────────────────────────────────────────────────────────
#  Entrypoint образу opendmarc.
#
#  Другий мілтер у ланцюзі, після OpenDKIM. Сам DKIM не перевіряє —
#  читає заголовок Authentication-Results, який ставить OpenDKIM, тому
#  TrustedAuthservIDs мусить ЗБІГАТИСЯ з AuthservID OpenDKIM. Це
#  найтиповіша тиха помилка в цій зв'язці: не збіглось — OpenDMARC
#  проігнорував наш же заголовок і оцінює лише по SPF.
# ─────────────────────────────────────────────────────────────────────
set -eu

SHARED=/etc/opendmarc/shared
CUSTOM=/etc/opendmarc/config
CONF=/etc/opendmarc.conf
PSL=/usr/share/publicsuffix/public_suffix_list.dat
# Каталог — ТОМ (див. шаблон compose). Шлях зашитий і тут, і в
# шаблоні, але джерелом істини для ротації лишається сам конфіг:
# `dmarc-import` читає HistoryFile звідти, а не з env, тож розійтись
# вони не можуть.
HISTORY=/var/lib/opendmarc/history.dat

die() { echo "opendmarc-entrypoint: $*" >&2; exit 1; }
say() { echo "opendmarc-entrypoint: $*" >&2; }

# ── Логи мілтера ──────────────────────────────────────────────────────
# OpenDMARC умієте писати лише в syslog. У контейнері його немає, тож
# socat слухає datagram-сокет /dev/log і копіює все в stderr, звідки це
# бере `docker logs`. Без цього діагностики DMARC не існувало б — як її
# не існувало в OpenDKIM, поки не помітили.
syslog_to_stderr() {
    rm -f /dev/log

    # ПЕРЕНОС РЯДКА ТУТ — НЕ ДРІБНИЦЯ, А ВЕСЬ СЕНС КОНСТРУКЦІЇ.
    #
    # Тому `fork`: socat форкається на КОЖНУ датаграму, і перенос додає
    # дочірній процес (`echo >&2`). Інакше додати його нема кому —
    # socat такої опції не має, а потоковий фільтр не може розрізати
    # потік, у якому немає розділювача.
    #
    # Ціна: fork+exec на кожен рядок логу. Для мілтера це одиниці рядків
    # на лист, тобто копійки. Якби колись стало дорого — варіант
    # `busybox syslogd -n -O /dev/stderr`, він пише вже з переносами;
    # перевірити, чи аплет `syslogd` є в пакеті busybox для trixie.
    socat -u UNIX-RECVFROM:/dev/log,mode=0666,fork \
          SYSTEM:'cat >&2; echo >&2' &

    # Дати сокету з'явитись, інакше перші рядки демона втратяться.
    i=0
    while [ ! -S /dev/log ] && [ "$i" -lt 50 ]; do i=$((i + 1)); sleep 0.1; done
    [ -S /dev/log ] || say "УВАГА — не вдалось підняти злив /dev/log у stderr,
логів мілтера не буде"
}

if [ -f "$CUSTOM/opendmarc.conf" ]; then
    CONF_SRC=$CUSTOM/opendmarc.conf
    say "конфіг ГРУПИ $CONF_SRC (перекриває спільний)"
elif [ -f "$SHARED/opendmarc.conf" ]; then
    CONF_SRC=$SHARED/opendmarc.conf
else
    die "немає ні $CUSTOM/opendmarc.conf, ні $SHARED/opendmarc.conf"
fi

missing=
for v in MAIL_HOSTNAME INTERNAL_PREFIX; do
    eval "val=\${$v:-}"
    [ -n "$val" ] || missing="$missing $v"
done
[ -z "$missing" ] || die "не задані змінні:$missing"
: "${MYNETWORKS:=}"
: "${DMARC_REPORTS:=no}"
: "${DMARC_IGNORE_MAILTO:=}"

# ── Public Suffix List ────────────────────────────────────────────────
# Падаємо, якщо файлу немає. Без нього OpenDMARC вважає організаційним
# доменом другий рівень, і для .com.ua/.kiev.ua/.org.ua вирівнювання
# relaxed стає беззмістовним: example.kiev.ua звівся б до kiev.ua,
# тобто будь-який домен у .kiev.ua вважався б своїм. Помітити це в
# роботі неможливо — DMARC просто почав би пропускати підробки.
[ -s "$PSL" ] || die "немає $PSL. Його дає пакет publicsuffix; без нього
вирівнювання DMARC для доменів третього рівня (.com.ua, .kiev.ua) хибне,
і це НЕ видно в роботі"

# ── Кого не оцінювати ─────────────────────────────────────────────────
# Та сама логіка, що в InternalHosts у OpenDKIM: своя internal-мережа
# (звідти шле Roundcube) плюс довірені мережі групи. Автентиковані
# клієнти відпадають окремо — IgnoreAuthenticatedClients у конфізі.
mkdir -p /etc/opendmarc
{
    echo 127.0.0.1
    echo ::1
    echo "$INTERNAL_PREFIX.0/24"
    for n in $MYNETWORKS; do echo "$n"; done
} > /etc/opendmarc/ignore.hosts
chown opendmarc:opendmarc /etc/opendmarc/ignore.hosts

# ── Конфіг ────────────────────────────────────────────────────────────
cp "$CONF_SRC" "$CONF"
cat >> "$CONF" <<APPEND

# ── Дописано entrypoint-ом із env ────────────────────────────────────
AuthservID              $MAIL_HOSTNAME

# Чиїм заголовкам Authentication-Results ВІРИМО.
#
# Мусить збігатися з AuthservID у OpenDKIM — а він там теж
# \$MAIL_HOSTNAME, тобто збігається за конструкцією, а не за
# домовленістю. Якби не збігалось, OpenDMARC мовчки відкинув би наш же
# результат DKIM і оцінював лише по SPF: DMARC «працював би», даючи
# систематично неправильні відповіді.
TrustedAuthservIDs      $MAIL_HOSTNAME
APPEND

# ── Агрегатні звіти: друга половина DMARC ────────────────────────────
#  Мілтер сам звітів не шле — він лише дописує рядок в HistoryFile на
#  кожен оцінений лист. Далі `mailctl dmarc import` переливає файл у
#  базу, а `mailctl dmarc report` формує XML і розсилає на `rua=`.
#
#  Гейт `DMARC_REPORTS`, а не завжди: без HistoryFile демон не пише
#  нічого, тобто група з `no` поводиться рівно як до появи механізму.
#  Вмикати варто по групах, а не всюди одразу — звіти йдуть ЧУЖИМ
#  людям, і помилка тут видима ззовні.
if [ "$DMARC_REPORTS" = yes ]; then
    # Том, а не шар контейнера: `mailctl reload` перестворює контейнери
    # (--force-recreate), тож історія в шарі зникала б при кожному
    # reload — тобто втрачалась би доба звітів, і мовчки.
    mkdir -p "$(dirname "$HISTORY")"
    # Демон скидає привілеї на UserID, тож писати має він, а не root.
    chown opendmarc:opendmarc "$(dirname "$HISTORY")"
    # Файл НЕ створюємо: демон створить його сам при першому
    # оціненому листі, і його відсутність — коректний стан «ще не було
    # жодного листа з DMARC-записом», а не збій.
    cat >> "$CONF" <<APPEND

# ── Агрегатні звіти ──────────────────────────────────────────────────
HistoryFile             $HISTORY
APPEND

    # Петля звітів: чужий DMARC-звіт приходить з домену, який сам має
    # `rua=`, тож без цього рядка ми завтра надішлемо Google звіт про
    # ЙОГО звіт, він нам — про наш, і так по колу. Апстрім саме для
    # цього й має параметр («useful to prevent exchanging mutual
    # message reports»).
    #
    # Дефолт лишається порожнім: без власних `rua=` ігнорувати нічого.
    if [ -n "$DMARC_IGNORE_MAILTO" ]; then
        cat >> "$CONF" <<APPEND
IgnoreMailTo            $DMARC_IGNORE_MAILTO
APPEND
    fi

    say "агрегатні звіти УВІМКНЕНІ, історія в $HISTORY"
else
    say "агрегатні звіти вимкнені (DMARC_REPORTS=$DMARC_REPORTS) —
історія не ведеться, звітів на rua= ми не шлемо"
fi

case "${1:-}" in
    '')      ;;
    check)
        echo "── opendmarc.conf ──"
        grep -v '^[[:space:]]*\(#\|$\)' "$CONF"
        echo "── ignore.hosts ──"; cat /etc/opendmarc/ignore.hosts
        echo "── public suffix list ──"
        echo "$PSL: $(wc -l < "$PSL") рядків"
        echo "── агрегатні звіти ──"
        if [ "$DMARC_REPORTS" = yes ]; then
            if [ -f "$HISTORY" ]; then
                echo "$HISTORY: $(wc -c < "$HISTORY") Б, $(wc -l < "$HISTORY") рядків"
            else
                echo "$HISTORY ще не створений (жодного листа з DMARC-записом)"
            fi
        else
            echo "вимкнені (DMARC_REPORTS=$DMARC_REPORTS)"
        fi
        echo "── перевірка конфігу ──"
        exec opendmarc -n -c "$CONF"
        ;;
    *)  die "невідомий аргумент '$1'. Приймаємо лише 'check' або нічого";;
esac

opendmarc -n -c "$CONF" || die "opendmarc не приймає конфіг — див. вище"

syslog_to_stderr
say "exec opendmarc -f -c $CONF"
exec opendmarc -f -c "$CONF"
