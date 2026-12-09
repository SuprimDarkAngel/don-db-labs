-- 1. Движение товаров. 
WITH movements AS (
    SELECT product_id, 'order' AS kind, ordered_quantity AS quantity,
           ordered_quantity * supply_price AS amount, NULL::integer AS enterprise_id
    FROM don.agreement_line
    UNION ALL
    SELECT product_id, 'receipt', accepted_quantity, NULL, NULL
    FROM don.invoice_line
    UNION ALL
    SELECT l.product_id, 'transfer', l.transferred_quantity,
           l.transferred_quantity * l.sale_price, d.enterprise_id
    FROM don.transfer_line l
    JOIN don.transfer_document d USING (document_number)
)
SELECT p.name AS "Товар",
       p.manufacturer AS "Производитель",
       c.name AS "Категория",
       COUNT(*) FILTER (WHERE m.kind = 'order') AS "Договоров",
       COALESCE(SUM(m.quantity) FILTER (WHERE m.kind = 'order'), 0) AS "Заказано",
       COALESCE(SUM(m.amount) FILTER (WHERE m.kind = 'order'), 0) AS "Стоимость заказов, руб.",
       COUNT(*) FILTER (WHERE m.kind = 'receipt') AS "Накладных",
       COALESCE(SUM(m.quantity) FILTER (WHERE m.kind = 'receipt'), 0) AS "Поступило",
       COUNT(DISTINCT m.enterprise_id) AS "Предприятий-получателей",
       COUNT(*) FILTER (WHERE m.kind = 'transfer') AS "Документов передачи",
       COALESCE(SUM(m.quantity) FILTER (WHERE m.kind = 'transfer'), 0) AS "Передано",
       COALESCE(SUM(m.amount) FILTER (WHERE m.kind = 'transfer'), 0) AS "Сумма продаж, руб."
FROM don.product p
JOIN don.product_category c USING (category_id)
LEFT JOIN movements m USING (product_id)
GROUP BY p.product_id, c.name
HAVING COUNT(m.product_id) > 0
ORDER BY p.name, p.product_id;

-- 2. Наиболее активные сотрудники.
WITH agreements AS (
    SELECT coordinator_id AS employee_id,
           COUNT(*) AS document_count,
           COUNT(DISTINCT supplier_id) AS supplier_count
    FROM don.supply_agreement
    GROUP BY coordinator_id
),
transfers AS (
    SELECT dispatcher_id AS employee_id,
           COUNT(*) AS document_count,
           COUNT(DISTINCT enterprise_id) AS enterprise_count
    FROM don.transfer_document
    GROUP BY dispatcher_id
),
activity AS (
    SELECT employee_id,
           COALESCE(a.document_count, 0) AS agreement_count,
           COALESCE(a.supplier_count, 0) AS supplier_count,
           COALESCE(t.document_count, 0) AS transfer_count,
           COALESCE(t.enterprise_count, 0) AS enterprise_count,
           RANK() OVER (
               ORDER BY COALESCE(a.document_count, 0) + COALESCE(t.document_count, 0) DESC
           ) AS activity_rank
    FROM agreements a
    FULL JOIN transfers t USING (employee_id)
)
SELECT FORMAT('%s %s %s (таб. № %s)',
              e.last_name, e.first_name, e.patronymic, e.personnel_number) AS "Сотрудник",
       a.agreement_count AS "Договоров",
       a.supplier_count AS "Разных поставщиков",
       la.created_at AS "Дата последнего договора",
       la.supplier AS "Последний поставщик",
       a.transfer_count AS "Документов передачи",
       a.enterprise_count AS "Разных предприятий",
       lt.created_at AS "Дата последней передачи",
       lt.enterprise AS "Последнее предприятие"
