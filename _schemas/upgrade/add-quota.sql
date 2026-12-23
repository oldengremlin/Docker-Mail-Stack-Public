-- Вмикає облік квот у ВЖЕ ЗАПУЩЕНІЙ групі: міняє дефолт стовпця
-- `users`.`quota` і додає поле `quota_storage_size` у подання
-- `usersdb`, звідки його читає Dovecot.
--
-- Навіщо окремий файл: _schemas/.../01-schema.sql виконується лише при
-- ПЕРШОМУ старті MariaDB. На групі з живою поштою том знести не можна.
--
-- ПОРЯДОК: цей файл, потім `./mailctl reload <група> dovecot`.
-- Навпаки не зламається й не подіє: Dovecot запитує стовпець, якого в
-- поданні ще немає, і userdb віддає помилку — тобто пошта СТАНЕ. Саме
-- тому патч іде першим, а не «коли зручно».
--
-- ЩО ЦЕ РОБИТЬ ІЗ ЖИВИМИ ДАНИМИ: нічого. Дефолт стовпця діє лише на
-- майбутні INSERT без явного значення, а наявні рядки лишаються як є.
-- І це саме те місце, де треба зупинитись і подивитись:
--
--   SELECT quota, COUNT(*) FROM users GROUP BY quota;
--
-- Значення, менше за поточний обсяг скриньки, зупиняє доставку одразу
-- після вмикання квот. Зняти всі персональні ліміти можна одною командою,
-- і вона не руйнівна (NULL = «бери дефолт групи»):
--
--   ./mailctl quota <група> --clear
--
-- Коментарі до трьох станів квоти — у _schemas/mysql-mail/01-schema.sql,
-- поруч зі стовпцем.

ALTER TABLE `users`
  MODIFY `quota` int(10) unsigned DEFAULT NULL;

CREATE OR REPLACE
  SQL SECURITY INVOKER
  VIEW `usersdb` AS
    SELECT CONCAT(`users`.`user`, '@', `users`.`domain`) AS `user`,
           COALESCE(NULLIF(`users`.`login`, ''),
                    CONCAT(`users`.`user`, '@', `users`.`domain`))
                                                         AS `login`,
           `users`.`domain`                              AS `domain`,
           `users`.`passwd`                              AS `password`,
           COALESCE(NULLIF(`users`.`home`, ''),
                    CONCAT('/var/mail/', `users`.`domain`, '/',
                           `users`.`user`))              AS `userdb_home`,
           CASE
               WHEN `users`.`quota` IS NULL THEN NULL
               WHEN `users`.`quota` = 0     THEN 'unlimited'
               ELSE CONCAT(`users`.`quota`, 'M')
           END                                           AS `quota_storage_size`
      FROM `users`
     WHERE `users`.`active` = 'Y';
