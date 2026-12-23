#!/bin/sh
# ─────────────────────────────────────────────────────────────────────
#  Entrypoint образу dovecot.
#
#  Пише /etc/dovecot/generated.conf — ту частину конфігу, якої в
#  репозиторії бути не може (пароль до БД) або яка є параметром групи
#  (uid/gid власника скриньок, адреси для listen, FQDN). Статична
#  частина приходить змонтованою в /etc/dovecot/custom/dovecot.conf і
#  підключає цей файл через !include.
#
#  Чому генерація, а не готовий файл: у 2.4 окремого
#  dovecot-sql.conf.ext більше немає — блок підключення до БД живе
#  всередині конфігу, разом із паролем.
# ─────────────────────────────────────────────────────────────────────
set -eu

# Спільна база плюс перекриття групи. Беремо груповий файл, якщо він
# є, інакше спільний — і КАЖЕМО В ЛОГ, який саме взяли. Мовчазне
# перекриття було б тією самою пасткою, через яку все це й з'явилось:
# правка в _configs/ не діє, бо в групі лежить стара копія.
SHARED_CONF=/etc/dovecot/shared/dovecot.conf
OWN_CONF=/etc/dovecot/custom/dovecot.conf
# Копіюємо на КАНОНІЧНЕ місце, а не запускаємось із -c.
CONF=/etc/dovecot/dovecot.conf
GEN=/etc/dovecot/generated.conf
# Куда кладуться адміністраторські .sieve. Одна константа на два
# вжитки (шлях у generated.conf і шлях установки нижче): дві копії
# розійшлися б мовчки, а симптом був би «before-скрипт не діє».
SIEVE_DIR_FOR_CONF=/etc/dovecot/sieve
TLS_DIR=/etc/dovecot/tls

die() { echo "dovecot-entrypoint: $*" >&2; exit 1; }

if [ -f "$OWN_CONF" ]; then
    CONF_SRC=$OWN_CONF
    echo "dovecot-entrypoint: конфіг ГРУПИ $OWN_CONF (перекриває спільний)" >&2
elif [ -f "$SHARED_CONF" ]; then
    CONF_SRC=$SHARED_CONF
else
    die "немає ні $OWN_CONF, ні $SHARED_CONF — перевір GROUP_CONFIG_DIR у
group.env і те, що _configs/ на місці"
fi
cp "$CONF_SRC" "$CONF"

# ── Обов'язкові змінні ────────────────────────────────────────────────
# Перевіряємо всі разом і падаємо з повним списком: інакше запуск
# перетворюється на «виправив одну, дізнався про наступну».
missing=
for v in MYSQL_HOST MYSQL_DB MYSQL_USER MYSQL_PASSWORD \
         LISTEN_ADDRESSES VMAIL_UID VMAIL_GID MAIL_HOSTNAME \
         INTERNAL_PREFIX \
         POSTMASTER_ADDRESS SIEVE_MAX_REDIRECTS \
         AUTH_ALLOW_WEAK_SCHEMES; do
    eval "val=\${$v:-}"
    [ -n "$val" ] || missing="$missing $v"
done
[ -z "$missing" ] || die "не задані змінні:$missing"

case "$VMAIL_UID" in *[!0-9]*) die "VMAIL_UID='$VMAIL_UID' мусить бути числом";; esac
case "$VMAIL_GID" in *[!0-9]*) die "VMAIL_GID='$VMAIL_GID' мусить бути числом";; esac

# Не число або нуль — Dovecot або не стартує, або тихо забороняє
# будь-який redirect, і пересилання зникає без жодного повідомлення.
case "$SIEVE_MAX_REDIRECTS" in
    *[!0-9]*|0|'') die "SIEVE_MAX_REDIRECTS='$SIEVE_MAX_REDIRECTS' мусить
бути цілим від 1";;
esac

