-- Все тестовые строки откатываются в конце файла.
BEGIN ISOLATION LEVEL READ COMMITTED;
SET LOCAL plpgsql.check_asserts = on;

-- Общие тестовые данные.
INSERT INTO don.employee
    (employee_id, personnel_number, position_id, last_name, first_name,
     patronymic, passport_series, passport_number, address, phone, hired_on)
SELECT e.employee_id, e.personnel, p.position_id, 'Тестов', 'Иван', 'Иванович',
       'ЛР6', e.personnel, 'Учебный адрес', '000', CURRENT_DATE - 1000
FROM (VALUES
    (-600, 'ЛР6-К', 'Координатор'),
    (-601, 'ЛР6-Д1', 'Диспетчер'),
    (-602, 'ЛР6-С', 'Кладовщик'),
    (-603, 'ЛР6-Д2', 'Диспетчер')
) e(employee_id, personnel, position_name)
JOIN don.position p ON p.name = e.position_name;

INSERT INTO don.supplier
    (supplier_id, license_number, company_name, legal_address, phone,
     contact_last_name, contact_first_name, contact_patronymic)
VALUES (-600, 'ЛР6-Л', 'Поставщик ЛР6', 'Учебный адрес', '000', 'Тестов', 'Иван', 'Иванович');

INSERT INTO don.trading_enterprise
    (enterprise_id, enterprise_number, name, enterprise_type, address, phone,
     director_last_name, director_first_name, director_patronymic)
VALUES (-600, 'ЛР6-600', 'Предприятие ЛР6', 'Универсальное',
        'Учебный адрес', '000', 'Тестов', 'Иван', 'Иванович');

INSERT INTO don.product
    (product_id, category_id, name, article, packaging, manufacturer, weight, length, width, height)
SELECT p.product_id, c.category_id, 'ЛР6 ' || p.label, 'ЛР6-' || p.label, 'Шт.', 'Тест', 1, 1, 1, 1
FROM (VALUES (-601, 'A'), (-602, 'B'), (-603, 'C'), (-604, 'D'), (-605, 'E')) p(product_id, label)
CROSS JOIN (
    SELECT category_id FROM don.product_category ORDER BY category_id LIMIT 1
) c;

INSERT INTO don.supplier_offer (supplier_id, product_id, current_supply_price)
SELECT -600, product_id, 100
FROM don.product WHERE product_id BETWEEN -605 AND -601;

INSERT INTO don.supply_agreement (agreement_id, supplier_id, coordinator_id, created_at, valid_until)
VALUES (-600, -600, -600, LOCALTIMESTAMP - INTERVAL '1 year', CURRENT_DATE - 1);

INSERT INTO don.agreement_line (agreement_id, product_id, supply_price, ordered_quantity, first_delivery_deadline)
VALUES
    (-600, -601, 80, 200, CURRENT_DATE - 310),
    (-600, -602, 80, 200, CURRENT_DATE - 310),
    (-600, -603, 80, 100, CURRENT_DATE - 310),
    (-600, -604, 80,  10, CURRENT_DATE - 310),
    (-600, -605, 80,  10, CURRENT_DATE - 310);

INSERT INTO don.invoice
    (internal_number, supplier_document_number, supplier_id, agreement_id, accepted_by_id, delivery_date)
SELECT 'ЛР6-Н' || n, 'Накладная ЛР6 ' || n, -600, -600, -602,
       CASE WHEN n = 0 THEN CURRENT_DATE - 300 ELSE CURRENT_DATE - 2 END
FROM GENERATE_SERIES(0, 3) n;

INSERT INTO don.invoice_line (internal_number, product_id, accepted_quantity)
VALUES ('ЛР6-Н0', -601, 130), ('ЛР6-Н0', -602, 112.5), ('ЛР6-Н0', -603, 51),
       ('ЛР6-Н0', -604, 5), ('ЛР6-Н0', -605, 4);

INSERT INTO don.transfer_document (document_number, enterprise_id, dispatcher_id, created_at)
VALUES
    ('ЛР6-ИСТОРИЯ', -600, -603, LOCALTIMESTAMP - INTERVAL '3 months'),
    ('ЛР6-СВЕЖИЙ', -600, -601, LOCALTIMESTAMP);

