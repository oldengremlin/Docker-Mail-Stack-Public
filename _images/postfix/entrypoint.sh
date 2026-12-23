#!/bin/sh
# ─────────────────────────────────────────────────────────────────────
#  Entrypoint образу postfix.
#
#  Робить три речі, яких статичний main.cf зробити не може:
#   1. накладає група-специфічні значення через `postconf -e`
#      (у main.cf немає include, а шаблонізувати файл sed-ом — це
#      повернутись до того, від чого ми пішли);
#   2. генерує мапи до БД у /etc/postfix/sql/ — там пароль, тому в
#      репозиторії їх бути не може;
#   3. вимикає chroot усім сервісам і додає submission через штатний
#      `postconf -M/-P/-F`, а не переписуванням master.cf руками.
# ─────────────────────────────────────────────────────────────────────
set -eu

# Спільна база плюс перекриття групи — див. коментар у dovecot-овому
# entrypoint і _configs/README.md.
SHARED=/etc/postfix-shared
CUSTOM=/etc/postfix-custom
SQL=/etc/postfix/sql
TLS_DIR=/etc/postfix/tls
# Пароль для OUTBOUND_ROUTES. У файлі, не в main.cf: `postconf -n`
# друкує значення цілком, а його вивід за призначенням іде людям.
OR_PWF=/etc/postfix/sasl_outbound

die() { echo "postfix-entrypoint: $*" >&2; exit 1; }
say() { echo "postfix-entrypoint: $*" >&2; }

if [ -f "$CUSTOM/main.cf" ]; then
    MAIN_CF=$CUSTOM/main.cf
    say "конфіг ГРУПИ $MAIN_CF (перекриває спільний)"
elif [ -f "$SHARED/main.cf" ]; then
    MAIN_CF=$SHARED/main.cf
else
    die "немає ні $CUSTOM/main.cf, ні $SHARED/main.cf — перевір
GROUP_CONFIG_DIR у group.env і те, що _configs/ на місці"
fi

# ── Обов'язкові змінні ────────────────────────────────────────────────
missing=
for v in MYSQL_HOST MYSQL_DB MYSQL_USER MYSQL_PASSWORD \
         LISTEN_ADDRESSES PUBLIC_IP MAIL_HOSTNAME POSTMASTER_ADDRESS \
         INTERNAL_PREFIX; do
    eval "val=\${$v:-}"
    [ -n "$val" ] || missing="$missing $v"
done
[ -z "$missing" ] || die "не задані змінні:$missing"

# MYNETWORKS свідомо НЕ обов'язковий: порожній — нормальний і
# найбезпечніший випадок.
: "${MYNETWORKS:=}"

