-- Эти проверки обнаруживают нарушения, но не заменяют триггеры ЛР6.
-- Ошибка RAISE EXCEPTION прерывает rebuild.sh и откатывает пересоздание.
DO $checks$
DECLARE
    n bigint;
BEGIN
    SELECT count(*) INTO n FROM information_schema.tables
    WHERE table_schema = 'don' AND table_type = 'BASE TABLE';
    IF n <> 17 THEN RAISE EXCEPTION 'Ожидалось 17 таблиц, получено %', n; END IF;

    SELECT count(*) INTO n FROM don.v_agreement_delivery
    WHERE stored_delivered_quantity <> actual_delivered_quantity;
    IF n > 0 THEN RAISE EXCEPTION 'СуммарноПоставлено расходится с накладными: % строк', n; END IF;

    SELECT count(*) INTO n FROM don.invoice_line l JOIN don.invoice i USING (internal_number)
    LEFT JOIN don.agreement_line a ON a.agreement_id = i.agreement_id AND a.product_id = l.product_id
    WHERE a.agreement_id IS NULL;
    IF n > 0 THEN RAISE EXCEPTION 'В накладных есть товары вне договора: %', n; END IF;

    SELECT count(*) INTO n FROM don.agreement_line l JOIN don.supply_agreement a USING (agreement_id)
    WHERE l.first_delivery_deadline < a.created_at::date OR l.first_delivery_deadline > a.valid_until;
    IF n > 0 THEN RAISE EXCEPTION 'Срок первой поставки вне срока договора: %', n; END IF;

    -- Просроченные поставки разрешены как факты нарушения, но не поставки до договора.
    SELECT count(*) INTO n FROM don.invoice i JOIN don.supply_agreement a USING (agreement_id)
    WHERE i.delivery_date < a.created_at::date;
    IF n > 0 THEN RAISE EXCEPTION 'Поступления до оформления договора: %', n; END IF;

    SELECT count(*) INTO n FROM don.supply_agreement a
    JOIN don.supply_agreement p ON p.agreement_id = a.previous_agreement_id
    WHERE p.created_at >= a.created_at;
    IF n > 0 THEN RAISE EXCEPTION 'Предыдущий договор не предшествует текущему: %', n; END IF;

    SELECT count(*) INTO n FROM don.agreement_line x JOIN don.supply_agreement a ON a.agreement_id = x.agreement_id
    JOIN don.agreement_line y ON y.product_id = x.product_id AND y.agreement_id > x.agreement_id
    JOIN don.supply_agreement b ON b.agreement_id = y.agreement_id AND b.supplier_id = a.supplier_id
    WHERE a.created_at::date <= b.valid_until AND b.created_at::date <= a.valid_until;
    IF n > 0 THEN RAISE EXCEPTION 'Пересекаются договоры поставщика на один товар: %', n; END IF;

    SELECT count(*) INTO n FROM (
        SELECT coordinator_id AS employee_id, 'Координатор' AS required_role FROM don.supply_agreement
        UNION ALL SELECT accepted_by_id, 'Кладовщик' FROM don.invoice
        UNION ALL SELECT responsible_employee_id, 'Кладовщик' FROM don.writeoff_document
        UNION ALL SELECT dispatcher_id, 'Диспетчер' FROM don.transfer_document
    ) d JOIN don.employee e USING (employee_id) JOIN don.position p USING (position_id)
    WHERE p.name <> d.required_role;
    IF n > 0 THEN RAISE EXCEPTION 'Документы оформлены сотрудниками другой должности: %', n; END IF;

    SELECT count(*) INTO n FROM don.writeoff_document d JOIN don.writeoff_reason r USING (reason_id)
    WHERE r.short_name = 'Иная причина' AND NULLIF(btrim(d.custom_reason), '') IS NULL;
    IF n > 0 THEN RAISE EXCEPTION 'Не указана нестандартная причина списания: %', n; END IF;

    SELECT count(*) INTO n FROM don.transfer_line l
    JOIN don.transfer_document d USING (document_number)
    JOIN don.trading_enterprise e USING (enterprise_id) JOIN don.product p USING (product_id)
    WHERE e.enterprise_type = 'Специализированное' AND NOT EXISTS (
        SELECT 1 FROM don.enterprise_category c
        WHERE c.enterprise_id = e.enterprise_id AND c.category_id = p.category_id);
    IF n > 0 THEN RAISE EXCEPTION 'Передачи нарушают специализацию предприятия: %', n; END IF;

    SELECT count(*) INTO n FROM don.transfer_line l JOIN don.transfer_document d USING (document_number)
    LEFT JOIN LATERAL (
        SELECT max(r.supply_price) AS minimum_price FROM don.v_receipt_prices r
        WHERE r.product_id = l.product_id AND r.delivery_date <= d.created_at::date
    ) p ON true
    WHERE p.minimum_price IS NULL OR l.sale_price < p.minimum_price;
    IF n > 0 THEN RAISE EXCEPTION 'Передача до поступления или цена ниже закупочного порога: %', n; END IF;

    SELECT count(*) INTO n FROM don.v_stock_balance WHERE available_quantity < 0;
    IF n > 0 THEN RAISE EXCEPTION 'Отрицательные конечные остатки: %', n; END IF;

    -- В FA поступления/списания имеют date. Принята точность одного дня:
    -- поступления доступны с начала дня, списания учитываются в конце дня.
    -- Передачи имеют timestamp; передачи в один момент рассматриваются вместе.
    WITH events AS (
        SELECT l.product_id, i.delivery_date::timestamp AS event_at, l.accepted_quantity AS delta
        FROM don.invoice_line l JOIN don.invoice i USING (internal_number)
        UNION ALL
        SELECT l.product_id, d.created_at, -l.transferred_quantity
        FROM don.transfer_line l JOIN don.transfer_document d USING (document_number)
        UNION ALL
        SELECT l.product_id, d.writeoff_date::timestamp + interval '1 day' - interval '1 microsecond',
               -l.written_off_quantity
        FROM don.writeoff_line l JOIN don.writeoff_document d USING (writeoff_id)
    ), grouped AS (
        SELECT product_id, event_at, sum(delta) AS delta FROM events GROUP BY product_id, event_at
    ), balances AS (
        SELECT product_id, event_at, sum(delta) OVER (
            PARTITION BY product_id ORDER BY event_at ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
        ) AS balance FROM grouped
    ) SELECT count(*) INTO n FROM balances WHERE balance < 0;
    IF n > 0 THEN RAISE EXCEPTION 'Отрицательные остатки в истории операций: %', n; END IF;

    SELECT count(*) INTO n FROM (
        SELECT agreement_id::text AS document FROM don.supply_agreement d
        WHERE NOT EXISTS (SELECT 1 FROM don.agreement_line l WHERE l.agreement_id = d.agreement_id)
        UNION ALL SELECT internal_number FROM don.invoice d
        WHERE NOT EXISTS (SELECT 1 FROM don.invoice_line l WHERE l.internal_number = d.internal_number)
        UNION ALL SELECT writeoff_id::text FROM don.writeoff_document d
        WHERE NOT EXISTS (SELECT 1 FROM don.writeoff_line l WHERE l.writeoff_id = d.writeoff_id)
        UNION ALL SELECT document_number FROM don.transfer_document d
        WHERE NOT EXISTS (SELECT 1 FROM don.transfer_line l WHERE l.document_number = d.document_number)
    ) empty_documents;
    IF n > 0 THEN RAISE EXCEPTION 'Документы без строк состава: %', n; END IF;

    RAISE NOTICE 'Проверки целостности и бизнес-правил пройдены.';
