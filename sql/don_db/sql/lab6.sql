BEGIN;

-- Один формат элемента массива для процедуры передачи.
DO $$
BEGIN
    IF to_regtype('don.transfer_item') IS NULL THEN
        CREATE TYPE don.transfer_item AS (product_id integer, quantity numeric);
    END IF;
END;
$$;

CREATE SEQUENCE IF NOT EXISTS don.lab6_transfer_number_seq;

-- Блокировка действует до конца транзакции. После ожидания запросы
-- должны видеть изменения, зафиксированные предыдущей транзакцией.
CREATE OR REPLACE FUNCTION don.lab6_lock()
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    IF current_setting('transaction_isolation') NOT IN ('read committed', 'read uncommitted') THEN
        RAISE EXCEPTION 'Для операций ЛР 6 используйте уровень изоляции READ COMMITTED.';
    END IF;

    PERFORM pg_advisory_xact_lock(6, 12);
END;
$$;

-- Триггер 2. Проверяем общее поступление по товару и договору.
CREATE OR REPLACE FUNCTION don.lab6_check_invoice_lines()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    item record;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM new_rows) THEN
        RETURN NULL;
    END IF;

    PERFORM don.lab6_lock();

    FOR item IN
        SELECT affected.agreement_id, affected.product_id,
               d.ordered_quantity, d.actual_delivered_quantity
        FROM (
            SELECT DISTINCT i.agreement_id, n.product_id
            FROM new_rows n
            JOIN don.invoice i USING (internal_number)
        ) affected
        LEFT JOIN don.v_agreement_delivery d USING (agreement_id, product_id)
        ORDER BY affected.agreement_id, affected.product_id
    LOOP
        IF item.ordered_quantity IS NULL THEN
            RAISE EXCEPTION 'По договору № % товар % не предусмотрен.',
                item.agreement_id, item.product_id
                USING ERRCODE = 'check_violation';
        END IF;

        IF item.actual_delivered_quantity > item.ordered_quantity THEN
            RAISE EXCEPTION 'Договор № %, товар %: всего поступило %, по договору заказано %.',
                item.agreement_id, item.product_id,
                item.actual_delivered_quantity, item.ordered_quantity
                USING ERRCODE = 'check_violation';
        END IF;

        -- Поддерживаем поле «Суммарно поставлено» из схемы ЛР 4.
        UPDATE don.agreement_line
        SET delivered_quantity = item.actual_delivered_quantity
        WHERE agreement_id = item.agreement_id AND product_id = item.product_id;
    END LOOP;

    RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS lab6_trigger_2 ON don.invoice_line;
CREATE TRIGGER lab6_trigger_2
AFTER INSERT ON don.invoice_line
REFERENCING NEW TABLE AS new_rows
FOR EACH STATEMENT
EXECUTE FUNCTION don.lab6_check_invoice_lines();

-- Триггер 3. По ТЗ сравниваем все передачи со всеми поступлениями.
CREATE OR REPLACE FUNCTION don.lab6_check_transfer_lines()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    item record;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM new_rows) THEN
        RETURN NULL;
    END IF;

    PERFORM don.lab6_lock();

    SELECT n.product_id, n.requested_quantity,
           b.received_quantity - b.transferred_quantity + n.requested_quantity AS available_before
    INTO item
    FROM (
        SELECT product_id, SUM(transferred_quantity) AS requested_quantity
        FROM new_rows
        GROUP BY product_id
    ) n
    JOIN don.v_stock_balance b USING (product_id)
    WHERE b.transferred_quantity > b.received_quantity
    ORDER BY n.product_id
    LIMIT 1;

    IF FOUND THEN
        RAISE EXCEPTION 'Товар %: запрошено %, доступно %.',
            item.product_id, item.requested_quantity, item.available_before
            USING ERRCODE = 'check_violation';
    END IF;

    RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS lab6_trigger_3 ON don.transfer_line;
CREATE TRIGGER lab6_trigger_3
AFTER INSERT ON don.transfer_line
REFERENCING NEW TABLE AS new_rows
FOR EACH STATEMENT
EXECUTE FUNCTION don.lab6_check_transfer_lines();