FROM activity a
JOIN don.employee e USING (employee_id)
LEFT JOIN LATERAL (
    SELECT d.created_at,
           FORMAT('%s (лиц. № %s)', s.company_name, s.license_number) AS supplier
    FROM don.supply_agreement d
    JOIN don.supplier s USING (supplier_id)
    WHERE d.coordinator_id = e.employee_id
    ORDER BY d.created_at DESC, d.agreement_id DESC
    LIMIT 1
) la ON TRUE
LEFT JOIN LATERAL (
    SELECT d.created_at,
           COALESCE(NULLIF(BTRIM(t.name), ''), '№ ' || BTRIM(t.enterprise_number)) AS enterprise
    FROM don.transfer_document d
    JOIN don.trading_enterprise t USING (enterprise_id)
    WHERE d.dispatcher_id = e.employee_id
    ORDER BY d.created_at DESC, d.document_number DESC
    LIMIT 1
) lt ON TRUE
WHERE a.activity_rank = 1
ORDER BY e.personnel_number;

-- 3. Товары, переданные до первой фактической поставки по договору.
WITH first_transfers AS (
    SELECT DISTINCT ON (l.product_id)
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
ORDER BY p.name, p.product_id;

-- 4. Закупки предприятий по месяцам предыдущего календарного года.
WITH year_bounds AS (
    SELECT DATE_TRUNC('year', CURRENT_DATE::timestamp) AS this_year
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
               ROUND(
                   100 * (sales - previous_sales)
                   / NULLIF(previous_sales, 0),
                   2
               )::text,
               '-'
           ) AS growth
    FROM monthly_totals
)
SELECT COALESCE(
           NULLIF(BTRIM(e.name), ''),
           '№ ' || BTRIM(e.enterprise_number)
       ) AS "Предприятие",
       (ARRAY[
           'Январь', 'Февраль', 'Март', 'Апрель', 'Май', 'Июнь',
           'Июль', 'Август', 'Сентябрь', 'Октябрь', 'Ноябрь', 'Декабрь'
       ])[m.month_no] AS "Месяц",
       m.quantity AS "Количество",
       m.sales AS "Сумма",
       m.growth AS "Прирост, %"
FROM don.trading_enterprise e
JOIN monthly_growth m USING (enterprise_id)
ORDER BY "Предприятие", e.enterprise_id, m.month_no;





-- 5. Предпочтения предприятий по категориям за предыдущий календарный год.
WITH year_bounds AS (
    SELECT DATE_TRUNC('year', CURRENT_DATE::timestamp) AS this_year
),
product_totals AS (
    SELECT d.enterprise_id, p.category_id, l.product_id,
           SUM(l.transferred_quantity) AS quantity,
           SUM(l.transferred_quantity * l.sale_price) AS sales
    FROM don.transfer_document d
    JOIN don.transfer_line l USING (document_number)
    JOIN don.product p USING (product_id)
    CROSS JOIN year_bounds y
    WHERE d.created_at >= y.this_year - INTERVAL '1 year'
      AND d.created_at < y.this_year
    GROUP BY d.enterprise_id, p.category_id, l.product_id
),
category_products AS (
    SELECT enterprise_id, category_id, product_id, quantity,
           SUM(quantity) OVER (PARTITION BY enterprise_id, category_id) AS category_quantity,
           SUM(sales) OVER (PARTITION BY enterprise_id, category_id) AS category_sales,
           ROW_NUMBER() OVER (
               PARTITION BY enterprise_id, category_id ORDER BY quantity DESC, product_id
           ) AS product_rank
    FROM product_totals
)
SELECT COALESCE(NULLIF(BTRIM(e.name), ''), '№ ' || BTRIM(e.enterprise_number)) AS "Предприятие",
       c.name AS "Категория",
       t.category_quantity AS "Куплено в категории",
       t.category_sales AS "Сумма закупок, руб.",
       ROUND(100 * t.category_quantity / SUM(t.category_quantity) OVER enterprise_year, 2)
           AS "Доля по количеству, %",
       ROUND(100 * t.category_sales / SUM(t.category_sales) OVER enterprise_year, 2)
           AS "Доля по сумме, %",
       p.name AS "Самый популярный товар",
       t.quantity AS "Куплено популярного товара"
FROM category_products t
JOIN don.trading_enterprise e USING (enterprise_id)
JOIN don.product_category c USING (category_id)
JOIN don.product p USING (product_id)
WHERE t.product_rank = 1
WINDOW enterprise_year AS (
    PARTITION BY t.enterprise_id
    ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
)
ORDER BY "Предприятие", e.enterprise_id, t.category_sales DESC, c.name;












