\set ON_ERROR_STOP on
\pset pager off
\pset format aligned
\timing off

\if :{?lab7_year}
\else
SELECT EXTRACT(YEAR FROM CURRENT_DATE)::integer - 1 AS lab7_year
\gset
\endif
\if :{?lab7_fixture}
\else
\set lab7_fixture off
\endif

BEGIN;
SELECT version() AS postgresql,
       :'lab7_year'::integer AS report_year,
       current_setting('work_mem') AS work_mem,
       current_setting('shared_buffers') AS shared_buffers;

\if :lab7_fixture
-- Для каждого товара, у которого первая передача ещё не опережает
CREATE TEMP TABLE lab7_cases ON COMMIT DROP AS
WITH first_delivery AS (
    SELECT l.product_id, MIN(i.delivery_date) AS delivery_date
    FROM don.invoice_line l
    JOIN don.invoice i USING (internal_number)
    JOIN don.agreement_line a
      ON a.agreement_id = i.agreement_id AND a.product_id = l.product_id
    GROUP BY l.product_id
), first_transfer AS (
    SELECT DISTINCT ON (l.product_id)
           l.product_id, d.created_at, d.enterprise_id, d.dispatcher_id, l.sale_price
    FROM don.transfer_document d
    JOIN don.transfer_line l USING (document_number)
    ORDER BY l.product_id, d.created_at, d.document_number
), eligible AS (
    SELECT f.*, i.delivery_date,
           ROW_NUMBER() OVER (ORDER BY f.product_id) AS case_no
    FROM first_transfer f
    JOIN first_delivery i USING (product_id)
    WHERE f.created_at::date >= i.delivery_date
    ORDER BY f.product_id
    LIMIT 50
)
SELECT 'LAB7-EARLY-' || product_id AS document_number,
       product_id, enterprise_id, dispatcher_id, sale_price,
       delivery_date - INTERVAL '1 day' + case_no * INTERVAL '1 second' AS created_at
FROM eligible;

INSERT INTO don.transfer_document (document_number, enterprise_id, dispatcher_id, created_at)
SELECT document_number, enterprise_id, dispatcher_id, created_at FROM lab7_cases;
INSERT INTO don.transfer_line (document_number, product_id, transferred_quantity, sale_price)
SELECT document_number, product_id, 0.001, sale_price FROM lab7_cases;

-- Запрос №4 должен сохранить предприятие без закупок и нули по месяцам.
INSERT INTO don.transfer_document (document_number, enterprise_id, dispatcher_id, created_at)
SELECT 'LAB7-EMPTY', e.enterprise_id, d.dispatcher_id,
       MAKE_DATE(:lab7_year, 6, 15)::timestamp
FROM don.trading_enterprise e
CROSS JOIN LATERAL (
    SELECT dispatcher_id FROM don.transfer_document ORDER BY document_number LIMIT 1
) d
ORDER BY EXISTS (
    SELECT 1 FROM don.transfer_document t WHERE t.enterprise_id = e.enterprise_id
), e.enterprise_id DESC
LIMIT 1;
\endif

\echo === Объём исходных данных после добавления контрольных случаев ===
SELECT 'agreement_line' AS relation, COUNT(*) AS rows FROM don.agreement_line
UNION ALL SELECT 'supply_agreement', COUNT(*) FROM don.supply_agreement
UNION ALL SELECT 'invoice', COUNT(*) FROM don.invoice
UNION ALL SELECT 'invoice_line', COUNT(*) FROM don.invoice_line
UNION ALL SELECT 'product', COUNT(*) FROM don.product
UNION ALL SELECT 'trading_enterprise', COUNT(*) FROM don.trading_enterprise
UNION ALL SELECT 'transfer_document', COUNT(*) FROM don.transfer_document
UNION ALL SELECT 'transfer_line', COUNT(*) FROM don.transfer_line
ORDER BY relation;

SELECT COUNT(DISTINCT d.document_number) AS documents_in_year, COUNT(l.document_number) AS lines_in_year,
       COUNT(DISTINCT d.document_number) FILTER (WHERE l.document_number IS NULL) AS empty_documents
