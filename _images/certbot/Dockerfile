# certbot — випуск і оновлення сертифікатів Let's Encrypt.
#
# Образ без ENTRYPOINT-скрипта і без власної логіки: це НЕ сервіс стеку,
# а одноразовий контейнер, яким керує `mailctl certs`. Демона тут немає
# свідомо — Dovecot тримає сертифікат у login-процесах і потребує
# `doveadm reload`, а перезавантажити сусідній контейнер зсередини можна
# лише отримавши docker-сокет, тобто root на хості.
FROM debian:trixie-slim

ENV DEBIAN_FRONTEND=noninteractive

#
# Коментар стоїть ТУТ, а не в списку пакетів нижче, і це не стиль:
# усередині `apt-get install ... \` рядки склеюються, тож `#` з'їв би
# решту списку, і пакети після нього тихо не встановились би.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
        certbot \
        python3-certbot-dns-cloudflare \
        bind9-dnsutils \
        ca-certificates \
        openssl \
 && rm -rf /var/lib/apt/lists/*

# Чому ОДИН DNS-плагін, і саме Cloudflare.
#
# Типовий шлях — HTTP-01 (`--standalone`), і він не потребує плагінів
# узагалі. DNS-01 потрібен у єдиному випадку: зовнішній :80 належить
# комусь іншому, і віддати його на час перевірки не можна.
#
# Тут важливо те, що знімає з DNS-01 головне заперечення: він НЕ
# вимагає керувати зоною домену, для якого випускається сертифікат.
# Сторонній DNS прописує ОДИН статичний запис, раз і назавжди:
#
#   _acme-challenge.mail.example.com.  CNAME  mail-example.acme.<наша-зона>.
#
# Let's Encrypt іде за CNAME, і TXT створюється вже в НАШІЙ зоні. Тобто
# токен потрібен до свого DNS, а чужий робить одне одноразове прохання,
# яке в них нічого не ламає. Зона-приймач може бути ОДНА на всі домени
# й усі групи.
#
# Cloudflare, а не PowerDNS, бо API-клієнта до нього не потрібно: все
# робиться двома запитами до HTTP API.
#
# Тепер CNAME проходить `cf-alias-hook.py` (звідси bind9-dnsutils —
# потрібен `dig`), а плагін лишається В ОБРАЗІ як шлях відкату: якщо
# hook десь не спрацює, повернути старий виклик — це один рядок у
# `mailctl certs_one`, без перезбірки образу.

# Хук для DNS-01 (див. поправку вище). Лежить у /usr/local/bin, щоб
# certbot міг звати його коротким іменем.
COPY cf-alias-hook.py /usr/local/bin/cf-alias-hook
RUN chmod 0755 /usr/local/bin/cf-alias-hook

# ENTRYPOINT саме certbot, щоб `docker run <образ> certonly ...` читалось
# як сама команда. Для копіювання готових файлів mailctl підміняє його
# на sh (`--entrypoint sh`).
ENTRYPOINT ["certbot"]