INSERT INTO don.transfer_line (document_number, product_id, transferred_quantity, sale_price)
VALUES ('ЛР6-ИСТОРИЯ', -601, 120, 90), ('ЛР6-ИСТОРИЯ', -602, 100, 90),
       ('ЛР6-СВЕЖИЙ', -603, 48, 90);

INSERT INTO don.writeoff_document (writeoff_id, reason_id, responsible_employee_id, writeoff_date)
SELECT -600, reason_id, -602, CURRENT_DATE - 1
FROM don.writeoff_reason WHERE short_name = 'Повреждение';

INSERT INTO don.writeoff_line (writeoff_id, product_id, written_off_quantity)
VALUES (-600, -601, 4);

-- Процедура 1. Положительный, отрицательные и граничный сценарии.
DO $$
DECLARE
    v_agreement_id integer;
BEGIN
    BEGIN
        CALL don.create_supply_agreement('Поставщик ЛР6', 'ЛР6-С');
        RAISE EXCEPTION 'П1: кладовщик принят как координатор.';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE 'П1, отказ: %', SQLERRM;
    END;
    ASSERT (SELECT COUNT(*) FROM don.supply_agreement WHERE supplier_id = -600) = 1;

    CALL don.create_supply_agreement('Поставщик ЛР6', 'ЛР6-К');
    SELECT agreement_id INTO STRICT v_agreement_id
    FROM don.supply_agreement
    WHERE supplier_id = -600 AND previous_agreement_id = -600
      AND coordinator_id = -600 AND valid_until = (LOCALTIMESTAMP + INTERVAL '6 months')::date;

    ASSERT (SELECT COUNT(*) FROM don.agreement_line WHERE agreement_id = v_agreement_id) = 2;
    ASSERT (SELECT ordered_quantity FROM don.agreement_line
            WHERE agreement_id = v_agreement_id AND product_id = -601) = 24;
    ASSERT (SELECT ordered_quantity FROM don.agreement_line
            WHERE agreement_id = v_agreement_id AND product_id = -603) = 9;
    ASSERT (SELECT COUNT(*) FROM don.agreement_line WHERE agreement_id = v_agreement_id
            AND first_delivery_deadline = CURRENT_DATE + 14 AND supply_price = 100
            AND delivered_quantity = 0) = 2;
    RAISE NOTICE 'П1, договор № %: %. Товар %: %, остаток % ед., потребность на 3 месяца % ед.',
        v_agreement_id,
        (SELECT STRING_AGG(FORMAT('%s — %s ед.', p.name, l.ordered_quantity), ', ' ORDER BY p.name, p.product_id)
         FROM don.agreement_line l
         JOIN don.product p USING (product_id)
         WHERE l.agreement_id = v_agreement_id),
        (SELECT name FROM don.product WHERE product_id = -602),
        CASE WHEN EXISTS (
            SELECT 1 FROM don.agreement_line
            WHERE agreement_id = v_agreement_id AND product_id = -602
        ) THEN 'включён' ELSE 'исключён' END,
        (SELECT available_quantity FROM don.v_stock_balance WHERE product_id = -602),
        (SELECT SUM(l.transferred_quantity) / 8
         FROM don.transfer_line l
         JOIN don.transfer_document d USING (document_number)
         WHERE l.product_id = -602
           AND d.created_at BETWEEN LOCALTIMESTAMP - INTERVAL '2 years' AND LOCALTIMESTAMP);

    BEGIN
        CALL don.create_supply_agreement('Поставщик ЛР6', 'ЛР6-К');
        RAISE EXCEPTION 'П1: создан договор с пересекающимся сроком.';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE 'П1, повторный вызов: %', SQLERRM;
    END;
    ASSERT (SELECT COUNT(*) FROM don.supply_agreement WHERE supplier_id = -600) = 2;
END;
$$;