FROM don.transfer_document d
LEFT JOIN don.transfer_line l USING (document_number)
WHERE d.created_at >= MAKE_DATE(:lab7_year, 1, 1)
  AND d.created_at < MAKE_DATE(:lab7_year + 1, 1, 1);

-- Тот же динамический разворот на 36 колонок
SELECT STRING_AGG(
    FORMAT('MAX(m.%I) FILTER (WHERE m.month_no = %s) AS %I',
           metric.field_name, month.month_no, month.caption || ' ' || metric.caption),
    ', ' ORDER BY month.month_no, metric.position
) AS monthly_columns
FROM UNNEST(ARRAY[
    'Янв.', 'Фев.', 'Мар.', 'Апр.', 'Май', 'Июн.',
    'Июл.', 'Авг.', 'Сен.', 'Окт.', 'Ноя.', 'Дек.'
]) WITH ORDINALITY AS month(caption, month_no)
CROSS JOIN (VALUES
    (1, 'quantity', 'количество'),
    (2, 'sales', 'сумма'),
    (3, 'growth', 'прирост, %')
) AS metric(position, field_name, caption)
\gset

-- Запрос №3. Исходная версия из ЛР5.
SELECT $query$
WITH first_transfers AS (SELECT DISTINCT ON (l.product_id)
           l.product_id, d.created_at, d.enterprise_id
    FROM don.transfer_line l
    JOIN don.transfer_document d USING (document_number)
    ORDER BY l.product_id, d.created_at, d.document_number
),
deliveries AS (
    SELECT l.product_id, i.agreement_id, i.delivery_date
    FROM don.invoice_line l
    JOIN don.invoice i USING (internal_number)
    JOIN don.agreement_line a ON a.agreement_id = i.agreement_id AND a.product_id = l.product_id
),
first_deliveries AS (
    SELECT DISTINCT ON (d.product_id)
           d.product_id, a.created_at AS agreement_created_at, d.delivery_date
    FROM deliveries d
    JOIN don.supply_agreement a USING (agreement_id)
    ORDER BY d.product_id, d.delivery_date, a.created_at, a.agreement_id
)
SELECT FORMAT('%s (арт. %s)', p.name, p.article) AS "Товар",
       t.created_at AS "Дата первой передачи",
       COALESCE(NULLIF(BTRIM(e.name), ''), '№ ' || BTRIM(e.enterprise_number)) AS "Предприятие",
       d.agreement_created_at AS "Дата договора поставки",
       d.delivery_date AS "Дата первой поставки"
FROM first_transfers t
JOIN first_deliveries d USING (product_id)
JOIN don.product p USING (product_id)
JOIN don.trading_enterprise e USING (enterprise_id)
LEFT JOIN deliveries earlier ON earlier.product_id = t.product_id
                            AND earlier.delivery_date <= t.created_at::date
WHERE earlier.product_id IS NULL
ORDER BY p.name, p.product_id
$query$ AS q3_before
\gset

-- Запрос №3. Достаточно сравнить день передачи с самой ранней поставкой.
-- MATERIALIZED сохраняет групповой этап подготовки поставок для выбора плана.
SELECT $query$
WITH first_transfers AS (SELECT DISTINCT ON (l.product_id)
           l.product_id, d.created_at, d.enterprise_id
    FROM don.transfer_line l
    JOIN don.transfer_document d USING (document_number)
    ORDER BY l.product_id, d.created_at, d.document_number
),
deliveries AS MATERIALIZED (
    SELECT l.product_id, i.agreement_id, i.delivery_date
    FROM don.invoice_line l
    JOIN don.invoice i USING (internal_number)
    JOIN don.agreement_line a ON a.agreement_id = i.agreement_id AND a.product_id = l.product_id
),
first_deliveries AS (
    SELECT DISTINCT ON (d.product_id)
           d.product_id, a.created_at AS agreement_created_at, d.delivery_date
    FROM deliveries d
    JOIN don.supply_agreement a USING (agreement_id)
    ORDER BY d.product_id, d.delivery_date, a.created_at, a.agreement_id
)
SELECT FORMAT('%s (арт. %s)', p.name, p.article) AS "Товар",
       t.created_at AS "Дата первой передачи",
       COALESCE(NULLIF(BTRIM(e.name), ''), '№ ' || BTRIM(e.enterprise_number)) AS "Предприятие",
       d.agreement_created_at AS "Дата договора поставки",
       d.delivery_date AS "Дата первой поставки"