# Dovecot прийме лише yes/no. Опечатка на кшталт `true` дала б не
# помилку конфігу, а відмову старту — тобто вся група лягла б через
# один символ.
case "$AUTH_ALLOW_WEAK_SCHEMES" in
    yes|no) ;;
    *) die "AUTH_ALLOW_WEAK_SCHEMES='$AUTH_ALLOW_WEAK_SCHEMES' — умію yes і no";;
esac
[ "$AUTH_ALLOW_WEAK_SCHEMES" = no ] || echo "dovecot-entrypoint: СЛАБКІ схеми" \
    "паролів ДОЗВОЛЕНІ (MD5-CRYPT, DES-CRYPT) — потрібно лише для" \
    "хешів зі старого сервера" >&2

# Пароль іде в конфіг як значення параметра. '#' у Dovecot починає
# коментар і в середині рядка, а перенос рядка розірве блок — у обох
# випадках помилка була б не «невірний пароль», а зламаний конфіг.
# Краще відмовитись одразу й зрозуміло.
case "$MYSQL_PASSWORD" in
    *'#'*)  die "MYSQL_PASSWORD містить '#' — у конфізі Dovecot це початок
коментаря. Змінити пароль у group.env";;
    *'
'*)        die "MYSQL_PASSWORD містить перенос рядка";;
esac

# ── listen ────────────────────────────────────────────────────────────
# LISTEN_ADDRESSES приходить через ПРОБІЛ (генерує mailctl), Dovecot
# хоче через кому. 127.0.0.1 додаємо завжди: на ньому живуть LMTP і
# SASL-auth для постфікса.
#
# Явний перелік, а не '*': у netns групи адрес більше, ніж поштових.
#
# Звузити до «лише 143 і 4190» можна було б per-listener, але це
# означало б тримати повний список адрес у трьох місцях конфігу —
# саме той клас розсинхрону, якого проєкт уникає всюди інде.
listen=$(echo "$LISTEN_ADDRESSES" | tr -s ' ' ',' | sed 's/^,//; s/,$//')
listen="${listen},127.0.0.1,${INTERNAL_PREFIX}.10"

# ── Автентифікація у ВІДКРИТОМУ вигляді, точково ──────────────────────
#
# Блок `remote <мережа>` звіряється з адресою КЛІЄНТА, тож дозвіл не
# поширюється на решту світу. Синтаксис звірено на образі, і звірка
# мала власний контроль: вигаданий блок дає `Unknown section name`, а
# вигаданий параметр усередині — `Unknown setting`. Тобто тут doveconf
# валідує і секції, і параметри, на відміну від `cause` в imapsieve.
#
# `0.0.0.0/0` для цього НЕ годиться, і заборона на нього в
# check_net_list() лишається: для MYNETWORKS вона несуча (це був би
# відкритий релей), а два списки з однаковим форматом і протилежним
# змістом мусять мати різні способи сказати «усі». Слово читається
# однозначно й шукається grep-ом.
: "${CLEARTEXT_NETWORKS:=}"
cleartext_blocks=''
cleartext_global='no'
case "$CLEARTEXT_NETWORKS" in
    any|ANY|Any)
        cleartext_global='yes'
        echo "dovecot-entrypoint: автентифікація БЕЗ TLS дозволена" \
             "ГЛОБАЛЬНО (CLEARTEXT_NETWORKS=any) — паролі йдуть" \
             "ВІДКРИТИМ ТЕКСТОМ з будь-якої адреси" >&2
        ;;
    '')
        ;;
    *)
        for net in $CLEARTEXT_NETWORKS; do
            cleartext_blocks="${cleartext_blocks}
remote ${net} {
  auth_allow_cleartext = yes
}"
        done
        echo "dovecot-entrypoint: автентифікація БЕЗ TLS дозволена для:" \
             "${CLEARTEXT_NETWORKS} — паролі звідти йдуть ВІДКРИТИМ ТЕКСТОМ" \
             "(CLEARTEXT_NETWORKS)" >&2
        ;;
esac