-- Триггер 2. Многорядная вставка проверяется целиком.
DO $$
BEGIN
    INSERT INTO don.invoice_line (internal_number, product_id, accepted_quantity)
    VALUES ('ЛР6-Н1', -604, 2);

    ASSERT (SELECT delivered_quantity FROM don.agreement_line
            WHERE agreement_id = -600 AND product_id = -604) = 7;
    RAISE NOTICE 'Т2, принято: %',
        (SELECT FORMAT('по товару %s поступило %s из %s ед.',
                       p.name, l.delivered_quantity, l.ordered_quantity)
         FROM don.agreement_line l
         JOIN don.product p USING (product_id)
         WHERE l.agreement_id = -600 AND l.product_id = -604);

    BEGIN
        INSERT INTO don.invoice_line (internal_number, product_id, accepted_quantity)
        VALUES ('ЛР6-Н2', -605, 1), ('ЛР6-Н2', -604, 2), ('ЛР6-Н3', -604, 2);
        RAISE EXCEPTION 'Т2: разрешено превышение количества по договору.';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE 'Т2, отказ: %', SQLERRM;
    END;
    ASSERT NOT EXISTS (SELECT 1 FROM don.invoice_line WHERE internal_number IN ('ЛР6-Н2', 'ЛР6-Н3'));
    ASSERT (SELECT delivered_quantity FROM don.agreement_line
            WHERE agreement_id = -600 AND product_id = -605) = 4;

    INSERT INTO don.invoice_line (internal_number, product_id, accepted_quantity)
    VALUES ('ЛР6-Н2', -604, 1), ('ЛР6-Н3', -604, 2);

    ASSERT (SELECT delivered_quantity FROM don.agreement_line
            WHERE agreement_id = -600 AND product_id = -604) = 10;
    RAISE NOTICE 'Т2, граница: принято строк — %, %',
        (SELECT COUNT(*) FROM don.invoice_line WHERE internal_number IN ('ЛР6-Н2', 'ЛР6-Н3')),
        (SELECT FORMAT('по товару %s поступило %s из %s ед.',
                       p.name, l.delivered_quantity, l.ordered_quantity)
         FROM don.agreement_line l
         JOIN don.product p USING (product_id)
         WHERE l.agreement_id = -600 AND l.product_id = -604);
END;
$$;

INSERT INTO don.transfer_document (document_number, enterprise_id, dispatcher_id, created_at)
SELECT 'ЛР6-П' || n, -600, -603, LOCALTIMESTAMP - INTERVAL '1 day'
FROM GENERATE_SERIES(1, 3) n;

-- Триггер 3. Проверка остатка и атомарного отката нескольких строк.
DO $$
BEGIN
    INSERT INTO don.transfer_line (document_number, product_id, transferred_quantity, sale_price)
    VALUES ('ЛР6-П1', -604, 2, 90);

    ASSERT (SELECT available_quantity FROM don.v_stock_balance WHERE product_id = -604) = 8;
    RAISE NOTICE 'Т3, принято: %',
        (SELECT FORMAT('передано %s ед. товара %s, осталось %s ед.',
                       l.transferred_quantity, p.name, b.available_quantity)
         FROM don.transfer_line l
         JOIN don.product p USING (product_id)
         JOIN don.v_stock_balance b USING (product_id)
         WHERE l.document_number = 'ЛР6-П1' AND l.product_id = -604);

    BEGIN
        INSERT INTO don.transfer_line (document_number, product_id, transferred_quantity, sale_price)
        VALUES ('ЛР6-П2', -605, 1, 90), ('ЛР6-П2', -604, 5, 90), ('ЛР6-П3', -604, 4, 90);
        RAISE EXCEPTION 'Т3: разрешена передача сверх остатка.';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE 'Т3, отказ: %', SQLERRM;
    END;
    ASSERT NOT EXISTS (SELECT 1 FROM don.transfer_line WHERE document_number IN ('ЛР6-П2', 'ЛР6-П3'));
    ASSERT (SELECT available_quantity FROM don.v_stock_balance WHERE product_id = -604) = 8;

    INSERT INTO don.transfer_line (document_number, product_id, transferred_quantity, sale_price)
    VALUES ('ЛР6-П2', -605, 4, 90), ('ЛР6-П2', -604, 5, 90), ('ЛР6-П3', -604, 3, 90);

    ASSERT (SELECT COUNT(*) FROM don.v_stock_balance
            WHERE product_id IN (-604, -605) AND available_quantity = 0) = 2;
    RAISE NOTICE 'Т3, граница: принято строк — %. Остатки: %.',
        (SELECT COUNT(*) FROM don.transfer_line WHERE document_number IN ('ЛР6-П2', 'ЛР6-П3')),
        (SELECT STRING_AGG(FORMAT('%s — %s ед.', p.name, b.available_quantity), ', ' ORDER BY p.name, p.product_id)
         FROM don.v_stock_balance b
         JOIN don.product p USING (product_id)
         WHERE b.product_id IN (-604, -605));