FROM first_transfers t
JOIN first_deliveries d USING (product_id)
JOIN don.product p USING (product_id)
JOIN don.trading_enterprise e USING (enterprise_id)
WHERE t.created_at::date < d.delivery_date
ORDER BY p.name, p.product_id
$query$ AS q3_after
\gset

-- Запрос №4. Исходный запрос из ЛР5.
SELECT $query$
WITH year_bounds AS (
    SELECT :lab7_period_end AS this_year
),
monthly_sales AS (
    SELECT e.enterprise_id,
           EXTRACT(MONTH FROM d.created_at)::integer AS month_no,
           SUM(l.transferred_quantity) AS quantity,
           SUM(l.transferred_quantity * l.sale_price) AS sales
    FROM don.trading_enterprise e
    JOIN don.transfer_document d USING (enterprise_id)
    LEFT JOIN don.transfer_line l USING (document_number)
    CROSS JOIN year_bounds y
    WHERE d.created_at >= y.this_year - INTERVAL '1 year'
      AND d.created_at < y.this_year
    GROUP BY e.enterprise_id, EXTRACT(MONTH FROM d.created_at)
    HAVING COUNT(l.document_number) > 0
),
monthly_totals AS (
    SELECT e.enterprise_id,
           m.month_no,
           COALESCE(s.quantity, 0) AS quantity,
           COALESCE(s.sales, 0) AS sales,
           LAG(COALESCE(s.sales, 0)) OVER (
               PARTITION BY e.enterprise_id
               ORDER BY m.month_no
           ) AS previous_sales
    FROM don.trading_enterprise e
    CROSS JOIN GENERATE_SERIES(1, 12) AS m(month_no)
    LEFT JOIN monthly_sales s
           ON s.enterprise_id = e.enterprise_id
          AND s.month_no = m.month_no
),
monthly_growth AS (
    SELECT enterprise_id,
           month_no,
           quantity,
           sales,
           COALESCE(
               ROUND(100 * (sales - previous_sales)
                     / NULLIF(previous_sales, 0), 2)::text,
               '-'
           ) AS growth
    FROM monthly_totals
)
SELECT COALESCE(
           NULLIF(BTRIM(e.name), ''),
           '№ ' || BTRIM(e.enterprise_number)
       ) AS "Предприятие",
       :monthly_columns
FROM don.trading_enterprise e
JOIN monthly_growth m USING (enterprise_id)
GROUP BY e.enterprise_id
ORDER BY "Предприятие", e.enterprise_id
$query$ AS q4_before
\gset

-- Запрос №4. Суммируем реальные позиции, а предприятия добавляем при заполнении месяцев.
SELECT $query$
WITH year_bounds AS (
    SELECT :lab7_period_end AS this_year
),
monthly_sales AS (
    SELECT d.enterprise_id,
           EXTRACT(MONTH FROM d.created_at)::integer AS month_no,
           SUM(l.transferred_quantity) AS quantity,
           SUM(l.transferred_quantity * l.sale_price) AS sales
    FROM don.transfer_document d
    JOIN don.transfer_line l USING (document_number)
    CROSS JOIN year_bounds y
    WHERE d.created_at >= y.this_year - INTERVAL '1 year'
      AND d.created_at < y.this_year
    GROUP BY d.enterprise_id, EXTRACT(MONTH FROM d.created_at)
),
monthly_totals AS (
    SELECT e.enterprise_id,
           m.month_no,
           COALESCE(s.quantity, 0) AS quantity,
           COALESCE(s.sales, 0) AS sales,
           LAG(COALESCE(s.sales, 0)) OVER (
               PARTITION BY e.enterprise_id
               ORDER BY m.month_no
           ) AS previous_sales
    FROM don.trading_enterprise e
    CROSS JOIN GENERATE_SERIES(1, 12) AS m(month_no)
    LEFT JOIN monthly_sales s
           ON s.enterprise_id = e.enterprise_id
          AND s.month_no = m.month_no
),
monthly_growth AS (
    SELECT enterprise_id,
           month_no,
           quantity,
           sales,
           COALESCE(
               ROUND(100 * (sales - previous_sales)
                     / NULLIF(previous_sales, 0), 2)::text,
               '-'
           ) AS growth
    FROM monthly_totals
)
SELECT COALESCE(
           NULLIF(BTRIM(e.name), ''),
           '№ ' || BTRIM(e.enterprise_number)
       ) AS "Предприятие",
       :monthly_columns