# ── ssl ───────────────────────────────────────────────────────────────
# ssl МУСИТЬ походити з того самого джерела, що auth_allow_cleartext, і
# це не гігієна. Dovecot 2.4 перевіряє пару на суперечність і падає
# FATAL-ом:
#
#   Error: auth_allow_cleartext=yes has no effect with ssl=required
#   Fatal: Error in configuration file /etc/dovecot/dovecot.conf
#
# ssl ПРИБРАНИЙ зі статичного dovecot.conf із тієї ж причини, що й
# auth_allow_cleartext: !include generated.conf стоїть на ПОЧАТКУ
# статичного файла, а Dovecot для скалярів бере ПОСЛІДНЄ значення —
# отже літерал унизу затирав би те, що прийшло з env.
if [ "$cleartext_global" = yes ] || [ -n "$cleartext_blocks" ]; then
    ssl_mode='yes'
else
    ssl_mode='required'
fi

# ── Глобальне розкладання спаму (SPAM_TO_JUNK) ───────────────────────
# Параметр ГРУПИ, дефолт «no», тобто без нього нічого не змінюється.
#
# Скрипт кладеться в образ завжди (і компілюється завжди — помилка в
# ньому мусить валити старт, а не чекати першого спам-листа), а оце
# лише ПІДКЛЮЧАЄ його як before-скрипт.
: "${SPAM_TO_JUNK:=no}"
global_spam_block=
case "$SPAM_TO_JUNK" in
    no)  echo "dovecot-entrypoint: SPAM_TO_JUNK=no — глобального" \
             "розкладання спаму НЕМА; спам лягає в Junk лише тим, у кого" \
             "є власне правило" >&2
         ;;
    yes) global_spam_block="
# Глобальний before-скрипт: спам у Junk ДО користувацьких правил.
# Синтаксис блоку — з пакетного conf.d/90-sieve.conf, не з пам'яті.
sieve_script global-spam {
  type   = before
  driver = file
  path   = ${SIEVE_DIR_FOR_CONF}/global-spam.sieve
}"
         echo "dovecot-entrypoint: SPAM_TO_JUNK=yes — спам у Junk" \
             "глобально, ДО користувацьких правил (before-скрипт)" >&2
         ;;
    *)   die "SPAM_TO_JUNK='$SPAM_TO_JUNK' — умію yes і no";;
esac


# ── Квоти: ліміт обсягу скриньки (QUOTA_DEFAULT) ─────────────────────
#
# МЕХАНІЗМ ЗАВАНТАЖУЄТЬСЯ ЗАВЖДИ, незалежно від значення, і це свідомо.
# Інакше з'явився б стан «плагіна немає, а в БД у когось ліміт стоїть»:
# userdb-поле quota_storage_size тоді приїжджало б у Dovecot, який про
# нього не знає, тобто ламалась би АВТЕНТИФІКАЦІЯ, а не квоти. Дефолт
# «0» дає рівно поточну поведінку (ліміту немає), тож `build` і
# `reload` самі по собі нічого нікому не змінюють.
#
# Це ліміт ОДНІЄЇ скриньки, не суми по групі — ліміту «на групу» в
# стеку не існує. Перекривається per-user значенням зі стовпця
# `users`.`quota` — подання `usersdb` віддає його як quota_storage_size.
# Три стани (NULL / 0 / N) описані в самій схемі.
: "${QUOTA_DEFAULT:=0}"
case "$QUOTA_DEFAULT" in
    ''|*[!0-9]*) die "QUOTA_DEFAULT='$QUOTA_DEFAULT' — потрібне ціле
число мегабайт (0 = безліміт)";;
esac
if [ "$QUOTA_DEFAULT" -eq 0 ]; then
    quota_storage=unlimited
    quota_say="ліміту НЕМА (QUOTA_DEFAULT=0 — безліміт)"
else
    quota_storage="${QUOTA_DEFAULT}M"
    quota_say="ліміт ${QUOTA_DEFAULT} МіБ на скриньку"
