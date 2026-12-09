-- Стабильные ID справочников нужны генератору; этот файл запускается после reset.
INSERT INTO don.position (position_id, name) VALUES
    (1, 'Координатор'), (2, 'Кладовщик'), (3, 'Диспетчер'), (4, 'Заведующий отделом');

INSERT INTO don.product_category (category_id, name, description) VALUES
    (1, 'Продукты питания', 'Промышленно изготовленные пищевые товары'),
    (2, 'Бытовая химия', 'Средства ухода и уборки'),
    (3, 'Канцелярия', 'Письменные и офисные принадлежности'),
    (4, 'Электротовары', 'Бытовые электрические изделия'),
    (5, 'Текстиль', 'Текстильные изделия'),
    (6, 'Хозяйственные товары', NULL);

INSERT INTO don.writeoff_reason (reason_id, short_name, description) VALUES
    (1, 'Недостача', 'Недостача, выявленная при учёте'),
    (2, 'Просрок', 'Истечение срока годности'),
    (3, 'Повреждение', 'Повреждение товара'),
    (4, 'Иная причина', 'Причина обязательно уточняется в документе списания');

-- Следующая автоматическая вставка не должна повторить явно заданные ID.
SELECT setval(pg_get_serial_sequence('don.position', 'position_id'),
              (SELECT max(position_id) FROM don.position), true);
SELECT setval(pg_get_serial_sequence('don.product_category', 'category_id'),
              (SELECT max(category_id) FROM don.product_category), true);
SELECT setval(pg_get_serial_sequence('don.writeoff_reason', 'reason_id'),
              (SELECT max(reason_id) FROM don.writeoff_reason), true);
