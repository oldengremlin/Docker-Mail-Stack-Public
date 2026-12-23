#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""DNS-01 для Cloudflare, який СЛІДУЄ ЗА CNAME.

Чому цей файл існує, хоч у образі є python3-certbot-dns-cloudflare.

Плагін `dns-cloudflare` НЕ робить жодного DNS-запиту. Він бере ім'я
сертифіката й послідовно відрізає мітки, шукаючи кожен кандидат серед
зон акаунта:

    mail.branch.example.com -> branch.example.com -> com

Якщо жодної немає — `Unable to determine zone_id`. Про CNAME

    _acme-challenge.mail.branch.example.com. CNAME branch.acme.<наша-зона>.

він не дізнається в принципі: із самим плагіном делегування працює лише
там, де зона домену й так лежить у тому самому акаунті.

Тут ланцюжок проходиться явно: беремо ЦІЛЬ CNAME (а без нього — саме
ім'я виклику) і кладемо TXT у ту зону, якій ціль належить. Let's
Encrypt при перевірці йде за тим самим CNAME і читає наш TXT.

Викликається certbot-ом:
    auth     — env CERTBOT_DOMAIN, CERTBOT_VALIDATION
    cleanup  — ті самі
Токен — із /acme.ini (той самий файл, що монтував плагін).

Стану між викликами НЕ тримаємо: cleanup знаходить запис за (ім'я,
значення) через API. Файл стану переживав би не всі збої, а API —
джерело істини за побудовою.
"""

import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request

API = 'https://api.cloudflare.com/client/v4'


def die(msg):
    print('cf-alias-hook: ' + msg, file=sys.stderr)
    sys.exit(1)


def read_token(path='/acme.ini'):
    """Той самий формат, що читав плагін: ini з одним ключем."""
    try:
        with open(path, encoding='utf-8') as fh:
            for line in fh:
                line = line.strip()
                if line.startswith('#') or '=' not in line:
                    continue
                k, v = line.split('=', 1)
                if k.strip() in ('dns_cloudflare_api_token',
                                 'cloudflare_api_token'):
                    return v.strip()
    except OSError as e:
        die('не можу прочитати %s: %s' % (path, e))
    die('у %s немає dns_cloudflare_api_token' % path)


def api(tok, method, path, data=None):
    req = urllib.request.Request(
        API + path, method=method,
        data=json.dumps(data).encode('utf-8') if data is not None else None,
        headers={'Authorization': 'Bearer ' + tok,
                 'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        body = e.read().decode('utf-8', 'replace')
        # 403 тут майже завжди = токен не має прав на ЦЮ зону, а не
        # «токен зламаний»: зона-приймач могла не попасти в його область.
        die('%s %s -> HTTP %d: %s' % (method, path, e.code, body[:400]))
    except urllib.error.URLError as e:
        die('%s %s: %s' % (method, path, e.reason))


def cname_target(name):
    """Ціль CNAME, або саме ім'я, якщо CNAME немає.

    Тільки ОДИН крок: Cloudflare однаково приймає повне ім'я, а
    багатокрокове делегування ніхто не робить. dig повертає ім'я з
    кінцевою точкою — знімаємо, бо API її не хоче.
    """
    try:
        out = subprocess.run(['dig', '+short', '+time=5', '+tries=2',
                              'CNAME', name],
                             capture_output=True, text=True,
                             timeout=30).stdout.strip()
    except (OSError, subprocess.TimeoutExpired) as e:
        die('dig CNAME %s: %s' % (name, e))
    for line in out.splitlines():
        line = line.strip().rstrip('.')
        if line:
            return line
    return name


def zone_id(tok, fqdn):
    """Зона акаунта, якій належить fqdn: відрізаємо мітки, як плагін.

    Різниця з плагіном лише у ВХОДІ: тут це ціль CNAME, а не ім'я
    сертифіката. Сам пошук такий самий, і це навмисно — поведінка
    збігається там, де CNAME немає.
    """
    labels = fqdn.split('.')
    tried = []
    for i in range(len(labels) - 1):
        cand = '.'.join(labels[i:])
        tried.append(cand)
        r = api(tok, 'GET', '/zones?name=%s&status=active' % cand)
        for z in r.get('result') or []:
            return z['id'], cand
    die('жодна з зон %s не знайдена в акаунті цього токена. Якщо зона '
        'домену не на Cloudflare — має бути CNAME _acme-challenge на '
        'нашу зону-приймач, і токен має давати Zone:DNS:Edit саме на неї'
        % ', '.join(tried))


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else ''
    if mode not in ('auth', 'cleanup'):
        die('перший аргумент — auth або cleanup')

    domain = os.environ.get('CERTBOT_DOMAIN')
    value = os.environ.get('CERTBOT_VALIDATION')
    if not domain or not value:
        die('немає CERTBOT_DOMAIN/CERTBOT_VALIDATION — hook запускає certbot')

    name = '_acme-challenge.' + domain
    target = cname_target(name)
    tok = read_token()
    zid, zname = zone_id(tok, target)

    if target != name:
        print('  TXT %s (за CNAME з %s), зона %s' % (target, name, zname))
    else:
        print('  TXT %s, зона %s' % (target, zname))

    if mode == 'auth':
        api(tok, 'POST', '/zones/%s/dns_records' % zid,
            {'type': 'TXT', 'name': target, 'content': value, 'ttl': 60})
        # certbot при --manual НЕ чекає поширення сам (на відміну від
        # плагіна з --dns-cloudflare-propagation-seconds), тож пауза тут.
        wait = int(os.environ.get('ACME_DNS_WAIT') or 30)
        print('  чекаю %d с на поширення' % wait)
        time.sleep(wait)
        return

    # cleanup: шукаємо за ім'ям І значенням — інакше знесли б чужий TXT
    # на тому самому імені (паралельний випуск для іншого домену, що
    # делегує сюди ж).
    r = api(tok, 'GET', '/zones/%s/dns_records?type=TXT&name=%s'
                        % (zid, target))
    gone = 0
    for rec in r.get('result') or []:
        if rec.get('content') == value:
            api(tok, 'DELETE', '/zones/%s/dns_records/%s' % (zid, rec['id']))
            gone += 1
    print('  прибрано записів: %d' % gone)


if __name__ == '__main__':
    main()