FROM don.trading_enterprise e
JOIN monthly_growth m USING (enterprise_id)
GROUP BY e.enterprise_id
ORDER BY "Предприятие", e.enterprise_id
$query$ AS q4_after
\gset

-- Разворачиваем шаблон столбцов внутри обоих текстов запросов.
SELECT REPLACE(REPLACE(:'q4_before', ':monthly_columns', :'monthly_columns'),
               ':lab7_period_end', FORMAT('%L::timestamp', MAKE_DATE(:lab7_year + 1, 1, 1))) AS q4_before,
       REPLACE(REPLACE(:'q4_after', ':monthly_columns', :'monthly_columns'),
               ':lab7_period_end', FORMAT('%L::timestamp', MAKE_DATE(:lab7_year + 1, 1, 1))) AS q4_after
\gset

\echo === Исходные планы ===
ANALYZE don.agreement_line, don.supply_agreement, don.invoice, don.invoice_line,
        don.product, don.trading_enterprise, don.transfer_document, don.transfer_line;
\echo === №3 ДО ===
EXPLAIN (ANALYZE, BUFFERS) :q3_before;
\echo === №4 ДО ===
EXPLAIN (ANALYZE, BUFFERS) :q4_before;

\echo === Планы после оптимизации ===
ANALYZE don.agreement_line, don.supply_agreement, don.invoice, don.invoice_line,
        don.product, don.trading_enterprise, don.transfer_document, don.transfer_line;
\echo === №3 ПОСЛЕ ===
EXPLAIN (ANALYZE, BUFFERS) :q3_after;
\echo === №4 ПОСЛЕ ===
EXPLAIN (ANALYZE, BUFFERS) :q4_after;

\echo === Проверка результатов ===
CREATE TEMP TABLE lab7_q3_before ON COMMIT DROP AS :q3_before;
CREATE TEMP TABLE lab7_q3_after ON COMMIT DROP AS :q3_after;
CREATE TEMP TABLE lab7_q4_before ON COMMIT DROP AS :q4_before;
CREATE TEMP TABLE lab7_q4_after ON COMMIT DROP AS :q4_after;

CREATE TEMP TABLE lab7_result_check ON COMMIT DROP AS
SELECT 3 AS query_no,
       (SELECT COUNT(*) FROM lab7_q3_before) AS before_rows,
       (SELECT COUNT(*) FROM lab7_q3_after) AS after_rows,
       (SELECT COUNT(*) FROM (
           (TABLE lab7_q3_before EXCEPT ALL TABLE lab7_q3_after)
           UNION ALL
           (TABLE lab7_q3_after EXCEPT ALL TABLE lab7_q3_before)
       ) AS diff) AS differences
UNION ALL
SELECT 4,
       (SELECT COUNT(*) FROM lab7_q4_before),
       (SELECT COUNT(*) FROM lab7_q4_after),
       (SELECT COUNT(*) FROM (
           (TABLE lab7_q4_before EXCEPT ALL TABLE lab7_q4_after)
           UNION ALL
           (TABLE lab7_q4_after EXCEPT ALL TABLE lab7_q4_before)
       ) AS diff);
TABLE lab7_result_check ORDER BY query_no;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM lab7_result_check WHERE differences > 0) THEN
        RAISE EXCEPTION 'Исходная и оптимизированная версии возвращают разные результаты';
    END IF;
END
$$;
SELECT * FROM lab7_q3_after ORDER BY "Товар" LIMIT 3;
SELECT "Предприятие", "Янв. количество", "Янв. сумма",
       "Фев. сумма", "Фев. прирост, %"
