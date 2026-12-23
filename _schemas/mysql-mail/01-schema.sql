-- ─────────────────────────────────────────────────────────────
--  Схема поштової БД: варіант MySQL/MariaDB, база `mail`.
--
--  Схема поштової бази групи. Імена таблиць і подань — контракт із
--  конфігами Postfix і Dovecot; звірка — _schemas/check-contract.pl.
--
--  Виконується автоматично при ПЕРШОМУ старті контейнера MySQL
--  (порожній datadir). Зміни у вже наповненій БД цей файл НЕ
--  застосує — тільки вручну.
-- ─────────────────────────────────────────────────────────────

-- ── Домени, які цей сервер обслуговує ──
-- type: LOCAL — доставляємо локально; RELAY — переправляємо далі;
-- VIRTUAL — віртуальні.
CREATE TABLE IF NOT EXISTS `domains` (
  `id`            bigint(21)   NOT NULL AUTO_INCREMENT,
  `last_modified` timestamp    NOT NULL DEFAULT current_timestamp() ON UPDATE current_timestamp(),
  `domain`        varchar(128) NOT NULL DEFAULT '',
  `type`          enum('LOCAL','RELAY','VIRTUAL') DEFAULT 'LOCAL',
  PRIMARY KEY (`id`),
  KEY `domain` (`domain`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- ── Поштові скриньки ──
-- passwd зберігає хеш зі схемою у фігурних дужках ({ARGON2ID}...,
-- {BLF-CRYPT}..., {CRAM-MD5}...) — формат Dovecot. Порівняння хешів має
-- бути регістрозалежним, звідси _bin на стовпці.
CREATE TABLE IF NOT EXISTS `users` (
  `id`            bigint(21) unsigned NOT NULL AUTO_INCREMENT,
  `last_modified` timestamp    NOT NULL DEFAULT current_timestamp() ON UPDATE current_timestamp(),
  `user`          varchar(64)  NOT NULL DEFAULT '',
  `domain`        varchar(128) NOT NULL,
  -- Короткий логін, не обов'язково пов'язаний з адресою. NULL — вхід лише
  -- за повною адресою.
  --
  -- UNIQUE глобальний, а не на (login, domain): логін без домену і
  -- вводиться без домену, тож двох однакових у БД бути не може — інакше
  -- Dovecot не знав би, чий пароль перевіряти.
  `login`         varchar(64)  DEFAULT NULL,
  `passwd`        varchar(256) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin NOT NULL
                  COMMENT 'хеш зі схемою Dovecot у фігурних дужках',
  -- АБСОЛЮТНИЙ шлях до Maildir, або NULL.
  --
  -- NULL (норма для нових користувачів) означає "обчислити за конвенцією"
  -- — /var/mail/<домен>/<локальна частина>, див. усersdb. Так "додати
  -- користувача" лишається одним INSERT, без можливості тихо помилитись у
  -- шляху.
  --
  -- Заповнюється лише там, де скринька лежить НЕ за конвенцією.
  --
  -- home — NULL означає «за конвенцією» (/var/mail/<домен>/<localpart>),
  -- заповнений — «саме цей шлях».
  --
  -- Причина не стильова. Шлях, що містить `login`, прив'язує скриньку
  -- на диску до значення, яке може змінитись: зміна логіна
  -- перетворила б робочу скриньку на порожню. Конвенція з localpart
  -- такої залежності не має, а localpart уже є частиною адреси.
  -- Безпечність переукладання перевірена на даних: домену, де два
  -- користувачі мали б однаковий localpart, немає ні одного, тож
  -- злиття двох скриньок в одну неможливе.
  `home`          varchar(255) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin DEFAULT NULL,
  -- Ліміт обсягу скриньки В МЕГАБАЙТАХ (двійкових: 1024 = 1 ГіБ).
  -- Значення читає Dovecot через подання `usersdb` нижче, як поле
  -- userdb `quota_storage_size`; груповий дефолт задає QUOTA_DEFAULT
  -- у group.env. Три стани, і вони РІЗНІ:
  --   NULL -> поле не віддається  -> діє груповий дефолт;
  --   0    -> `unlimited`         -> безліміт ЯВНО, попри дефолт групи;
  --   N    -> `<N>M`              -> рівно N мебібайт.
  --
  -- Ліміт обсягу скриньки в МіБ: NULL — дефолт групи (QUOTA_DEFAULT),
  -- 0 — безліміт явно, N — рівно N.
  `quota`         int(10) unsigned DEFAULT NULL,
  `active`        enum('Y','N') DEFAULT 'Y',
  `comment`       tinytext DEFAULT NULL,
  PRIMARY KEY (`id`),
  UNIQUE KEY `eaddress` (`user`,`domain`),
  UNIQUE KEY `login`    (`login`),
  KEY `user` (`user`),
  KEY `domain` (`domain`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- ── Аліаси ──
-- recipients — список отримувачів через кому, як його очікує
-- virtual_alias_maps у Postfix.
CREATE TABLE IF NOT EXISTS `aliases` (
  `id`            bigint(21)   NOT NULL AUTO_INCREMENT,
  `last_modified` timestamp    NOT NULL DEFAULT current_timestamp() ON UPDATE current_timestamp(),
  `local_part`    varchar(64)  NOT NULL DEFAULT '',
  `domain`        varchar(128) NOT NULL DEFAULT '',
  `recipients`    text         DEFAULT NULL,
  PRIMARY KEY (`id`),
  KEY `local_part` (`local_part`,`domain`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- ── Пересилання для конкретної скриньки ──
CREATE TABLE IF NOT EXISTS `userforward` (
  `id`         bigint(21)   NOT NULL AUTO_INCREMENT,
  `local_part` varchar(64)  NOT NULL DEFAULT '',
  `domain`     varchar(128) NOT NULL DEFAULT '',
  `recipients` text         DEFAULT NULL,
  `COMMENT`    tinytext     DEFAULT NULL,
  PRIMARY KEY (`id`),
  KEY `local_part` (`local_part`,`domain`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- Окремої таблиці релейних доменів немає свідомо: LOCAL і RELAY — значення
-- ОДНОГО стовпця `domains.type`, тож взаємно виключні за побудовою. Читає
-- його /etc/postfix/sql/relay_domains.cf, наповнює `mailctl domain add
-- <група> <домен> --type=RELAY`.

-- ── Кому дозволено релеїти за IP/іменем ──
-- Живить mynetworks / check_client_access у Postfix.
-- УВАГА при переносі: у контейнері з ipvlan Postfix бачить справжню
-- IP клієнта (NAT-у немає), тому записи лишаються осмисленими. Але
-- 127.0.0.1 і localhost тепер означають "всередині netns групи",
-- тобто ще й Dovecot з Roundcube. Це той самий trust domain, але
-- знати про це треба.
CREATE TABLE IF NOT EXISTS `relay_from_hosts` (
  `id`            bigint(21)   NOT NULL AUTO_INCREMENT,
  `last_modified` timestamp    NOT NULL DEFAULT current_timestamp() ON UPDATE current_timestamp(),
  `host`          varchar(128) NOT NULL DEFAULT '',
  `comment`       text         NOT NULL,
  PRIMARY KEY (`id`),
  KEY `host` (`host`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- ── Релей за парою відправник/отримувач ──
CREATE TABLE IF NOT EXISTS `relay_from_sender` (
  `id`            bigint(21)   NOT NULL AUTO_INCREMENT,
  `last_modified` timestamp    NOT NULL DEFAULT current_timestamp() ON UPDATE current_timestamp(),
  `host`          varchar(128) DEFAULT NULL,
  `sender`        varchar(128) NOT NULL DEFAULT '',
  `receiver`      varchar(128) NOT NULL DEFAULT '',
  PRIMARY KEY (`id`),
  KEY `host` (`host`),
  KEY `sender` (`sender`),
  KEY `receiver` (`receiver`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- ── Політика за доменом ОТРИМУВАЧА ──
-- ЦЬОГО НА ПРОДІ НЕМАЄ.
--
-- `include_subdomains` замінює ту саму провідну крапку, але явно й в
-- обидва боки: домен сам по собі, піддомени — за прапорцем.
--
-- `source` обов'язковий, і не для краси: історичні записи й
-- імпортований список (cip.gov.ua, 50+ тис. доменів, що оновлюється)
-- мусять жити поряд, не затираючи один одного. Імпорт — синхронізація
-- В МЕЖАХ source: додати нові, прибрати зниклі, чужих не чіпати.
--
-- `action` на РЯДОК, а не на таблицю: у різних джерел політика може
-- відрізнятись, і це поле, а не ще одна таблиця.
--
-- ДЕФОЛТ — REJECT, а не DISCARD: перевірка блокує насамперед власну
-- вихідну пошту, і мовчки з'їдений лист не діагностується ні
-- відправником, ні адміністратором.
--
-- Дефолт колонки взагалі діє лише на голий `INSERT` руками (mailctl
-- завжди передає action явно), і саме тому він мусить бути безпечним:
-- «втрата листа за замовчуванням» — найгірше, що можна тут поставити.
--
-- varchar(255), а не text: це PRIMARY KEY, і саме по ньому б'є запит
-- із main.cf. Пошук там іде ГЕНЕРАЦІЄЮ КАНДИДАТІВ (домен, потім його
-- суфікси), а не LIKE — інакше кожен RCPT давав би повний скан
-- 50 тисяч рядків.
CREATE TABLE IF NOT EXISTS `recipient_policy` (
  `domain`             varchar(255) NOT NULL,
  `include_subdomains` tinyint(1)   NOT NULL DEFAULT 1,
  `action`             varchar(255) NOT NULL
      DEFAULT 'REJECT recipient domain blocked by local policy',
  `source`             varchar(64)  NOT NULL DEFAULT 'local',
  `comment`            text         DEFAULT NULL,
  `updated_at`         timestamp    NOT NULL DEFAULT current_timestamp() ON UPDATE current_timestamp(),
  PRIMARY KEY (`domain`),
  KEY `source` (`source`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- ── abuse_block: тимчасові блокування з терміном дії ──
--
-- Навіщо. Довірені мережі (MYNETWORKS) шлють без пароля, тож заражена
-- машина в них розсилає спам із репутацією сервера. Тимчасове блокування
-- зупиняє її, не звужуючи довіри для решти.
--
-- ДВА SCOPE В ОДНІЙ ТАБЛИЦІ, бо це дві сторони одного інциденту:
--   client — заражена машина (ключ: IP або його префікс);
--   sender — скомпрометований акаунт (ключ: адреса або домен).
-- Окремі таблиці означали б дві схеми, дві команди й два місця, де
-- щось можна забути; різниця між ними — рівно значення одного поля.
--
-- КЛЮЧІ ПІДСТАВЛЯЄ САМ POSTFIX, і тому запит тривіальний:
-- `check_client_access` послідовно пробує `a.b.c.d`, `a.b.c`, `a.b`,
-- `a` — звідси /32, /24, /16, /8 без жодних inet-кастів і без
-- арифметики підмереж; `check_sender_access` — повну адресу, потім
-- домен. Тобто таблиця тримає рядки, а не маски, і пошук б'є по
-- PRIMARY KEY.
--
-- `block_key`, а не `key`: `key` — зарезервоване слово MariaDB.
--
-- `expires_at` — `datetime`, А НЕ `timestamp`, і це не стиль.
-- При `explicit_defaults_for_timestamp = OFF` MariaDB дає ПЕРШОМУ
-- стовпцю TIMESTAMP без явного дефолту одразу
-- `DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP`. Тобто будь-яке
-- оновлення рядка (виправили `reason`) переставило б термін дії на
-- «щойно», і блокування мовчки скінчилось би в ту ж секунду. `datetime`
-- такої автоматики не має взагалі.
--
-- `added_at` лишається `timestamp`, бо дефолт у нього ЯВНИЙ — а явний
-- `DEFAULT CURRENT_TIMESTAMP` без `ON UPDATE` тієї автоматики не тягне.
--
-- ДЕФОЛТ `action` — REJECT із текстом. Те саме правило, що в
-- `recipient_policy`: дефолт стовпця, який керує долею листа, мусить
-- лишати слід. REJECT відмовляє в живій сесії, тобто відправник (а це
-- наш власний абонент) бачить причину й може спитати; DISCARD з'їв би
-- лист мовчки.
--
-- `OK`/`PERMIT` у цій таблиці не має бути НІКОЛИ: рядок із таким
-- action перетворює її на білий список, який коротко замикає всі
-- наступні перевірки в тому ж списку обмежень. `mailctl block` їх не
-- дає вставити.
--
-- РОЗБЛОКУВАННЯ ЯК ОПЕРАЦІЇ НЕ ІСНУЄ: рядок просто перестає матчитись,
-- бо запит має `expires_at > NOW`. Четвертої ручної операції через це не
-- з'являється. `block del` існує для іншого випадку — заблокували не те,
-- і чекати не можна.
--
-- Прострочені рядки лишаються в таблиці свідомо: це єдина історія
-- інцидентів, яка в нас є, і коштує вона байтів.
CREATE TABLE IF NOT EXISTS `abuse_block` (
  `scope`      varchar(16)  NOT NULL,
  `block_key`  varchar(255) NOT NULL,
  `action`     varchar(255) NOT NULL
      DEFAULT 'REJECT temporarily blocked for abuse',
  `reason`     text         DEFAULT NULL,
  `expires_at` datetime     NOT NULL,
  `added_by`   varchar(64)  DEFAULT NULL,
  `added_at`   timestamp    NOT NULL DEFAULT current_timestamp(),
  PRIMARY KEY (`scope`, `block_key`),
  KEY `expires_at` (`expires_at`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- ── generic_map: переписування адрес на ВИХОДІ (generic(5)) ─────────
--
-- ЩО ЦЕ ЛІКУЄ. Сусідній вузол у довіреній мережі шле пошту з
-- конвертом у домені, якого в DNS немає (`root@pve2.plant.example`).
-- Поки перевірки відправника не було, це ходило роками; з
-- `reject_unknown_sender_domain` приймач віддає
-- `450 Sender address rejected: Domain not found`, і лист помирає в
-- черзі по п'яти добах. Виняток у `check_sender_access` тут
-- неправильний двічі: він дав би `OK`, тобто білий список (та сама
-- заборона, що в `policy` і `block`), і не змінив би того, через що
-- лист відкидають — непридатного домену у конверті.
-- `smtp_generic_maps` міняє саму адресу, і робить це там, де ми
-- пересилаємо лист ДАЛІ.
--
-- Чому SQL, а не `hash:`: файлова мапа вимагала б `postmap` після кожної
-- правки, а рядок у таблиці діє одразу.
--
-- `source` НЕМАЄ навмисно, на відміну від `recipient_policy`: там
-- поле існує рівно заради синхронізації зовнішнього списку на 50
-- тисяч рядків. Тут усі записи ручні, і друге поле, яке ніхто не
-- заповнює, лише робить вигляд, що імпорт є.
--
-- ДОПУСТИМІ ФОРМИ `pattern` — тільки `user@domain` і `@domain`.
-- generic(5) знає третю, голий localpart, і її ми НЕ дозволяємо:
-- вона діє лише коли домен адреси дорівнює `$myorigin` (у нас це
-- домен із `POSTMASTER_ADDRESS`), входить у `mydestination`
-- (порожній) або в `inet_interfaces`. Тобто рядок `root` переписував
-- би пошту ОДНОГО з доменів групи й мовчки не діяв на решту — з
-- таблиці цього не видно ніяк.
--
-- `result` — ЛИШЕ повна адреса: форма `@domain` зберігала б localpart і
-- перетворювала б root@ на адресу, існування якої ніхто не перевіряв.
--
-- ПЕРЕПИСУЄТЬСЯ Й ЗАГОЛОВОК, не лише конверт, І НЕ ЛИШЕ
-- ВІДПРАВНИК: generic(5) застосовується і до відправника, і до
-- отримувача, у конверті й у заголовках. Саме тому запобіжник на
-- власний домен несучий — рядок `@ourdomain -> x` переписав би ще й
-- отримувачів у цьому домені при вихідній доставці. Для рядка на
-- ЧУЖИЙ домен це безпечно: отримувач у ньому нам не трапляється.
-- Для відправника це тут на користь: інакше `From:` лишався б у
-- домені, який не існує, і DMARC приймача падав би вже на
-- вирівнюванні. Ціна названа: отримувач бачить переписану адресу, а
-- не оригінальну. Для службових звітів це радше плюс (видно, яким
-- каналом лист прийшов), для людської пошти — причина не ставити
-- сюди рядків на власні домени без потреби.
--
-- ДІЄ ЛИШЕ НА ВИХІДНУ ПОШТУ (`smtp(8)`), і це межа механізму. Там,
-- де ми ПРИЙМАЄМО лист і відмовляємо на RCPT, переписування не
-- відбувається взагалі — відмова йде раніше. Тобто на вузлі, що
-- відмовляє, цю таблицю заповнювати марно; заповнювати треба на
-- тому, через кого лист ідемо далі.
--
-- ЦІНА МЕРТВОЇ МАПИ ВИЩА, ніж у `recipient_policy`: збій мапи
-- переписування адрес Postfix трактує як тимчасову помилку й
-- ВІДКЛАДАЄ лист, тобто вся вихідна пошта групи осідає в `deferred`.
-- Тому entrypoint підключає `smtp_generic_maps` лише після того, як
-- сам опитає мапу (`probe_sql_map`) — той самий прийом, що для
-- `recipient_policy` і `relay_domains`.
CREATE TABLE IF NOT EXISTS `generic_map` (
  `pattern`    varchar(255) NOT NULL,
  `result`     varchar(255) NOT NULL,
  `comment`    text         DEFAULT NULL,
  `updated_at` timestamp    NOT NULL DEFAULT current_timestamp() ON UPDATE current_timestamp(),
  PRIMARY KEY (`pattern`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- ── Подання, до яких ходять Postfix і Dovecot ──
-- Саме вони, а не таблиці, є контрактом: user тут — повний email,
-- тобто логін = адреса. Неактивні скриньки з usersdb зникають, і
-- автентифікація для них просто не знаходить запису.
--
-- SQL SECURITY INVOKER: права перевіряються за тим, хто робить SELECT.
-- Отже поштовому користувачеві БД потрібен SELECT і на базові
-- таблиці, не лише на подання. З DEFINER було б навпаки, але DEFINER
-- прив'язує подання до конкретного облікового запису MySQL, якого у
-- свіжому контейнері немає.

CREATE OR REPLACE
  SQL SECURITY INVOKER
  VIEW `usersdb` AS
    SELECT CONCAT(`users`.`user`, '@', `users`.`domain`) AS `user`,
           -- Фолбек на email навмисно: тоді запит Dovecot
           -- (user = ? OR login = ?) працює однаково в групах, де
           -- короткого логіна немає, і стовпець можна не заповнювати.
           COALESCE(NULLIF(`users`.`login`, ''),
                    CONCAT(`users`.`user`, '@', `users`.`domain`))
                                                         AS `login`,
           `users`.`domain`                              AS `domain`,
           `users`.`passwd`                              AS `password`,
           COALESCE(NULLIF(`users`.`home`, ''),
                    CONCAT('/var/mail/', `users`.`domain`, '/',
                           `users`.`user`))              AS `userdb_home`,
           -- Ліміт обсягу для Dovecot. Ім'я поля — канонічне ім'я параметра.
           --
           -- NULL тут НЕ дорівнює нулю: порожнє поле Dovecot просто не отримує, і
           -- діє груповий дефолт.
           CASE
               WHEN `users`.`quota` IS NULL THEN NULL
               WHEN `users`.`quota` = 0     THEN 'unlimited'
               ELSE CONCAT(`users`.`quota`, 'M')
           END                                           AS `quota_storage_size`
      FROM `users`
     WHERE `users`.`active` = 'Y';

-- ── Перевірки ──
--
-- 1. ХТО ЛЕЖИТЬ НЕ ЗА КОНВЕНЦІЄЮ. Таким потрібен заповнений home:
--
--   SELECT CONCAT(`user`,'@',`domain`) AS email, `home`
--     FROM `users`
--    WHERE `home` IS NOT NULL AND `home` <> ''
--      AND `home` <> CONCAT('/var/mail/',`domain`,'/',`user`);
--
-- Заповнений home береться як є.
--
-- 2. КОЛІЗІЯ КОРОТКОГО ЛОГІНА З ЧУЖОЮ АДРЕСОЮ. Якщо login='office'
-- належить скриньці account@, а скринька office@ існує окремо, власник
-- логіна, увівши office@<домен>, потрапляє в ЧУЖИЙ рядок і отримує
-- «пароль не підходить» без видимої причини. `mailctl user add` такий
-- логін не дає створити.
--
--   SELECT u.`login`, CONCAT(u.`user`,'@',u.`domain`) AS його_скринька,
--          CONCAT(v.`user`,'@',v.`domain`)            AS чужа_скринька
--     FROM `users` u
--     JOIN `users` v ON v.`user` = u.`login` AND v.`id` <> u.`id`
--    WHERE u.`login` IS NOT NULL;

CREATE OR REPLACE
  SQL SECURITY INVOKER
  VIEW `aliasesview` AS
    SELECT CONCAT(`aliases`.`local_part`, '@', `aliases`.`domain`) AS `alias`,
           `aliases`.`recipients`                                  AS `email`
      FROM `aliases`;
