-- Додає generic_map (переписування адрес на виході) до ВЖЕ ЗАПУЩЕНОЇ
-- групи.
--
-- Навіщо окремий файл: _schemas/.../01-schema.sql виконується лише при
-- ПЕРШОМУ старті MariaDB. На групі з живою поштою том знести не можна,
-- тож нова таблиця мусить доїхати окремо.
--
-- ПОРЯДОК: цей файл, потім `./mailctl reload <група> postfix`.
-- Навпаки не зламається, але й не подіє: entrypoint опитує мапу при
-- старті й, не знайшовши таблиці, `smtp_generic_maps` не підключає
-- взагалі — тобто пошта ходить, переписування просто немає. Це
-- свідома несиметрія: ціна «не переписуємо» — кілька відкинутих
-- листів на сусідньому вузлі, ціна «мапа підключена, таблиці немає» —
-- ВСЯ вихідна пошта групи в `deferred`.
--
-- Порожня таблиця = нуль ефекту, тож застосовувати її можна на будь-яку
-- групу наперед. Саме так і задумано: механізм штатний на всіх стеках,
-- а різниця між групами — рядки в таблиці (та сама конструкція, що
-- `recipient_policy` і резервний MX).
--
-- Коментарі до полів і обґрунтування форм ключа — у
-- _schemas/mysql-mail/01-schema.sql, поруч із самою таблицею.

CREATE TABLE IF NOT EXISTS `generic_map` (
  `pattern`    varchar(255) NOT NULL,
  `result`     varchar(255) NOT NULL,
  `comment`    text         DEFAULT NULL,
  `updated_at` timestamp    NOT NULL DEFAULT current_timestamp() ON UPDATE current_timestamp(),
  PRIMARY KEY (`pattern`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;