fi
mail_plugins_lines="  quota = yes"
echo "dovecot-entrypoint: квоти — $quota_say; per-user перекриття" \
     "береться зі стовпця users.quota" >&2

# ── Віртуальна тека «Уся пошта» (VIRTUAL_ALL) ───────────────
# Параметр ГРУПИ, дефолт «no». Аналог Gmail-івської All Mail: одна
# тека, у якій видно пошту з УСІХ тек скриньки, щоб пошук не вимагав
# пам'ятати, куди саме лист розклали правила.
: "${VIRTUAL_ALL:=no}"
virtual_ns=
case "$VIRTUAL_ALL" in
    no)  ;;
    yes) virtual_ns="
# Віртуальна тека «Уся пошта».
#
# mailbox_list_layout заданий ЯВНО: від нього залежить, чи каталог
# зветься All/, чи .All/, а дефолт тут дав би «тека не з'явилась,
# причини не видно».
#
# Сам рядок mail_plugins живе у СПІЛЬНОМУ блоці нижче (разом із quota):
# блок ГЛОБАЛЬНИЙ, бо той самий драйвер потрібен і doveadm (у нього
# протоколу немає), і imap.

# special_use = \\All потрібен не для краси: Roundcube і Thunderbird
# перекладають його в локалізовану назву, тобто користувач бачить
# «Уся пошта», а не голе All. auto = subscribe — бо Thunderbird
# показує лише підписані теки.
namespace virtual {
  type                = private
  separator           = .
  prefix              = virtual.
  mail_driver         = virtual
  mail_path           = /etc/dovecot/virtual
  mail_index_path     = %{home}/virtual-index
  mailbox_list_layout = fs
  list                = yes
  subscriptions       = no

  mailbox All {
    special_use = \\All
    auto        = subscribe
  }
}"
         mail_plugins_lines="$mail_plugins_lines
  virtual = yes"
         echo "dovecot-entrypoint: VIRTUAL_ALL=yes — віртуальна тека" \
             "All увімкнена (визначення /etc/dovecot/virtual/All," \
             "індекси ~/virtual-index)" >&2
         ;;
    *)   die "VIRTUAL_ALL='$VIRTUAL_ALL' — умію yes і no";;
esac


sieve_ext_block="sieve_global_extensions {
  vnd.dovecot.pipe = yes"
sieve_ext_block="$sieve_ext_block
}"

umask 077
cat > "$GEN" <<CONF
# ЗГЕНЕРОВАНО entrypoint-ом із env. Не редагувати: перезаписується на
# кожному старті контейнера. Статична частина — у
# /etc/dovecot/custom/dovecot.conf.

hostname = ${MAIL_HOSTNAME}

postmaster_address = ${POSTMASTER_ADDRESS}

listen = ${listen}

mail_uid = ${VMAIL_UID}
mail_gid = ${VMAIL_GID}

first_valid_uid = ${VMAIL_UID}
first_valid_gid = ${VMAIL_GID}

#
# Перевищення не обрізає список, а ВАЛИТЬ виконання скрипта цілком —
# лист не піде НІКОМУ. Тому ліміт і піднімають заздалегідь, а не після
# першої скарги; «mailctl health» показує запас по кожному скрипту.
#
# Ліміт ГЛОБАЛЬНИЙ: діє і на користувацькі фільтри з ManageSieve, не
# лише на наші носії. Звідси ж причина не опускати його автоматично —
# зламався б чужий фільтр, і мовчки.
sieve_max_redirects = ${SIEVE_MAX_REDIRECTS}

#
# Прапорець ГЛОБАЛЬНИЙ: він не вмикає слабкі схеми вибірково, а знімає
# заборону на всі. Тому він же — аргумент перехешувати те, що лежить
# відкритим текстом.
auth_allow_weak_schemes = ${AUTH_ALLOW_WEAK_SCHEMES}