# Домен для myorigin беремо з POSTMASTER_ADDRESS, а не з MAIL_HOSTNAME:
# у групи кілька доменів, і жоден не зобов'язаний збігатися з іменем
# вузла. POSTMASTER_ADDRESS — єдине місце, де поштовий домен групи
# названий явно.
PM_DOMAIN=${POSTMASTER_ADDRESS#*@}
[ -n "$PM_DOMAIN" ] || die "з POSTMASTER_ADDRESS='$POSTMASTER_ADDRESS' не
виходить домен"

# ── Статична частина ──────────────────────────────────────────────────
cp "$MAIN_CF" /etc/postfix/main.cf

# ── Мапи до БД ────────────────────────────────────────────────────────
# ЦІ ЗАПИТИ — КОНТРАКТ ЗІ СХЕМОЮ _schemas/mysql-mail: імена подань
# (usersdb, aliasesview) і стовпців не довільні. Групі на PostgreSQL
# треба буде інший набір.
mkdir -p "$SQL"
umask 027
write_map() {
    cat > "$SQL/$1" <<MAP
# ЗГЕНЕРОВАНО entrypoint-ом. Не редагувати: перезаписується на кожному
# старті контейнера.
hosts    = $MYSQL_HOST
user     = $MYSQL_USER
password = $MYSQL_PASSWORD
dbname   = $MYSQL_DB
query    = $2
MAP
}

# Домени, для яких ми кінцева точка. Тільки LOCAL: RELAY і VIRTUAL у
# схемі є, але означають інше й етапу 1 не стосуються.
write_map virtual_domains.cf \
    "SELECT domain FROM domains WHERE domain='%s' AND type='LOCAL'"

# Чи існує скринька. Подання usersdb уже відкидає неактивних
# (active='Y'), тож вимкнений користувач перестає приймати пошту без
# жодної додаткової умови тут.
write_map virtual_mailboxes.cf \
    "SELECT \`user\` FROM usersdb WHERE \`user\`='%s'"

# Аліаси. Стовпець email у поданні — це список отримувачів через кому,
# рівно в тому вигляді, якого чекає virtual_alias_maps.
write_map virtual_aliases.cf \
    "SELECT email FROM aliasesview WHERE alias='%s'"

#
# ORDER BY LENGTH(domain) DESC дає НАЙТОЧНІШИЙ збіг першим: якщо є і
# `example.com`, і `com`, спрацює перший.
#
# Ключ, який підставляє Postfix для check_recipient_access, — повна
# адреса, тож `%d` тут домен отримувача. Літерала `%` у запиті немає
# навмисно (у конфігах Postfix його довелось би подвоювати).
write_map recipient_policy.cf \
    "SELECT action FROM recipient_policy
      WHERE domain IN ('%d',
              SUBSTRING_INDEX('%d','.',-2), SUBSTRING_INDEX('%d','.',-3),
              SUBSTRING_INDEX('%d','.',-4), SUBSTRING_INDEX('%d','.',-5),
              SUBSTRING_INDEX('%d','.',-6), SUBSTRING_INDEX('%d','.',-7))
        AND (domain = '%d' OR include_subdomains)
      ORDER BY LENGTH(domain) DESC LIMIT 1"

# ── abuse_block: тимчасові блокування ───────────────────
# Дві мапи на ОДНУ таблицю, бо це дві різні перевірки Postfix із
# різними ключами.
#
# ЗАПИТ ТРИВІАЛЬНИЙ НАВМИСНО — ключі генерує сам Postfix:
#   check_client_access послідовно пробує a.b.c.d, a.b.c, a.b, a
#     (тобто /32, /24, /16, /8 без жодних inet-кастів);
#   check_sender_access — повну адресу, потім її домен.
# Нам лишається точний збіг по PRIMARY KEY. Арифметики підмереж тут
# немає й бути не має: будь-який CIDR, що не кратний октету, у таблиці
# не виражається, і `mailctl block` на такий відмовляє з поясненням.
#
# `expires_at > NOW` — це і є «розблокування як операції не існує»:
# рядок просто перестає матчитись. Четвертої ручної операції не
# з'являється.
#
# NOW() — час СУБД, не наш: порівнювати треба тим самим годинником,
# яким термін проставляли (`mailctl block` пише
# `NOW() + INTERVAL ? SECOND`), інакше розхід TZ між контейнерами
# давав би блокування, що скінчилось «на годину раніше».
write_map abuse_client.cf \
    "SELECT action FROM abuse_block
      WHERE scope='client' AND block_key='%s' AND expires_at > NOW()
      LIMIT 1"

write_map abuse_sender.cf \
    "SELECT action FROM abuse_block
      WHERE scope='sender' AND block_key='%s' AND expires_at > NOW()
      LIMIT 1"

# ── Резервний MX ────────────────────────────────────────
# ОДНА мапа на ДВА параметри, і це навмисно:
#   relay_domains        — чи приймаємо пошту для цього домену взагалі
#                          (значення рядка ігнорується, важлива наявність);
#   relay_verify_check   — check_recipient_access, де значення це НАЗВА
#                          обмеження; access(5) таке дозволяє.
# Дві мапи з однаковим WHERE розійшлися б мовчки, і тоді ми або
# приймали б пошту без перевірки отримувача (backscatter), або
# перевіряли домен, для якого не є релеєм.
#
# `%s`, а не `%d`: ключі в цих двох параметрів РІЗНІ. relay_domains
# шукає голий домен (`example.com`), а check_recipient_access пробує
# спершу повну адресу, потім домен. `%d` на ключі без `@` не
# розкривається, і dict_mysql тоді запит НЕ виконує — тобто з `%d`
# relay_domains не знайшов би нічого ніколи. З `%s` зайвий lookup по
# повній адресі просто не збігається, і це безпечно.
write_map relay_domains.cf \
    "SELECT 'reject_unverified_recipient' FROM domains
      WHERE domain='%s' AND type='RELAY'"

# ── generic_map: переписування адрес на ВИХОДІ ─────────────────────────
# Ключі підставляє сам Postfix, і послідовність тут та сама, що в
# аліасах: повна адреса, потім вона без `+розширення`, потім `@domain`.
# Нам лишається точний збіг по PRIMARY KEY, тобто запит тривіальний.
#
# Голий localpart Postfix теж пробує, але ЛИШЕ коли домен адреси
# дорівнює $myorigin (у нас — домен із POSTMASTER_ADDRESS) або входить
# у mydestination (порожній). Тобто такий рядок діяв би на один домен
# групи й мовчки не діяв на решту; `mailctl generic add` його не дає
# вставити, і тут він просто не збігається.
write_map generic.cf \
    "SELECT result FROM generic_map WHERE pattern='%s' LIMIT 1"

# Читає їх proxymap від імені користувача postfix (chroot вимкнений
# нижче), тому група — postfix, а не root.
chmod 640 "$SQL"/*.cf
chgrp postfix "$SQL"/*.cf
umask 022

# ── Група-специфічні значення ─────────────────────────────────────────
# Усе, що нижче, у статичному main.cf дублювати НЕ можна — розійдеться
# мовчки.
#
# inet_interfaces: явний перелік, НЕ `all`.
#
# Що стало видно решті internal: 25 і 587. РЕЛЕЙ цим не відкривається —
# `mynetworks` лишається 127.0.0.0/8, тобто сусід по мережі може лише
# здати пошту НАШИМ користувачам, як будь-хто зі світу. SASL-auth
# (12345) і LMTP (24) лишаються на loopback — саме вони дали б релей без
# пароля.
# ── inet_protocols: виводимо з адрес, а не з дефолту ─────────────────
# Дефолт Postfix — `all`, тобто він резолвить AAAA і НАМАГАЄТЬСЯ піти
# по IPv6. Якщо в групи IPv6-адреси немає, кожен лист до великого
# провайдера починається з невдалої спроби:
#
#   connect to gmail-smtp-in.l.google.com[2a00:1450:...]:25:
#       Network is unreachable
#
# Пошта не губиться — Postfix відкочується на IPv4, — але платить
# ~0.85 с на лист (видно в `delays=` третім числом) і засмічує лог.
# Виміряно на живому пересиланні в Gmail, не припущено.
case "$LISTEN_ADDRESSES" in
    *:*) inet_proto=all ;;
    *)   inet_proto=ipv4 ;;
esac
echo "postfix-entrypoint: inet_protocols = $inet_proto" \
     "(виведено з ADDRESSES групи)" >&2

# 127.0.0.1 потрібен для LMTP/SASL-пари з Dovecot.
postconf -e \
    "inet_protocols = $inet_proto" \
    "myhostname = $MAIL_HOSTNAME" \
    "mydomain = $PM_DOMAIN" \
    "myorigin = \$mydomain" \
    "inet_interfaces = $LISTEN_ADDRESSES 127.0.0.1 ${INTERNAL_PREFIX}.10" \
    "bounce_notice_recipient = $POSTMASTER_ADDRESS" \
    "2bounce_notice_recipient = $POSTMASTER_ADDRESS" \
    "error_notice_recipient = $POSTMASTER_ADDRESS" \
    "delay_notice_recipient = $POSTMASTER_ADDRESS"

# ── Пошта на ВЛАСНЕ ІМ'Я ВУЗЛА ────────────────────────────────────────
if postconf -m 2>/dev/null | grep -qx inline; then
    ha_map="inline:{{postmaster@$MAIL_HOSTNAME=$POSTMASTER_ADDRESS},{abuse@$MAIL_HOSTNAME=$POSTMASTER_ADDRESS}}"

    # КОНТРОЛЬ: мапа мусить ВІДПОВІСТИ потрібною адресою. Без цього
    # помилка в синтаксисі inline дала б порожню мапу, а разом із
    # virtual_alias_domains — 550 на postmaster, тобто рівно те, чого
    # ми тут уникаємо.
    ha_got=$(postmap -q "postmaster@$MAIL_HOSTNAME" "$ha_map" 2>/dev/null || true)
    if [ "$ha_got" = "$POSTMASTER_ADDRESS" ]; then
        postconf -e \
            "hostname_aliases = $ha_map," \
            "hostname_alias_domain = \$myhostname"
        echo "postfix-entrypoint: приймаємо postmaster@ і abuse@ на" \
             "$MAIL_HOSTNAME -> $POSTMASTER_ADDRESS" >&2
    else
        postconf -e "hostname_aliases =" "hostname_alias_domain ="
        echo "postfix-entrypoint: УВАГА: inline-мапа не відповіла" \
             "(отримано '$ha_got'), пошта на $MAIL_HOSTNAME НЕ" \
             "приймається. postmaster@ на ІМ'Я ВУЗЛА недосяжний;" \
             "на домени групи це не впливає." >&2
    fi
else
    postconf -e "hostname_aliases =" "hostname_alias_domain ="
    echo "postfix-entrypoint: УВАГА: Postfix не знає типу мапи inline," \
         "тож postmaster@$MAIL_HOSTNAME не приймається." >&2
fi

# Вихідна пошта МУСИТЬ іти з адреси групи. Без цього вона може піти
# дефолтним маршрутом через internal-bridge під адресою хоста — повз
# rDNS і SPF групи, тобто прямо в спам.
postconf -e "smtp_bind_address = $PUBLIC_IP"

# mynetworks ЗАВЖДИ задаємо явно, навіть порожнім. Дефолтний
# `mynetworks_style = subnet` інакше довірив би всій internal-підмережі
# групи — тобто й гостю-проксі, і кожному контейнеру поруч.
# 127.0.0.0/8 потрібен: звідти ходить сам Dovecot.
if [ -n "$MYNETWORKS" ]; then
    postconf -e "mynetworks = 127.0.0.0/8 $MYNETWORKS"
else
    postconf -e "mynetworks = 127.0.0.0/8"
fi

# ── Скільки отримувачів в ОДНОМУ листі ────────────────────────────────
#
# ПАСТКА, через яку це мусить бути ОКРЕМИЙ параметр, а не рядок в
# ANVIL_EXCEPTIONS: виняток anvil
# (`smtpd_client_event_limit_exceptions`) на нього НЕ діє. Anvil
# обмежує ШВИДКІСТЬ (отримувачів за хвилину), а це ліміт на ОДНУ
# транзакцію, і він діє на всіх без винятку, включно з loopback.
# Тобто адреса, внесена у винятки anvil, упиралась би сюди й далі.
#
# Чого цей параметр НЕ лікує: `452 Too many recipients` від чужого
# приймача. Та відмова приходить уже на ДОСТАВЦІ, від Microsoft 365
# і подібних, і з більшим нашим лімітом її стає тільки більше — у
# листі просто більше зовнішніх адрес. Лист при цьому не втрачений:
# 4xx тимчасова, Postfix повторює.
#
# Порожнє значення = лишаємо те, що в main.cf.
if [ -n "${RECIPIENT_LIMIT:-}" ]; then
    case "$RECIPIENT_LIMIT" in
        ''|*[!0-9]*)
            die "RECIPIENT_LIMIT='$RECIPIENT_LIMIT' — потрібне ціле" \
                "число. Нечислове значення Postfix прийняв би мовчки," \
                "а ліміт перестав би діяти" ;;
    esac
    postconf -e "smtpd_recipient_limit = $RECIPIENT_LIMIT"
    _rl=$(postconf -h smtpd_recipient_limit 2>/dev/null)
    [ "$_rl" = "$RECIPIENT_LIMIT" ] || die \
        "smtpd_recipient_limit записався як '$_rl', а просили" \
        "'$RECIPIENT_LIMIT'"
    say "smtpd_recipient_limit = $RECIPIENT_LIMIT (параметр групи)"
fi

# ── Greylisting ──────────────────────────────
# У main.cf стоїть порожній `greylist_policy =`, підставлений у список
# обмежень як `$greylist_policy`. Тут він або наповнюється, або
# лишається порожнім — і список обмежень при цьому НЕ переписується.
# Інакше в entrypoint з'явилась би друга копія всього списку, яка
# одного дня розійдеться з main.cf мовчки.
case "${GREYLIST:-yes}" in
    yes|YES|true|1)
        postconf -e "greylist_policy = check_policy_service inet:postgrey:10023"
        echo "postfix-entrypoint: greylisting УВІМКНЕНИЙ (postgrey:10023)" >&2
        ;;
    *)
        postconf -e "greylist_policy ="
        echo "postfix-entrypoint: greylisting вимкнений (GREYLIST=${GREYLIST:-})" >&2
        ;;
esac

# ── Квота отримувача: відмова на RCPT замість backscatter ─────────────
# Підключає policy service Dovecot (`service quota-status`, 12340) у
# $quota_status_check, тобто у список обмежень ВИЩЕ обох `permit`.
#
# ПРОБИ ПОРТУ ТУТ НЕМАЄ, і це не недогляд, а конструкція: Dovecot живе в
# НАШОМУ network namespace (`network_mode: service:postfix`), отже
# compose стартує його ПІСЛЯ постфікса. У момент, коли виконується цей
# рядок, 12340 гарантовано мовчить — проба провалювалась би ЗАВЖДИ, і
# перевірка, яка не може пройти, гірша за її відсутність.
#
# Замість проби — `default_action=DUNNO`: при недосяжному сервісі
# Postfix пропускає лист далі. Для квоти fail-open правильний (втратити
# перевірку дешевше, ніж не прийняти пошту), і це той самий вибір, що
# `milter_default_action = accept`. Глобальним
# `smtpd_policy_service_default_action` так зробити НЕ МОЖНА — він
# зачепив би й postgrey, де 451 при збої і є захистом від тихого
# вимикання greylisting'у.
#
# ПІДКЛЮЧАЄТЬСЯ БЕЗУМОВНО, а не за QUOTA_DEFAULT. Ціна названа: на
# кожен RCPT додається звернення до Dovecot, і той робить userdb-lookup
# (кеш автентифікації у нас вимкнений), тобто ще один запит до БД — на
# тлі п'яти наявних перевірок із SQL це помітно мало. Виграш
# важливіший: якщо комусь поставлять персональну квоту, вона
# відмовлятиме на RCPT, а не на доставці. Гейт на QUOTA_DEFAULT лишив
# би саме цю дірку — ліміт діє, відмова йде bounce'ом.
qs_want='check_policy_service { inet:127.0.0.1:12340, default_action=DUNNO }'
postconf -e "quota_status_check = $qs_want"
qs_got=$(postconf -h quota_status_check 2>/dev/null)
[ "$qs_got" = "$qs_want" ] || die "quota_status_check збережений як
'$qs_got', а просили '$qs_want' — найімовірніше Postfix не розбирає
inline-атрибути policy service"
say "квота отримувача перевіряється на RCPT (quota-status 12340," \
    "при недосяжності — пропускаємо)"

# ── SQL-мапи політик: або мапа ПРАЦЮЄ, або її не підключаємо ──────────
#
# Тому той самий прийом, що в greylist_policy вище: у main.cf стоять
# порожні макроси, підставлені в список обмежень, а тут вони
# наповнюються — і лише якщо мапа справді відповідає.

# proxymap має СВІЙ список дозволених таблиць — `proxy_read_maps`, і в
# його дефолті перелічені імена параметрів Postfix ($virtual_alias_maps
# і подібні). Мапа, на яку посилається лише НАШ макрос усередині
# smtpd_recipient_restrictions, у цей перелік не входить, тож proxymap
# міг би відкинути її як неузгоджену — а це знову 451, причому проба
# прямим `mysql:` цього не побачила б, бо вона proxymap не чіпає.
#
# Замість того, щоб покладатись на пам'ять про дефолт, додаємо мапи
# явно: беремо дефолт у самого Postfix і дописуємо своє. Якщо вони там
# і так були б дозволені — рядок нічого не змінює; якщо ні — знімає
# цілий режим збою.
#
# ОБИДВІ мапи дописуються ОДНИМ викликом навмисно: `postconf -h -d`
# віддає ДЕФОЛТ, а не поточне значення, тож другий такий виклик
# затер би доданок першого.
#
# `$pr_def` містить літерали на кшталт `$virtual_alias_maps`, і shell
# їх ПОВТОРНО не розкриває (розкриття не рекурсивне) — тому лапки тут
# безпечні. Писати `proxy_read_maps = $proxy_read_maps ...` у main.cf
# було б не можна: це посилання параметра на себе.
rp_cf="$SQL/recipient_policy.cf"
rd_cf="$SQL/relay_domains.cf"
ac_cf="$SQL/abuse_client.cf"
as_cf="$SQL/abuse_sender.cf"
gm_cf="$SQL/generic.cf"
pr_def=$(postconf -h -d proxy_read_maps 2>/dev/null)
if [ -n "$pr_def" ]; then
    # `mysql:$gm_cf` тут зайвий у строгому сенсі: дефолтний
    # proxy_read_maps уже містить `$smtp_generic_maps`, тобто значення
    # самого параметра. Лишаємо його в списку свідомо — так усі наші
    # мапи в одному рядку, і майбутня зміна дефолту Postfix не знімає
    # дозвіл мовчки. Дублікат у цьому списку нічого не коштує.
    our_maps="mysql:$rp_cf mysql:$rd_cf mysql:$ac_cf mysql:$as_cf mysql:$gm_cf"
    postconf -e "proxy_read_maps = $pr_def $our_maps"
else
    echo "postfix-entrypoint: УВАГА: postconf не віддав дефолт" \
         "proxy_read_maps — наші мапи могли лишитись незатвердженими" \
         "для proxymap" >&2
fi

# probe_sql_map <файл.cf> <ключ> <таблиця>
# Ставить PROBE_CONTROL (порожній = КОНТРОЛЬ НЕ СПРАЦЮВАВ, пробі вірити
# не можна) і PROBE_ERR (порожній = мапа відповідає).
#
# КОНТРОЛЬ САМОЇ ПРОБИ: та сама мапа з завідомо неіснуючою таблицею
# мусить дати вивід у stderr. Без цього зміна поведінки postmap у
# новій версії зробила б перевірку тихо завжди-успішною — рівно той
# клас «проби без контролю», на якому проєкт уже двічі обпікся.
probe_sql_map() {
    _cf="$1"; _key="$2"; _table="$3"
    _ctl=/tmp/probe-control.cf
    sed "s/FROM $_table/FROM mailstack_no_such_table/" "$_cf" > "$_ctl"
    chmod 640 "$_ctl"; chgrp postfix "$_ctl"
    PROBE_CONTROL=$(postmap -q "$_key" "mysql:$_ctl" 2>&1 >/dev/null || true)
    rm -f "$_ctl"

    # Саму мапу пробуємо з повторами: при старті групи MariaDB може бути
    # ще не готова, і це НЕ те саме, що відсутня таблиця. Розрізняємо за
    # текстом помилки.
    PROBE_ERR=''
    _try=0
    while [ "$_try" -lt 15 ]; do
        PROBE_ERR=$(postmap -q "$_key" "mysql:$_cf" 2>&1 >/dev/null || true)
        [ -z "$PROBE_ERR" ] && break
        case "$PROBE_ERR" in
            *"doesn't exist"*|*"Unknown table"*|*"Unknown column"*) break ;;
        esac
        _try=$((_try + 1))
        sleep 2
    done
}

# ── recipient_policy ────────────────────────────────────
# КЛЮЧ ПРОБИ МУСИТЬ МІСТИТИ `@`. Запит використовує `%d`, а dict_mysql
# при неможливості розкрити `%d` (ключ без домену) запит НЕ ВИКОНУЄ
# взагалі й тихо віддає «не знайдено». Тобто `postmap -q example.com`
# віддає rc=1 без жодної помилки і на СПРАВНІЙ, і на зламаній мапі —
# проба ні про що.
probe_sql_map "$rp_cf" 'probe@rp-probe.invalid' recipient_policy
if [ -z "$PROBE_CONTROL" ]; then
    postconf -e "recipient_policy_check ="
    echo "postfix-entrypoint: УВАГА: контроль проби recipient_policy не спрацював" >&2
    echo "  (postmap на неіснуючій таблиці промовчав), тому мапу НЕ підключаю." >&2
    echo "  Блокування за доменом отримувача НЕ діє; пошта приймається." >&2
elif [ -n "$PROBE_ERR" ]; then
    postconf -e "recipient_policy_check ="
    echo "postfix-entrypoint: recipient_policy НЕ підключений:" >&2
    echo "  $PROBE_ERR" >&2
    echo "  Блокування за доменом отримувача НЕ діє; пошта приймається." >&2
    echo "  Якщо таблиці немає — застосуй схему до живої бази:" >&2
    echo "    ./mailctl db-load <група> _schemas/upgrade/add-recipient-policy.sql" >&2
    echo "  і потім ./mailctl reload <група> postfix" >&2
else
    postconf -e \
        "recipient_policy_check = check_recipient_access proxy:mysql:$rp_cf"
    echo "postfix-entrypoint: recipient_policy підключений ($rp_cf)" >&2
fi

# ── relay_domains: резервний MX ─────────────────────────
# Ключ проби — ГОЛИЙ домен, бо запит на `%s`, і саме так його шукає
# relay_domains. Тут `@` не потрібен (і був би іншим ключем).
#
# Ціна невдачі та сама несиметрична, але дзеркальна: не підключені
# relay_domains означають, що для чужих доменів ми відповідаємо
# «Relay access denied» — тобто резервний MX зникає, а ВЛАСНА пошта
# групи при цьому ходить. Підключені без таблиці поклали б усе.
probe_sql_map "$rd_cf" 'rd-probe.invalid' domains
if [ -z "$PROBE_CONTROL" ]; then
    postconf -e "relay_domains =" "relay_verify_check ="
    echo "postfix-entrypoint: УВАГА: контроль проби relay_domains не спрацював" >&2
    echo "  (postmap на неіснуючій таблиці промовчав), тому мапу НЕ підключаю." >&2
    echo "  Група НЕ є резервним MX ні для кого; власна пошта ходить." >&2
elif [ -n "$PROBE_ERR" ]; then
    postconf -e "relay_domains =" "relay_verify_check ="
    echo "postfix-entrypoint: relay_domains НЕ підключений:" >&2
    echo "  $PROBE_ERR" >&2
    echo "  Група НЕ є резервним MX ні для кого; власна пошта ходить." >&2
    echo "  Домени релею лежать у таблиці domains (type='RELAY'), тобто" >&2
    echo "  там же, де й власні — брак таблиці тут неможливий." >&2
else
    postconf -e \
        "relay_domains = proxy:mysql:$rd_cf" \
        "relay_verify_check = check_recipient_access proxy:mysql:$rd_cf"
    echo "postfix-entrypoint: relay_domains підключений ($rd_cf)" >&2
fi

# ── abuse_block: тимчасові блокування ───────────────────
# Пробуємо ОБИДВІ мапи, хоч таблиця одна: файли різні, і зламатись
# може будь-який із них окремо (наприклад, після правки write_map).
#
# Адреса 192.0.2.1 — з TEST-NET-1 (RFC 5737), тобто гарантовано нічия.
#
# ПІДКЛЮЧАЄМО ОБИДВІ АБО НІ ОДНУ: мапи читають ту саму таблицю, тож
# «працює лише sender» означав би, що заражена машина далі шле без
# перешкод, а health показував би блокування як діюче.
#
# Ціна невдачі та сама несиметрична, що в recipient_policy: не
# підключені мапи означають, що блокування не діє, а пошта ходить;
# підключені без таблиці — 451 на кожен RCPT.
abuse_ok=1
ABUSE_ERR=''
for _ab in "$ac_cf|192.0.2.1" "$as_cf|probe@ab-probe.invalid"; do
    _abf=${_ab%%|*}
    _abk=${_ab#*|}
    probe_sql_map "$_abf" "$_abk" abuse_block
    if [ -z "$PROBE_CONTROL" ]; then
        abuse_ok=0
        echo "postfix-entrypoint: УВАГА: контроль проби abuse_block не спрацював" >&2
        echo "  (postmap на неіснуючій таблиці промовчав) для $_abf." >&2
        break
    fi
    if [ -n "$PROBE_ERR" ]; then
        abuse_ok=0
        ABUSE_ERR="$PROBE_ERR"
        break
    fi
done

if [ "$abuse_ok" = 1 ]; then
    postconf -e \
        "abuse_client_check = check_client_access proxy:mysql:$ac_cf" \
        "abuse_sender_check = check_sender_access proxy:mysql:$as_cf"
    echo "postfix-entrypoint: abuse_block підключений (client + sender)" >&2
else
    postconf -e "abuse_client_check =" "abuse_sender_check ="
    echo "postfix-entrypoint: abuse_block НЕ підключений:" >&2
    if [ -n "$ABUSE_ERR" ]; then echo "  $ABUSE_ERR" >&2; fi
    echo "  Тимчасові блокування НЕ діють; пошта приймається." >&2
    echo "  Якщо таблиці немає — застосуй схему до живої бази:" >&2
    echo "    ./mailctl db-load <група> _schemas/upgrade/add-abuse-block.sql" >&2
    echo "  і потім ./mailctl reload <група> postfix" >&2
fi

# ── generic_map: переписування адрес на ВИХОДІ ─────────────────────────
# Навіщо: сусідній вузол у довіреній мережі шле з конвертом у домені,
# якого в DNS немає, і приймач віддає
# `450 Sender address rejected: Domain not found`. Виняток у
# check_sender_access тут не допоміг би — він дав би `OK` (білий
# список) і не змінив би самої адреси, через яку відмовляють.
#
# ЦІНА НЕВДАЧІ НЕСИМЕТРИЧНА, і сильніше, ніж у recipient_policy:
#   мапа не підключена  — переписування немає, пошта ходить;
#   мапа підключена, а таблиця мертва — Postfix вважає збій мапи
#   ПЕРЕПИСУВАННЯ тимчасовою помилкою й ВІДКЛАДАЄ лист, тобто вся
#   вихідна пошта групи осідає в deferred.
# Тому підключаємо лише після проби, і при будь-якому сумніві —
# не підключаємо.
probe_sql_map "$gm_cf" 'probe@gm-probe.invalid' generic_map
if [ -z "$PROBE_CONTROL" ]; then
    postconf -e "smtp_generic_maps ="
    echo "postfix-entrypoint: УВАГА: контроль проби generic_map не спрацював" >&2
    echo "  (postmap на неіснуючій таблиці промовчав), тому мапу НЕ підключаю." >&2
    echo "  Переписування адрес на виході НЕ діє; пошта ходить." >&2
elif [ -n "$PROBE_ERR" ]; then
    postconf -e "smtp_generic_maps ="
    echo "postfix-entrypoint: generic_map НЕ підключений:" >&2
    echo "  $PROBE_ERR" >&2
    echo "  Переписування адрес на виході НЕ діє; пошта ходить." >&2
    echo "  Якщо таблиці немає — застосуй схему до живої бази:" >&2
    echo "    ./mailctl db-load <група> _schemas/upgrade/add-generic-map.sql" >&2
    echo "  і потім ./mailctl reload <група> postfix" >&2
else
    postconf -e "smtp_generic_maps = proxy:mysql:$gm_cf"
    echo "postfix-entrypoint: generic_map підключений ($gm_cf);" \
         "порожня таблиця = нуль ефекту" >&2
fi

# ── OUTBOUND_ROUTES: куди віддавати пошту ЦЬОГО відправника ───────────
#
# Формат (один рядок group.env, елементи через пробіл):
#   <ключ>=<next-hop>[|<логін>|<пароль>]
# Ключ — `user@domain` або `@domain`; голий `domain` нормалізуємо в
# `@domain`, бо Postfix шукає саме так («The tables are searched by the
# envelope sender address and @domain»), і голий домен не збігся б
# НІКОЛИ — тиха дірка.
# next-hop — обов'язково в дужках: `[host]` або `[host]:port`. Дужки
# скасовують MX-пошук, тобто маршрут стає детермінованим. Без них лист
# пішов би за MX того імені, а це вже не «віддати сусідньому вузлу».
#
# Усе або нічого: один зламаний елемент означає, що маршрутів НЕ буде
# жодного. Частково підключений набір — це «частина пошти йде новим
# шляхом, частина старим», і розрізнити це в логах найважче.
#
# Вимикаємо ЯВНО, а не лишаємо дефолти: рядок `параметр =` у
# `postconf -n` читається як «вирішено не підключати», а відсутність
# рядка — як «про це ніхто не думав».
or_sasl_off() {
    postconf -e "smtp_sender_dependent_authentication = no" \
                "smtp_sasl_auth_enable = no" \
                "smtp_sasl_password_maps =" \
                "smtp_tls_policy_maps ="
}
or_off() {
    postconf -e "sender_dependent_relayhost_maps ="
    or_sasl_off
}

OR_MAP=''; OR_AUTH=''; OR_POLICY=''; OR_K1=''; OR_V1=''; OR_BAD=''
OR_SASL=0; OR_N=0
for _it in ${OUTBOUND_ROUTES:-}; do
    _key=${_it%%=*}
    _rest=${_it#*=}
    if [ "$_key" = "$_it" ] || [ -z "$_key" ] || [ -z "$_rest" ]; then
        OR_BAD="$OR_BAD '$_it'(немає <ключ>=<next-hop>)"; continue
    fi

    # Голий домен -> @domain. Без крапки це схоже на localpart, а такого
    # ключа Postfix не шукає взагалі — відмовляємо, а не вгадуємо.
    case "$_key" in
        *@*) ;;
        *.*) _key="@$_key" ;;
        *)   OR_BAD="$OR_BAD '$_it'(ключ без @ і без точки)"; continue ;;
    esac

    _nh=${_rest%%|*}
    _login=''; _pass=''
    if [ "$_nh" != "$_rest" ]; then
        _cr=${_rest#*|}
        _login=${_cr%%|*}
        _pass=${_cr#*|}
        if [ "$_login" = "$_cr" ] || [ -z "$_login" ] || [ -z "$_pass" ]; then
            OR_BAD="$OR_BAD '$_key'(логін без пароля або навпаки)"; continue
        fi
    fi

    case "$_nh" in
        \[*\]|\[*\]:[0-9]*) ;;
        *) OR_BAD="$OR_BAD '$_key'(next-hop мусить бути [host] або [host]:port)"
           continue ;;
    esac

    OR_N=$((OR_N + 1))
    OR_MAP="$OR_MAP{$_key=$_nh},"
    [ -n "$OR_K1" ] || { OR_K1=$_key; OR_V1=$_nh; }

    if [ -n "$_login" ]; then
        OR_SASL=1
        # Ключ той самий, що в маршруті: при
        # smtp_sender_dependent_authentication = yes пароль шукається за
        # ВІДПРАВНИКОМ («Per-sender lookup is done only when
        # sender-dependent authentication is enabled»). Значення —
        # `логін:пароль`, і межа — ПЕРША двокрапка, тож пароль із
        # двокрапками допустимий, а з пробілом чи `|` — ні (формат).
        OR_AUTH="$OR_AUTH$_key $_login:$_pass
"
        # Політика TLS індексується ПОВНИМ next-hop-ом «including any
        # enclosing square brackets and any NON-DEFAULT destination
        # server port suffix» — тобто для порту 25 суфікса в ключі
        # немає. Коли порт заданий, пишемо ОБИДВІ форми: одна з них
        # збіжиться, а значення однакове, тож вгадувати не треба.
        # `%:*` (короткий суфікс), а не `%%:*`: інакше на IPv6-літералі
        # в дужках зрізало б від першої двокрапки.
        case "$_nh" in
            *\]:[0-9]*) OR_POLICY="$OR_POLICY{$_nh=secure},{${_nh%:*}=secure}," ;;
            *)          OR_POLICY="$OR_POLICY{$_nh=secure}," ;;
        esac
    fi
done

if [ -n "$OR_BAD" ]; then
    or_off
    echo "postfix-entrypoint: ПОМИЛКА в OUTBOUND_ROUTES:$OR_BAD" >&2
    echo "postfix-entrypoint: маршрутів НЕ підключено ЖОДНОГО — пошта" \
         "йде як досі, тобто без підпису чужого домену. Формат:" \
         "<user@domain|@domain>=[host]:port[|логін|пароль]" >&2
elif [ "$OR_N" = 0 ]; then
    or_off
elif ! postconf -m 2>/dev/null | grep -qx inline; then
    or_off
    echo "postfix-entrypoint: УВАГА: Postfix не знає типу мапи inline," \
         "тож OUTBOUND_ROUTES не діє." >&2
elif [ "$OR_SASL" = 1 ] && ! postconf -m 2>/dev/null | grep -qx texthash; then
    or_off
    echo "postfix-entrypoint: УВАГА: Postfix не знає типу мапи texthash," \
         "тож пароль маршруту подати нічим. Маршрути НЕ підключені" \
         "ЦІЛКОМ: без SASL приймальний вузол відмовив би, і пошта" \
         "цього відправника осіла б у deferred." >&2
else
    _ormap="inline:{${OR_MAP%,}}"
    # КОНТРОЛЬ: мапа мусить ВІДПОВІСТИ потрібним next-hop-ом. Помилка в
    # синтаксисі inline дала б порожню мапу, тобто маршрут, якого немає,
    # — і це був би рівно той тихий збій, проти якого весь цей блок.
    _orgot=$(postmap -q "$OR_K1" "$_ormap" 2>/dev/null || true)
    if [ "$_orgot" != "$OR_V1" ]; then
        or_off
        echo "postfix-entrypoint: УВАГА: inline-мапа маршрутів не" \
             "відповіла (на '$OR_K1' отримано '$_orgot', чекали" \
             "'$OR_V1'). Маршрутів НЕ підключено; пошта йде як досі." >&2
    else
        postconf -e "sender_dependent_relayhost_maps = $_ormap"
        echo "postfix-entrypoint: OUTBOUND_ROUTES: маршрутів $OR_N," \
             "перший $OR_K1 -> $OR_V1" >&2
        if [ "$OR_SASL" = 1 ]; then
            umask 027
            printf '%s' "$OR_AUTH" > "$OR_PWF"
            umask 022
            chmod 640 "$OR_PWF"; chgrp postfix "$OR_PWF"

            postconf -e \
                "smtp_sender_dependent_authentication = yes" \
                "smtp_sasl_auth_enable = yes" \
                "smtp_sasl_password_maps = texthash:$OR_PWF" \
                "smtp_sasl_tls_verified_security_options = noanonymous" \
                "smtp_tls_policy_maps = inline:{${OR_POLICY%,}}"
            echo "postfix-entrypoint: з них із SASL — пароль іде лише по" \
                 "TLS із перевіреним сертифікатом (policy=secure);" \
                 "кешування з'єднань вимикає сам Postfix" >&2
        else
            or_sasl_off
        fi
    fi
fi

# ── anvil: ліміти на клієнта (третя частина) ─────────────
# Самі ліміти стоять у main.cf разом із поясненням, чому саме такі.
# Тут — лише те, що залежить від ГРУПИ.
#
# ANVIL_EXCEPTIONS: кому ліміти не діють. 127.0.0.0/8 додається завжди
# і не обговорюється — звідти ходять Dovecot (LMTP, SASL) і сам
# Postfix, і обмежувати їх означало б обмежити власну доставку.
case "${ANVIL:-yes}" in
    yes|YES|true|1)
        # Ліміти рахує ОКРЕМИЙ сервіс anvil із master.cf. Якщо його там
        # немає, smtpd нікого не питає — тобто всі п'ять лімітів у
        # main.cf стоять і НЕ ДІЮТЬ, мовчки. Пакетний master.cf його
        # містить, але master.cf ми правимо самі (postconf -M), тож
        # перевіряємо, а не припускаємо.
        postconf -M anvil/unix >/dev/null 2>&1 || {
            echo "postfix-entrypoint: ПОМИЛКА — ANVIL=yes, але сервісу" >&2
            echo "postfix-entrypoint: anvil немає в master.cf. Ліміти в" >&2
            echo "postfix-entrypoint: main.cf стояли б і не діяли." >&2
            exit 1
        }
        postconf -e \
            "smtpd_client_event_limit_exceptions = 127.0.0.0/8 ${ANVIL_EXCEPTIONS:-}"
        echo "postfix-entrypoint: anvil УВІМКНЕНИЙ, винятки: 127.0.0.0/8 ${ANVIL_EXCEPTIONS:-}" >&2
        ;;
    *)
        postconf -e \
            "smtpd_client_connection_count_limit = 0" \
            "smtpd_client_connection_rate_limit = 0" \
            "smtpd_client_message_rate_limit = 0" \
            "smtpd_client_recipient_rate_limit = 0" \
            "smtpd_client_auth_rate_limit = 0" \
            "smtpd_client_event_limit_exceptions = 127.0.0.0/8"
        echo "postfix-entrypoint: anvil вимкнений (ANVIL=${ANVIL:-}), ліміти обнулені" >&2
        ;;
esac

# ── Сторож: невідомі параметри в нашому конфізі ───────────────────────
#
# Наші власні макроси ВИВОДИМО З САМОГО КОНФІГУ, а не тримаємо
# списком — і це виправлення конкретної аварії.
#
# Що при цьому НЕ втрачається: макрос, ВИЗНАЧЕНИЙ і ніде не вжитий
# (тобто опечатка в місці використання), посилання на себе не має —
# отже сторож його впіймає, і правильно зробить. А вбудовані
# параметри Postfix серед `$…` не заважають: вони йому відомі й
# перевірку проходять у будь-якому разі.
#
# Статичний список лишається другим шаром — він документує намір і
# рятує, якщо `postconf -P` колись перестане бути доступним.
OUR_MACROS='greylist_policy recipient_policy_check relay_verify_check abuse_client_check abuse_sender_check quota_status_check hostname_aliases hostname_alias_domain submission_milters'
OUR_MACROS="$OUR_MACROS $( { postconf -n; postconf -P; } 2>/dev/null \
    | grep -oE '[$][a-z0-9_]+' | tr -d '$' | sort -u | tr '\n' ' ')"

# Спершу перевіряємо САМ СТОРОЖ на завідомо неіснуючому імені. Без
# цього зміна формату попередження перетворила б перевірку на тихо
# завжди-успішну — рівно той клас «проби без контролю», на якому цей
# проєкт уже двічі обпікся.
if postconf -d mailstack_no_such_parameter 2>&1 >/dev/null \
     | grep -q 'unknown parameter'
then
    _names=$(postconf -n 2>/dev/null | sed -n 's/^\([a-z0-9_]\{1,\}\) *=.*/\1/p')
    for _m in $OUR_MACROS; do
        _names=$(echo "$_names" | grep -vx "$_m" || true)
    done
    # shellcheck disable=SC2086
    _unknown=$(postconf -d $_names 2>&1 >/dev/null \
                 | sed -n 's/.*: \([a-z0-9_]\{1,\}\): unknown parameter.*/\1/p' \
                 | sort -u | tr '\n' ' ')
    _checked=$(echo "$_names" | grep -c . || true)
    if [ -n "${_unknown# }" ]; then
        echo "postfix-entrypoint: ПОМИЛКА — Postfix не знає таких параметрів:" >&2
        echo "postfix-entrypoint:   $_unknown" >&2
        echo "postfix-entrypoint: вони лежать у конфізі й МОВЧКИ не діють." >&2
        echo "postfix-entrypoint:" >&2
        echo "postfix-entrypoint: НАЙІМОВІРНІША ПРИЧИНА — опечатка в ІМЕНІ." >&2
        echo "postfix-entrypoint: Власний макрос сторож упізнає сам, якщо на" >&2
        echo "postfix-entrypoint: нього десь є посилання \$ім'я (main.cf або -o" >&2
        echo "postfix-entrypoint: в master.cf). Отже ім'я в цьому списку або" >&2
        echo "postfix-entrypoint: написане не так, як у місці використання, або" >&2
        echo "postfix-entrypoint: визначене й не вживане взагалі, або це" >&2
        echo "postfix-entrypoint: параметр з іншої версії Postfix." >&2
        echo "postfix-entrypoint: Звірити: postconf -n | grep <ім'я>  і  postconf -P" >&2
        exit 1
    fi
    # Позитивний маркер, а не тиша при успіху. Інакше «сторож
    # промовчав» і «сторожа не було» виглядають у логах однаково —
    # саме так 18 днів лишалася невидимою дірка з submission_milters.
    echo "postfix-entrypoint: сторож параметрів: перевірено ${_checked} імен, невідомих немає" >&2
else
    echo "postfix-entrypoint: СТОРОЖ ПАРАМЕТРІВ ВИМКНЕНО — він сам себе не підтвердив." >&2
    echo "postfix-entrypoint: postconf змінив формат попередження про невідоме ім'я," >&2
    echo "postfix-entrypoint: тобто перевірка стала б тихо завжди-успішною. Postfix" >&2
    echo "postfix-entrypoint: СТАРТУЄ (зупиняти пошту через зламану діагностику гірше)," >&2
    echo "postfix-entrypoint: але опечатка в імені параметра тепер пройде непоміченою:" >&2
    echo "postfix-entrypoint: політика безпеки, що МОВЧКИ не діє. Полагодити сторожа." >&2
fi

# ── master.cf ─────────────────────────────────────────────────────────
# chroot геть усім сервісам. У контейнері він не додає ізоляції (вона й
# так є), зате ламає все, що читає файли поза /var/spool/postfix:
# mysql-мапи, /etc/resolv.conf, сертифікати. Класична година дебагу на
# «чому proxymap не бачить БД».
postconf -F '*/*/chroot = n'

# ── postscreen на порту 25 ──────────────────────────────
# ЩО ТУТ ВІДБУВАЄТЬСЯ: порт 25 віддається postscreen, а smtpd
# стає сервісом ТИПУ `pass` — тобто postscreen сам приймає
# з'єднання, робить свої тести й ПЕРЕДАЄ дескриптор smtpd лише
# тим, хто їх пройшов.
#
# maxproc = 1 не помилка: postscreen один процес на всі з'єднання
# (він їх не обробляє, а лише тримає й спостерігає). Саме тому він
# дешевий — бот, що висить у greet_wait, не займає ні smtpd, ні
# жодного мілтера.
#
# 587 НЕ зачіпається свідомо: там свої клієнти з паролем, і
# затримка на banner ламала б їм відправку без жодної користі.
#
# tlsproxy ОБОВ'ЯЗКОВИЙ, бо на 25 ми оголошуємо STARTTLS: postscreen
# сам TLS не вміє й передає його цьому сервісу. Без нього STARTTLS
# на 25 просто зникне з EHLO.
postconf -M smtp/inet="smtp inet n - n - 1 postscreen"
postconf -M smtpd/pass="smtpd pass - - n - - smtpd"
postconf -M tlsproxy/unix="tlsproxy unix - - n - 0 tlsproxy"
postconf -M dnsblog/unix="dnsblog unix - - n - 0 dnsblog"

#
# `enforce`, а не `drop`: enforce відповідає 550 і пише в лог повну
# причину, drop рве з'єднання. Друге економить мілісекунди й забирає
# діагностику.
postconf -e "postscreen_greet_action = ${POSTSCREEN_ACTION:-enforce}"
echo "postfix-entrypoint: postscreen greet_action = ${POSTSCREEN_ACTION:-enforce}" >&2

#
# Окремий список мілтерів: на вихідній пошті потрібні OpenDKIM (підписати)
# і ClamAV (заражена машина абонента), але НЕ OpenDMARC і НЕ SpamAssassin.
# Повне обґрунтування — біля `submission_milters` у main.cf. `\$` тут
# екранований навмисно: у master.cf мусить лягти саме посилання на
# параметр, щоб значення лишалось в одному місці.
postconf -M submission/inet="submission inet n - n - - smtpd"
postconf -P \
    "submission/inet/syslog_name = postfix/submission" \
    "submission/inet/smtpd_tls_security_level = encrypt" \
    "submission/inet/smtpd_sasl_auth_enable = yes" \
    "submission/inet/smtpd_client_restrictions = permit_sasl_authenticated,reject" \
    "submission/inet/milter_macro_daemon_name = ORIGINATING" \
    "submission/inet/smtpd_milters = \$submission_milters"

# ── submissions на 465 (implicit TLS) ─────────────────────────────────
# ТОЧНА КОПІЯ політики 587, і різниця рівно одна: TLS не узгоджується
# командою STARTTLS, а обгортає з'єднання з першого байта
# (smtpd_tls_wrappermode). Ті самі мілтери, той самий
# permit_sasl_authenticated,reject, той самий ORIGINATING.
#
# Симетрія тут НЕСУЧА: два submission-канали з різною політикою — це
# заготовлена тиха розбіжність, у якій той самий клієнт, перемкнений з
# порту на порт, раптом обробляється інакше.
#
# `smtpd_tls_security_level = encrypt` тут свідомо НЕМА, і це не розхід
# із 587: там він ЗМУШУЄ клієнта зробити STARTTLS, а при wrappermode
# шифрування є за побудовою — змушувати нічого.
#
# 465 при цьому не «застарілий» і не «небезпечний»: IANA відкликала
# його реєстрацію в 1998 на користь STARTTLS, а RFC 8314 (2018)
# повернув її під іменем `submissions`. 587 цим НЕ скасовується —
# лишаються обидва, бо половина клієнтів уміє рівно один із двох.
#
# postscreen сюди не ставимо з тієї ж причини, що й на 587: клієнти з
# паролем, і затримка на банер ламала б їм відправку без користі.
#
# Якщо параметра немає — НЕ піднімаємо сервіс і працюємо далі: без
# 465 пошта на 25 і 587 ходить, тож убивати групу через відсутній
# необов'язковий порт було б гірше за саму відсутність.
if postconf -d smtpd_tls_wrappermode 2>/dev/null \
        | grep -q '^smtpd_tls_wrappermode'; then
    postconf -M submissions/inet="submissions inet n - n - - smtpd"
    postconf -P \
        "submissions/inet/syslog_name = postfix/submissions" \
        "submissions/inet/smtpd_tls_wrappermode = yes" \
        "submissions/inet/smtpd_sasl_auth_enable = yes" \
        "submissions/inet/smtpd_client_restrictions = permit_sasl_authenticated,reject" \
        "submissions/inet/milter_macro_daemon_name = ORIGINATING" \
        "submissions/inet/smtpd_milters = \$submission_milters"

    wrap=$(postconf -P submissions/inet/smtpd_tls_wrappermode 2>/dev/null \
            | sed 's/.*= *//')
    [ "$wrap" = yes ] || die \
        "submissions/inet/smtpd_tls_wrappermode записався як '$wrap'," \
        "а має бути 'yes' — порт 465 слухав би ГОЛИЙ SMTP"
    say "submissions на 465 піднятий (implicit TLS, політика як на 587)"
else
    say "цей Postfix не знає smtpd_tls_wrappermode, тож порт 465 НЕ"
    say "піднімаю — він слухав би голий SMTP. Пошта на 25 і 587"
    say "працює; health покаже 465 як ЗБІЙ, і це правда."
fi

# ── TLS ───────────────────────────────────────────────────────────────
# ЗАГЛУШКА, поки сертифікат не випущений. Без сертифіката `smtpd_tls_auth_only`
# означав би, що авторизуватись не може ніхто.
#
# Том tls-certs СПІЛЬНИЙ із dovecot, тож цей блок виконують обидва
# контейнери, і стартують вони майже одночасно. Тому генеруємо в
# тимчасові імена й ставимо на місце через `mv`: він атомарний у межах
# однієї ФС, отже другий контейнер або побачить готову пару файлів, або
# не побачить нічого — але ніколи напівзаписаний ключ. Без цього
# найпоширеніший симптом був би «іноді при старті сертифікат битий».
#
# Справжній сертифікат кладе сюди `mailctl certs`, ПІД ТИМИ Ж іменами —
# certbot називає свої файли так само. Отже щойно він з'явиться, цей
# блок просто перестане спрацьовувати, а конфіги не змінюються взагалі.
if [ ! -s "$TLS_DIR/privkey.pem" ] || [ ! -s "$TLS_DIR/fullchain.pem" ]; then
    mkdir -p "$TLS_DIR"
    echo "postfix-entrypoint: УВАГА — сертифіката немає, генерую" \
         "САМОПІДПИСАНИЙ для ${MAIL_HOSTNAME}. Клієнти побачать" \
         "попередження; нормально лише до `mailctl certs`." >&2
    tmp=$(mktemp -d "$TLS_DIR/.stub.XXXXXX") \
        || die "не можу створити тимчасову теку в $TLS_DIR"
    if openssl req -new -x509 -days 90 -nodes -newkey rsa:2048 \
        -subj "/CN=${MAIL_HOSTNAME}" \
        -addext "subjectAltName=DNS:${MAIL_HOSTNAME}" \
        -keyout "$tmp/privkey.pem" \
        -out    "$tmp/fullchain.pem" 2>/dev/null
    then
        chmod 600 "$tmp/privkey.pem"
        chmod 644 "$tmp/fullchain.pem"
        mv "$tmp/privkey.pem"   "$TLS_DIR/privkey.pem"
        mv "$tmp/fullchain.pem" "$TLS_DIR/fullchain.pem"
    else
        rm -rf "$tmp"
        die "не вдалось згенерувати самопідписаний сертифікат"
    fi
    rm -rf "$tmp"
fi

# ── Режим перевірки ───────────────────────────────────────────────────
# `docker run --rm ... mail/postfix:trixie check` друкує ефективний
# конфіг і виходить. Потрібен із тієї ж причини, що й у dovecot:
# зламаний конфіг кладе контейнер у restart-loop, і `docker exec` у
# нього вже не зайти. Викликається через `mailctl config <group> postfix`.
case "${1:-}" in
    '')      ;;
    check)
        # Спершу те, по що й приходили: ефективний конфіг.
        postconf -n || die "postconf незадоволений — див. вище"

        # А тепер `postfix check` — але вже БЕЗ перевірки адрес.
        #
        # Одноразовий контейнер не має зовнішніх адрес групи: вони
        # приходять із ipvlan-мережі, до якої підключений лише справжній
        # postfix. Тому `inet_interfaces = 203.0.113.82` тут завжди дає
        # `fatal: no local interface found`, і це не помилка конфігу, а
        # властивість самої перевірки. Решту `postfix check` робить
        # корисного (права, наявність файлів, мапи), тож залишаємо його,
        # підмінивши лише інтерфейси. Конфіг у контейнері все одно
        # одноразовий.
        echo "postfix-entrypoint: inet_interfaces підмінено на" \
             "loopback-only — в одноразовому контейнері адрес групи" \
             "немає, і перевірити їх тут неможливо в принципі" >&2
        postconf -e 'inet_interfaces = loopback-only'
        postfix check || die "postfix check незадоволений — див. вище"
        exit 0
        ;;
    *)  die "невідомий аргумент '$1'. Приймаємо лише 'check' або нічого";;
esac

postfix check || die "postfix check незадоволений — див. вище"

echo "postfix-entrypoint: exec postfix start-fg" >&2
exec postfix start-fg
