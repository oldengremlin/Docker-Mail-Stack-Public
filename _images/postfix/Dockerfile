# Postfix. Власник мережевого namespace групи: разом із ним у цьому ж
# netns живе Dovecot.
FROM debian:trixie-slim

ENV DEBIAN_FRONTEND=noninteractive

#
# Діагностичних пакетів немає навмисно — `./mailctl netns` дає
# інструменти хоста в namespace контейнера.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
        postfix \
        postfix-mysql \
        postfix-pgsql \
        postfix-pcre \
        ca-certificates \
        openssl \
 && rm -rf /var/lib/apt/lists/*

# Статичний main.cf у образ НЕ кладемо: він приходить змонтованим із
# groups/<group>/postfix-config/. master.cf лишається пакетний —
# entrypoint правит його штатним `postconf -M/-P/-F`, а не переписує
# руками: відтворювати двадцять службових рядків по пам'яті — це той
# самий клас помилки, що й inet_listener address.
COPY entrypoint.sh /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