#
# ЧОМУ ЦЕЙ РЯДОК ТУТ, А НЕ В СТАТИЧНОМУ dovecot.conf, де він і стояв.
# «!include generated.conf» робиться на початку статичного файла, а
# Dovecot для скалярів бере ПОСЛІДНЄ значення — тобто літерал
# «auth_allow_cleartext = no» нижче затирав би все, що прийшло з env.
# Для remote-блоків це не було видно (умовна секція перебиває глобальне
# значення незалежно від порядку файлів), і саме тому пастка дочекалась
# «any»: симптом був би «any в group.env стоїть, абоненти не заходять,
# конфіг валідний». Контроль ефективного значення — нижче, перед exec.
auth_allow_cleartext = ${cleartext_global}

# Обов'язковість TLS. Виводиться з CLEARTEXT_NETWORKS тим самим кодом,
# що й рядок вище: Dovecot падає, якщо дозволити відкритий пароль і
# водночас вимагати TLS. Довгий розбір — в entrypoint.
ssl = ${ssl_mode}

mysql ${MYSQL_HOST} {
  user     = ${MYSQL_USER}
  password = ${MYSQL_PASSWORD}
  dbname   = ${MYSQL_DB}
}
${cleartext_blocks}
${global_spam_block}

${sieve_ext_block}

# Плагіни, яких немає в статичному конфізі. ОДИН блок на всіх, хоч
# джерел у нього два (quota завжди, virtual за VIRTUAL_ALL): у 2.4
# mail_plugins — boolean list, і два глобальні блоки МАЛИ Б зливатись,
# але покладатись на це дорожче, ніж зібрати список в одному місці.
mail_plugins {
${mail_plugins_lines}
}

# ── Квота: один root на всю групу ─────────────────────────────────────
#
# userdb перекриває параметр ЗА КАНОНІЧНИМ ІМЕНЕМ, тобто глобальний.
# Значення, задане явно всередині фільтра, старше за userdb і просто
# його перебиває — саме через це персональний ліміт не діяв: поле
# quota_storage_size приходило (видно в «doveadm user»), а root мав
# власні 307200M. Отже у блоці лишається тільки driver, а розмір —
# глобальний, і фільтр успадковує його.
#
# quota_storage_grace лишається дефолтним (10 M): рівно настільки
# дозволено перевищити ліміт, щоб останній лист, який у нього не влазь,
# усе-таки доїхав. Прибирати це не варто — інакше «скринька повна»
# наставало б на листі, який користувач ще не бачив.
quota_storage_size = ${quota_storage}

quota "User quota" {
  quota_driver = count
}
${virtual_ns}
CONF
chmod 640 "$GEN"
umask 022

# ── /var/mail ─────────────────────────────────────────────────────────
# Том монтується в /var/mail. При першому старті Docker створює його з
# правами з образу (root:mail), і Dovecot не зміг би створити теку
# домену.
if [ -d /var/mail ]; then
    owner=$(stat -c '%u:%g' /var/mail)
    if [ "$owner" != "${VMAIL_UID}:${VMAIL_GID}" ]; then
        echo "dovecot-entrypoint: /var/mail має власника $owner," \
             "ставлю ${VMAIL_UID}:${VMAIL_GID} (тільки сама тека, не рекурсивно)" >&2
        chown "${VMAIL_UID}:${VMAIL_GID}" /var/mail
    fi
fi

# ── TLS ───────────────────────────────────────────────────────────────
# ЗАГЛУШКА, поки сертифікат не випущений. Без сертифіката Dovecot не стартує взагалі,
# бо auth_allow_cleartext = no: увійти не зміг би ніхто, і діагноз був
# би «сервіс не піднявся».
#
# Том tls-certs СПІЛЬНИЙ із postfix, тож цей блок виконують обидва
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
    echo "dovecot-entrypoint: УВАГА — сертифіката немає, генерую" \
         "САМОПІДПИСАНИЙ для ${MAIL_HOSTNAME}. Клієнти побачать" \
         "попередження; нормально лише до «mailctl certs»." >&2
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