END;
$$;

-- Процедура 2. Полная и частичная передача, ошибки и нулевой остаток.
DO $$
DECLARE
    v_message text;
    v_document_number text;
    v_document_count bigint;
BEGIN
    SELECT COUNT(*) INTO v_document_count FROM don.transfer_document WHERE enterprise_id = -600;

    BEGIN
        CALL don.create_transfer_document('ЛР6-600', ARRAY[ROW(-601, 0)::don.transfer_item], v_message);
        RAISE EXCEPTION 'П2: принято нулевое количество.';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE 'П2, отказ: %', SQLERRM;
    END;
    ASSERT (SELECT COUNT(*) FROM don.transfer_document WHERE enterprise_id = -600) = v_document_count;

    CALL don.create_transfer_document('ЛР6-600', ARRAY[ROW(-601, 2)::don.transfer_item], v_message);
    RAISE NOTICE 'П2, полная передача: %', v_message;
    ASSERT v_message LIKE '%Все товары переданы полностью.%';
    v_document_number := SPLIT_PART(v_message, ' ', 3);
    ASSERT (SELECT dispatcher_id FROM don.transfer_document WHERE document_number = v_document_number) = -601;
    ASSERT (SELECT transferred_quantity FROM don.transfer_line
            WHERE document_number = v_document_number AND product_id = -601) = 2;
    ASSERT (SELECT available_quantity FROM don.v_stock_balance WHERE product_id = -601) = 4;

    CALL don.create_transfer_document('ЛР6-600', ARRAY[
        ROW(-601, 3)::don.transfer_item,
        ROW(-601, 4)::don.transfer_item,
        ROW(-602, 12.5)::don.transfer_item,
        ROW(-604, 1)::don.transfer_item
    ], v_message);
    RAISE NOTICE 'П2, частичная передача: %', v_message;
    ASSERT v_message LIKE '%Передача частичная.%';
    ASSERT v_message LIKE '%товар -601)%' AND v_message LIKE '%товар -604)%';
    v_document_number := SPLIT_PART(v_message, ' ', 3);
    ASSERT (SELECT COUNT(*) FROM don.transfer_line WHERE document_number = v_document_number) = 2;
    ASSERT (SELECT transferred_quantity FROM don.transfer_line
            WHERE document_number = v_document_number AND product_id = -601) = 4;
    ASSERT (SELECT transferred_quantity FROM don.transfer_line
            WHERE document_number = v_document_number AND product_id = -602) = 12.5;
    ASSERT (SELECT COUNT(*) FROM don.v_stock_balance
            WHERE product_id IN (-601, -602) AND available_quantity = 0) = 2;

    CALL don.create_transfer_document('ЛР6-600', ARRAY[ROW(-604, 1)::don.transfer_item], v_message);
    RAISE NOTICE 'П2, нулевой остаток: %', v_message;
    ASSERT v_message LIKE 'Документ не создан.%';
    ASSERT (SELECT COUNT(*) FROM don.transfer_document WHERE enterprise_id = -600) = v_document_count + 2;
END;
$$;

ROLLBACK;

-- Товар | product_id | Заказано по старому договору | Поступило по ЛР6-Н0 | Уже передано | Списано | Остаток перед проверками
-- A     | -601       | 200                          | 130                 | 120          | 4       | 6
-- B     | -602       | 200                          | 112,5               | 100          | 0       | 12,5
-- C     | -603       | 100                          | 51                  | 48           | 0       | 3
-- D     | -604       | 10                           | 5                   | 0            | 0       | 5
-- E     | -605       | 10                           | 4                   | 0            | 0       | 4