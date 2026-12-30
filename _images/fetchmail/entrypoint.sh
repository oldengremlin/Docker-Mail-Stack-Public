#!/bin/sh
# Запуск fetchmail для ОДНОГО проходу.
#
# Конфіг приходить ЗІ STDIN, а не файлом і не змінними оточення, і це
# несуча деталь: у ньому пароль до ЧУЖОЇ скриньки. Через `-e` він був
# би видний у `docker inspect` і в `ps` на хості; через змонтований
# файл — лежав би на диску хоста ще однією копією. Зі STDIN він не
# потрапляє нікуди, крім пам'яті цього контейнера й файла 0600
# всередині нього. Той самий прийом, що в `health` із паролем до БД.
#
# Стан (список уже забраних UID) лежить у ТОМІ. Без тому він зникав би
# після кожного проходу — і наступний прохід забирав би скриньку заново,
# дублюючи її в цілі.
set -eu

STATE_DIR=${STATE_DIR:-/state}
LABEL=${LABEL:?LABEL не заданий — без нього стан усіх джерел зліпиться в один файл}
MODE=${MODE:-run}

RC=/run/fetchmailrc
IDFILE="$STATE_DIR/$LABEL.ids"

# fetchmail ВІДМОВЛЯЄТЬСЯ працювати, якщо конфіг доступний комусь, крім
# власника, — тому створюємо файл із правами одразу, а не після запису.
umask 077
: > "$RC"
cat > "$RC"

[ -s "$RC" ] || { echo 'fetchmail-entrypoint: порожній конфіг на STDIN' >&2; exit 2; }

mkdir -p "$STATE_DIR"

# Cipher list для OpenSSL. Опції для нього у fetchmail НЕМАЄ взагалі —
# є лише вибір версії протоколу, — тому єдиний шлях це конфіг OpenSSL.
#
# Потрібно рівно там, де сервер пропонує DHE з коротким ключем:
# OpenSSL 3 на security level 2 відмовляється (`dh key too small`), хоч
# ECDHE той самий сервер підтримує. Тобто `DEFAULT:!DH` — не
# послаблення, а вибір кращого шифру з наявних; послабленням був би
# @SECLEVEL=1, і його ми не ставимо.
if [ -n "${OPENSSL_CIPHERS:-}" ]; then
    cat > /run/openssl.cnf <<CNF
openssl_conf = mailctl_conf
[mailctl_conf]
ssl_conf = mailctl_ssl
[mailctl_ssl]
system_default = mailctl_sys
[mailctl_sys]
CipherString = $OPENSSL_CIPHERS
CNF
    OPENSSL_CONF=/run/openssl.cnf
    export OPENSSL_CONF
    echo "fetchmail-entrypoint: CipherString=$OPENSSL_CIPHERS" >&2
fi

# --nodetach: без нього fetchmail відгалужується у фон, контейнер
# завершується й ми не бачимо ні результату, ні коду виходу.
#
# --idfile у ТОМІ (див. шапку).
set +e
case "$MODE" in
    # Перевірка: порахувати пошту й НІЧОГО не забирати. Саме цим
    # перевіряється логін, TLS і доступність джерела без наслідків.
    check) fetchmail --nodetach --fetchmailrc "$RC" --idfile "$IDFILE" --check "$@" ;;
    run)   fetchmail --nodetach --fetchmailrc "$RC" --idfile "$IDFILE" "$@" ;;
    *)     echo "fetchmail-entrypoint: невідомий MODE='$MODE'" >&2; exit 2 ;;
esac
rc=$?
set -e

# Код виходу fetchmail — НЕ «0 добре, решта погано».
#   0  пошта забрана
#   1  пошти не було        <- НЕ помилка, штатний стан більшості проходів
#   2  не вдалось відкрити сокет (мережа, порт, TLS)
#   3  автентифікація не пройшла
#   ...
# Решту кодів не перелічуємо свідомо: будь-який інший ненульовий
# однаково означає збій, а копія таблиці з man-сторінки тут розійшлась
# би з реальністю мовчки. Нас цікавить рівно межа «успіх / не успіх»,
# і 1 на цій межі з боку успіху.
if [ "$rc" -eq 0 ] || [ "$rc" -eq 1 ]; then
    # Мітка останнього УСПІШНОГО проходу. Її читає `mailctl fetch
    # status` і розділ у `health`: без неї відкликаний на тому боці
    # пароль не видно взагалі — скринька просто перестає наповнюватись.
    date -u '+%Y-%m-%dT%H:%M:%SZ' > "$STATE_DIR/$LABEL.ok" 2>/dev/null || true
    exit 0
fi
exit "$rc"