# ── Донавчання антиспаму: скрипти й програма ────────────
# Копіюємо, а НЕ монтуємо, і причин три:
#   1. програмі в sieve_pipe_bin_dir потрібен біт +x. Через `install -m`
#      він наш, а не той, що випадково лежить у git;
#   2. Dovecot компілює адміністраторський скрипт у .svbin ПОРУЧ із
#      ним. Каталог, змонтований read-only з репозиторію, на це дав би
#      попередження при кожному запуску листа;
#   3. груповий файл мусить перекривати спільний — та сама логіка, що
#      для dovecot.conf вище, включно з рядком у лог.
SIEVE_DIR=$SIEVE_DIR_FOR_CONF
PIPE_DIR=/usr/share/dovecot-pigeonhole/sieve   # шлях ПАКЕТНИЙ, див. dovecot.conf
install -d -m 0755 "$SIEVE_DIR" "$PIPE_DIR"

pick() {                 # $1 = відносний шлях; друкує обраний файл
    if [ -f "/etc/dovecot/custom/$1" ]; then
        echo "dovecot-entrypoint: $1 — версія ГРУПИ (перекриває спільну)" >&2
        echo "/etc/dovecot/custom/$1"
    elif [ -f "/etc/dovecot/shared/$1" ]; then
        echo "/etc/dovecot/shared/$1"
    fi
}

for f in report-spam.sieve report-ham.sieve global-spam.sieve; do
    src=$(pick "$f") || true
    [ -n "$src" ] || die "немає $f ні в групі, ні в _configs/dovecot/ —
а на нього посилається dovecot.conf (sieve_script report-*)"
    install -m 0644 "$src" "$SIEVE_DIR/$f"
done

# ── Визначення віртуальної теки «Уся пошта» ─────────────────
# Кладеться ЗАВЖДИ, незалежно від VIRTUAL_ALL: без namespace до нього
# немає жодного шляху, а наявність файла робить `mailctl config`
# однаковим у всіх групах — та сама логіка, що з програмами в
# sieve_execute_bin_dir.
#
# Права 0644 root: плагін читає файл від vmail, писати в нього не
# мусить нічого (усе змінне — в mail_index_path), тож read-only тут
# не обмеження, а властивість конструкції.
VIRTUAL_DIR=/etc/dovecot/virtual/All
install -d -m 0755 /etc/dovecot/virtual "$VIRTUAL_DIR"
src=$(pick "virtual/All/dovecot-virtual") || true
[ -n "$src" ] || die "немає virtual/All/dovecot-virtual ні в групі, ні в
_configs/dovecot/ — без нього VIRTUAL_ALL=yes дав би теку, яку клієнт
бачить і не може відкрити"
install -m 0644 "$src" "$VIRTUAL_DIR/dovecot-virtual"



src=$(pick sieve-pipe/spamc-learn) || true
[ -n "$src" ] || die "немає sieve-pipe/spamc-learn — без нього донавчання
не працюватиме, а Dovecot скаже лише «program not found»"
install -m 0755 "$src" "$PIPE_DIR/spamc-learn"

# `spamc` мусить бути в образі — інакше програма впаде вже після того,
# як користувач переклав лист, тобто мовчки для нього. Перевіряємо тут,
# разом з усім іншим, що потрібне для донавчання.
command -v spamc >/dev/null 2>&1 \
    || die "у образі немає spamc. Пакет ОКРЕМИЙ (як і spamd) — додати
в _images/dovecot/Dockerfile і перезібрати: ./mailctl build"