-- Процедура 1. Координатор задаётся табельным номером.
CREATE OR REPLACE PROCEDURE don.create_supply_agreement(
    IN p_supplier_name text,
    IN p_coordinator_number text
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_supplier_id integer;
    v_supplier_count bigint;
    v_coordinator_id integer;
    v_previous_id integer;
    v_agreement_id integer;
    v_now timestamp := LOCALTIMESTAMP;
    v_valid_until date := (v_now + INTERVAL '6 months')::date;
    item record;
BEGIN
    SELECT MIN(supplier_id), COUNT(*) INTO v_supplier_id, v_supplier_count
    FROM don.supplier
    WHERE company_name = BTRIM(p_supplier_name);

    IF v_supplier_count <> 1 THEN
        RAISE EXCEPTION 'Поставщик «%» не найден или название неоднозначно.', p_supplier_name
            USING ERRCODE = 'check_violation';
    END IF;

    SELECT e.employee_id INTO v_coordinator_id
    FROM don.employee e
    JOIN don.position p USING (position_id)
    WHERE e.personnel_number = BTRIM(p_coordinator_number) AND p.name = 'Координатор';

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Координатор с табельным номером «%» не найден.', p_coordinator_number
            USING ERRCODE = 'check_violation';
    END IF;

    PERFORM don.lab6_lock();

    SELECT agreement_id INTO v_previous_id
    FROM don.supply_agreement
    WHERE supplier_id = v_supplier_id AND created_at < v_now
    ORDER BY created_at DESC, agreement_id DESC
    LIMIT 1;

    FOR item IN
        WITH supplied_products AS (
            SELECT DISTINCT l.product_id
            FROM don.invoice_line l
            JOIN don.invoice i USING (internal_number)
            WHERE i.supplier_id = v_supplier_id
              AND i.delivery_date BETWEEN (v_now - INTERVAL '2 years')::date AND v_now::date
        ),
        sales AS (
            SELECT l.product_id, SUM(l.transferred_quantity) AS sold_quantity
            FROM don.transfer_line l
            JOIN don.transfer_document d USING (document_number)
            JOIN supplied_products s USING (product_id)
            WHERE d.created_at BETWEEN v_now - INTERVAL '2 years' AND v_now
            GROUP BY l.product_id
        )
        -- Три месяца = 1/8 от продаж за 24 месяца, шесть = 1/4.
        SELECT s.product_id, o.current_supply_price AS price,
               CEIL((s.sold_quantity / 4 - b.available_quantity) * 1000) / 1000 AS quantity
        FROM sales s
        JOIN don.v_stock_balance b USING (product_id)
        LEFT JOIN don.supplier_offer o
            ON o.supplier_id = v_supplier_id AND o.product_id = s.product_id
        WHERE b.available_quantity < s.sold_quantity / 8
        ORDER BY s.product_id
    LOOP
        IF item.price IS NULL THEN
            RAISE EXCEPTION 'У поставщика «%» отсутствует действующая цена товара %.',
                p_supplier_name, item.product_id
                USING ERRCODE = 'check_violation';
        END IF;

        IF EXISTS (
            SELECT 1
            FROM don.supply_agreement a
            JOIN don.agreement_line l USING (agreement_id)
            WHERE a.supplier_id = v_supplier_id AND l.product_id = item.product_id
              AND a.created_at::date <= v_valid_until AND a.valid_until >= v_now::date
        ) THEN
            RAISE EXCEPTION 'Для товара % уже есть договор этого поставщика с пересекающимся сроком.',
                item.product_id
                USING ERRCODE = 'check_violation';
        END IF;

        IF v_agreement_id IS NULL THEN
            INSERT INTO don.supply_agreement
                (supplier_id, coordinator_id, previous_agreement_id, created_at, valid_until)
            VALUES
                (v_supplier_id, v_coordinator_id, v_previous_id, v_now, v_valid_until)
            RETURNING agreement_id INTO v_agreement_id;
        END IF;

        INSERT INTO don.agreement_line
            (agreement_id, product_id, supply_price, ordered_quantity, first_delivery_deadline)
        VALUES
            (v_agreement_id, item.product_id, item.price, item.quantity, v_now::date + 14);
    END LOOP;

    IF v_agreement_id IS NULL THEN
        RAISE NOTICE 'Договор не создан: нет товаров с расходом и запасом менее чем на три месяца.';
    ELSE
        RAISE NOTICE 'Создан договор № %. Первая поставка %, договор действует до %.',
            v_agreement_id, v_now::date + 14, v_valid_until;
    END IF;
END;
$$;

-- Процедура 2. Повторяющиеся товары в массиве суммируются.
CREATE OR REPLACE PROCEDURE don.create_transfer_document(
    IN p_enterprise_number text,
    IN p_items don.transfer_item[],
    OUT p_message text
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_enterprise_id integer;
    v_enterprise_count bigint;
    v_enterprise_type text;
    v_dispatcher_id integer;
    v_document_number text;
    v_sale_price numeric;
    v_now timestamp := LOCALTIMESTAMP;
    v_shortages text[] := ARRAY[]::text[];
    item record;
BEGIN
    SELECT MIN(enterprise_id), COUNT(*), MIN(enterprise_type)
    INTO v_enterprise_id, v_enterprise_count, v_enterprise_type
    FROM don.trading_enterprise
    WHERE BTRIM(enterprise_number) = NULLIF(BTRIM(p_enterprise_number), '');

    IF v_enterprise_count <> 1 THEN
        RAISE EXCEPTION 'Предприятие № % не найдено или номер неоднозначен.', p_enterprise_number
            USING ERRCODE = 'check_violation';
    END IF;

    IF COALESCE(CARDINALITY(p_items), 0) = 0 OR ARRAY_NDIMS(p_items) <> 1 THEN
        RAISE EXCEPTION 'Передайте одномерный непустой массив товаров.'
            USING ERRCODE = 'check_violation';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM UNNEST(p_items) r
        LEFT JOIN don.product p USING (product_id)
        WHERE p.product_id IS NULL OR r.quantity IS NULL
           OR r.quantity <= 0 OR r.quantity >= 100000000000
           OR r.quantity <> ROUND(r.quantity, 3)
    ) THEN
        RAISE EXCEPTION 'Товар должен существовать, а количество должно быть положительным, менее 100000000000 и с точностью до 0.001.'
            USING ERRCODE = 'check_violation';
    END IF;

    PERFORM don.lab6_lock();

    SELECT dispatcher_id INTO v_dispatcher_id
    FROM don.transfer_document
    ORDER BY created_at DESC, document_number DESC
    LIMIT 1;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'В базе отсутствует предыдущий документ передачи для выбора диспетчера.'
            USING ERRCODE = 'check_violation';
    END IF;

    FOR item IN
        WITH requested AS (
            SELECT product_id, SUM(quantity) AS quantity
            FROM UNNEST(p_items)
            GROUP BY product_id
        )
        SELECT p.product_id, p.category_id, p.name, r.quantity AS requested_quantity,
               LEAST(r.quantity, GREATEST(b.available_quantity, 0)) AS actual_quantity
        FROM requested r
        JOIN don.product p USING (product_id)
        JOIN don.v_stock_balance b USING (product_id)
        ORDER BY p.product_id
    LOOP
        IF v_enterprise_type = 'Специализированное' AND NOT EXISTS (
            SELECT 1
            FROM don.enterprise_category
            WHERE enterprise_id = v_enterprise_id AND category_id = item.category_id
        ) THEN
            RAISE EXCEPTION 'Предприятие № % не принимает товар «%» из этой категории.',
                p_enterprise_number, item.name
                USING ERRCODE = 'check_violation';
        END IF;

        IF item.actual_quantity < item.requested_quantity THEN
            v_shortages := ARRAY_APPEND(v_shortages, FORMAT(
                '«%s» (товар %s) запрошено %s, передано %s',
                item.name, item.product_id, item.requested_quantity, item.actual_quantity
            ));
        END IF;

        IF item.actual_quantity = 0 THEN
            CONTINUE;
        END IF;

        -- Минимально допустимая цена продажи по правилам схемы ЛР 4.
        SELECT MAX(p.supply_price) INTO v_sale_price
        FROM don.v_receipt_prices p
        WHERE p.product_id = item.product_id AND p.delivery_date <= v_now::date;

        IF v_sale_price IS NULL THEN
            RAISE EXCEPTION 'Для товара «%» отсутствует цена фактической поставки.', item.name
                USING ERRCODE = 'check_violation';
        END IF;

        IF v_document_number IS NULL THEN
            INSERT INTO don.transfer_document (document_number, enterprise_id, dispatcher_id, created_at)
            VALUES ('L6-' || NEXTVAL('don.lab6_transfer_number_seq'), v_enterprise_id, v_dispatcher_id, v_now)
            RETURNING document_number INTO v_document_number;
        END IF;

        INSERT INTO don.transfer_line (document_number, product_id, transferred_quantity, sale_price)
        VALUES (v_document_number, item.product_id, item.actual_quantity, v_sale_price);
    END LOOP;

    IF v_document_number IS NULL THEN
        p_message := 'Документ не создан. Товара нет в наличии.';
    ELSIF CARDINALITY(v_shortages) = 0 THEN
        p_message := FORMAT('Документ № %s создан. Все товары переданы полностью.', v_document_number);
    ELSE
        p_message := FORMAT('Документ № %s создан. Передача частичная.', v_document_number);
    END IF;

    IF CARDINALITY(v_shortages) > 0 THEN
        p_message := p_message || ' ' || ARRAY_TO_STRING(v_shortages, '; ') || '.';
    END IF;
END;
$$;

COMMIT;