FROM lab7_q4_after ORDER BY "Предприятие" LIMIT 3;
\if :lab7_fixture
SELECT r."Предприятие", r."Июн. количество", r."Июн. сумма", r."Июн. прирост, %"
FROM don.transfer_document d
JOIN don.trading_enterprise e USING (enterprise_id)
JOIN lab7_q4_after r
  ON r."Предприятие" = COALESCE(NULLIF(BTRIM(e.name), ''), '№ ' || BTRIM(e.enterprise_number))
WHERE d.document_number = 'LAB7-EMPTY';
\endif


-- Пять замеров каждой версии. В чётных повторах порядок меняется.
-- Время парсинга вывода psql и передачи строк клиенту в замеры не входит.
CREATE FUNCTION pg_temp.lab7_measure(q3_before text, q3_after text,
                                     q4_before text, q4_after text)
RETURNS TABLE (query_no integer, edition text, run_no integer,
               execution_ms numeric, shared_buffers bigint)
LANGUAGE plpgsql AS $$
DECLARE
    plan jsonb;
    trial integer;
    item record;
BEGIN
    FOR trial IN 1..5 LOOP
        FOR item IN
            SELECT *
            FROM (VALUES (3, 'before', q3_before, 1), (3, 'after', q3_after, 2),
                         (4, 'before', q4_before, 1), (4, 'after', q4_after, 2))
                 AS v(q, ver, sql_text, execution_order)
            ORDER BY q, CASE WHEN trial % 2 = 1 THEN execution_order ELSE -execution_order END
        LOOP
            EXECUTE 'EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) ' || item.sql_text INTO plan;
            query_no := item.q;
            edition := item.ver;
            run_no := trial;
            execution_ms := (plan->0->>'Execution Time')::numeric;
            shared_buffers := (plan->0->'Plan'->>'Shared Hit Blocks')::bigint
                            + (plan->0->'Plan'->>'Shared Read Blocks')::bigint;
            RETURN NEXT;
        END LOOP;
    END LOOP;
END
$$;

\echo === Сравнение пяти замеров каждой версии ===
SELECT query_no, edition, ARRAY_AGG(execution_ms ORDER BY run_no) AS execution_ms,
       ROUND(PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY execution_ms)::numeric, 3) AS median_ms,
       MIN(shared_buffers) AS shared_min, MAX(shared_buffers) AS shared_max
FROM pg_temp.lab7_measure(:'q3_before', :'q3_after', :'q4_before', :'q4_after')
GROUP BY query_no, edition
ORDER BY query_no, edition DESC;

\echo === Дополнительное задание. Индекс и селективность ===
-- Выбираем самое редкое фактическое значение даты и времени. Сравнение с
-- константой оставляет условие пригодным для B-tree. Для широкого диапазона
-- начало приходится на первую запись таблицы.
SELECT MIN(created_at) AS range_start,
       (SELECT created_at FROM don.transfer_document
        GROUP BY created_at ORDER BY COUNT(*), created_at LIMIT 1) AS rare_timestamp
FROM don.transfer_document
\gset

\echo === Доп. Узкое условие до создания индекса ===
EXPLAIN (ANALYZE, BUFFERS)
SELECT document_number, enterprise_id, dispatcher_id, created_at
FROM don.transfer_document WHERE created_at = :'rare_timestamp'::timestamp;

CREATE INDEX lab7_transfer_document_created_at_idx ON don.transfer_document (created_at);
ANALYZE don.transfer_document;

SELECT indexdef FROM pg_indexes
WHERE schemaname = 'don' AND indexname = 'lab7_transfer_document_created_at_idx';

\echo === Доп. То же узкое условие с индексом ===
EXPLAIN (ANALYZE, BUFFERS)
SELECT document_number, enterprise_id, dispatcher_id, created_at
FROM don.transfer_document WHERE created_at = :'rare_timestamp'::timestamp;

\echo === Доп. Широкое условие с тем же индексом ===
EXPLAIN (ANALYZE, BUFFERS)
SELECT document_number, enterprise_id, dispatcher_id, created_at
FROM don.transfer_document WHERE created_at >= :'range_start'::timestamp;

ROLLBACK;