# ┌───────────────────────────────────────────────────────────────────┐
# │ Компілюємо скрипти ТУТ, а не лишаємо це Dovecot на рантайм.       │
# │                                                                   │
# │ Інакше помилка в .sieve виявилась би в найгірший момент: лист     │
# │ переклали, подія спрацювала, скрипт не скомпілювався — і          │
# │ навчання тихо не відбулось. Користувач при цьому бачить, що лист  │
# │ лежить у Junk, і вважає, що все гаразд.                           │
# │                                                                   │
# │ `sievec` тут робить дві речі одночасно: кладе .svbin поруч (щоб   │
# │ Dovecot не компілював на кожен лист) і ГУЧНО падає на старті, якщо│
# │ у скрипті помилка.                                                │
# └───────────────────────────────────────────────────────────────────┘
for f in "$SIEVE_DIR"/*.sieve; do
    sievec "$f" || die "не компілюється $f — те, для чого він існує
(донавчання або глобальне розкладання спаму), не працювало б МОВЧКИ,
тому не запускаємось. Текст помилки вище."
done

# ── Режим перевірки ───────────────────────────────────────────────────
case "${1:-}" in
    '')      ;;                     # звичайний старт
    check)
        # Без жодних «конфіг валідний» до самої перевірки: doveconf або
        # надрукує ефективні значення, або скаже, в якому рядку помилка.
        exec doveconf -n
        ;;
    *)  die "невідомий аргумент '$1'. Приймаємо лише 'check' (надрукувати
ефективний конфіг і вийти) або нічого (запустити Dovecot)";;
esac

# ── Перевірка конфігу перед запуском ──────────────────────────────────
# doveconf падає на синтаксичній помилці й пише, у якому рядку. Краще
# отримати це одразу, ніж «контейнер перезапускається» в docker ps.
doveconf -n >/dev/null \
    || die "конфіг не проходить doveconf — дивись повідомлення вище"

# Контроль: чи ефективне значення справді те, що ми хотіли. Проба
# потрібна саме тут, бо помилка цього класу МОВЧАЗНА — конфіг валідний,
# параметр у group.env стоїть, а діє протилежне (див. коментар над
# auth_allow_cleartext у generated.conf).
eff=$(doveconf -h auth_allow_cleartext 2>/dev/null)
if [ "$eff" != "$cleartext_global" ]; then
    die "auth_allow_cleartext ефективно '$eff', а має бути" \
        "'$cleartext_global' — хтось перевизначив його ПІСЛЯ" \
        "!include generated.conf у dovecot.conf"
fi

# ssl — те саме, і перевіряється ОКРЕМО, а не разом із попереднім:
# якщо колись з'явиться ssl усередині remote { }, глобальне значення
# зміниться, і відмова мусить назвати саме його.
eff=$(doveconf -h ssl 2>/dev/null)
if [ "$eff" != "$ssl_mode" ]; then
    die "ssl ефективно '$eff', а має бути '$ssl_mode' — найімовірніше" \
        "літерал 'ssl =' повернувся у статичний dovecot.conf, нижче" \
        "!include generated.conf"
fi

# Квота: ефективний ліміт на скриньку за замовчуванням. Перевірка того ж
# класу, що дві вище — «конфіг валідний, а діє інше». Параметр
# ГЛОБАЛЬНИЙ, отже перебити його може будь-який другий рядок
# quota_storage_size після !include generated.conf — у статичному
# конфізі чи в перекритті групи. Ціна мовчазної помилки несиметрична:
# завищений ліміт ніхто не помітить, занижений означає «пошта не
# приймається».
eff=$(doveconf -h quota_storage_size 2>/dev/null | tr -d ' ')
if [ "$eff" != "$(printf '%s' "$quota_storage" | tr -d ' ')" ]; then
    die "ліміт квоти ефективно '$eff', а має бути '$quota_storage' —" \
        "хтось задав quota_storage_size ще раз, після !include generated.conf"
fi
doveconf -n 2>/dev/null | grep -q '^quota "User quota" {' \
    || die "у конфізі немає блоку quota \"User quota\" — quota root не
створюється, і ліміти не діятимуть без жодного повідомлення"

# Кажемо, що саме запускаємо: якщо впаде вже сам dovecot, у лозі буде
# видно рядок запуску, а не лише його невдоволення.
echo "dovecot-entrypoint: exec dovecot -F" >&2
exec dovecot -F
