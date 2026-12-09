-- Пересоздаётся только схема проекта. Все её данные будут удалены.
-- Запускайте через rebuild.sh: там reset и наполнение объединены в транзакцию.
DROP SCHEMA IF EXISTS don CASCADE;
CREATE SCHEMA don;
