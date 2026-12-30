# fetchmail — забирання пошти з ЗОВНІШНІХ скриньок (механізм `fetch`).
#
# Це НЕ сервіс стеку, а одноразовий контейнер під керуванням
# `mailctl fetch` — так само, як certbot. Демона тут немає свідомо, і
# причина та сама, що для certbot: збій у таймері на хості видно, збій
# у фоновому циклі всередині контейнера — ні. Плюс fetchmail у режимі
# демона тримає чужий пароль у пам'яті цілодобово, а нам він потрібен
# рівно на час проходу.
#
# Чому fetchmail: лист має пройти ВЕСЬ ланцюг фільтрів (OpenDKIM,
# OpenDMARC, ClamAV, SpamAssassin, recipient_policy, квоти), а це можливо
# лише через інжекцію по SMTP — тобто потрібен клієнт, що віддає пошту в
# SMTP.
FROM debian:trixie-slim

ENV DEBIAN_FRONTEND=noninteractive

# ca-certificates потрібен для перевірки сертифіката джерела (`sslcertck`):
# без системних коренів вона падає на будь-якому сервері.
#
# Коментар ТУТ, а не всередині `apt-get install ... \`: там рядки
# склеюються раніше, ніж shell бачить `#`, і решта списку пакетів
# з'їлася б.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
        fetchmail \
        ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && command -v fetchmail >/dev/null \
      || { echo 'fetchmail не встановився' >&2; exit 1; }

COPY entrypoint.sh /entrypoint.sh
RUN chmod 0755 /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