END;
$checks$;

SELECT 'E1 supplier' AS entity, count(*) AS rows FROM don.supplier
UNION ALL SELECT 'E2 product', count(*) FROM don.product
UNION ALL SELECT 'E3 product_category', count(*) FROM don.product_category
UNION ALL SELECT 'E4 writeoff_document', count(*) FROM don.writeoff_document
UNION ALL SELECT 'E5 writeoff_reason', count(*) FROM don.writeoff_reason
UNION ALL SELECT 'E6 supply_agreement', count(*) FROM don.supply_agreement
UNION ALL SELECT 'E7 invoice', count(*) FROM don.invoice
UNION ALL SELECT 'E8 trading_enterprise', count(*) FROM don.trading_enterprise
UNION ALL SELECT 'E9 transfer_document', count(*) FROM don.transfer_document
UNION ALL SELECT 'E10 employee', count(*) FROM don.employee
UNION ALL SELECT 'E11 position', count(*) FROM don.position
UNION ALL SELECT 'E12 agreement_line', count(*) FROM don.agreement_line
UNION ALL SELECT 'E13 invoice_line', count(*) FROM don.invoice_line
UNION ALL SELECT 'E14 writeoff_line', count(*) FROM don.writeoff_line
UNION ALL SELECT 'E15 transfer_line', count(*) FROM don.transfer_line
UNION ALL SELECT 'E16 enterprise_category', count(*) FROM don.enterprise_category
UNION ALL SELECT 'E17 supplier_offer', count(*) FROM don.supplier_offer;

SELECT execution_status, count(*) AS agreements FROM don.supply_agreement GROUP BY execution_status;
SELECT count(*) AS suppliers_without_agreements FROM don.supplier s
WHERE NOT EXISTS (SELECT 1 FROM don.supply_agreement a WHERE a.supplier_id = s.supplier_id);
SELECT count(*) AS products_without_receipts FROM don.product p
WHERE NOT EXISTS (SELECT 1 FROM don.invoice_line l WHERE l.product_id = p.product_id);
SELECT min(delivery_date) AS first_receipt, max(delivery_date) AS last_receipt FROM don.invoice;
