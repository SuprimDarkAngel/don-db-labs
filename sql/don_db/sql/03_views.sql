-- Общие расчёты для ЛР4 и будущих запросов. Представления не хранят копию данных.

CREATE VIEW don.v_agreement_delivery AS
SELECT a.agreement_id, a.product_id, a.ordered_quantity,
       a.delivered_quantity AS stored_delivered_quantity,
       COALESCE(r.actual_delivered_quantity, 0::numeric) AS actual_delivered_quantity,
       a.first_delivery_deadline, r.first_delivery_date
FROM don.agreement_line a
LEFT JOIN (
    SELECT i.agreement_id, l.product_id,
           sum(l.accepted_quantity) AS actual_delivered_quantity,
           min(i.delivery_date) AS first_delivery_date
    FROM don.invoice i JOIN don.invoice_line l USING (internal_number)
    GROUP BY i.agreement_id, l.product_id
) r USING (agreement_id, product_id);

-- Поступления считаются отдельно от списаний/передач, чтобы JOIN не умножал строки.
CREATE VIEW don.v_stock_balance AS
WITH receipts AS (
    SELECT product_id, sum(accepted_quantity) AS quantity FROM don.invoice_line GROUP BY product_id
), writeoffs AS (
    SELECT product_id, sum(written_off_quantity) AS quantity FROM don.writeoff_line GROUP BY product_id
), transfers AS (
    SELECT product_id, sum(transferred_quantity) AS quantity FROM don.transfer_line GROUP BY product_id
)
SELECT p.product_id, p.name,
       COALESCE(r.quantity, 0::numeric) AS received_quantity,
       COALESCE(w.quantity, 0::numeric) AS written_off_quantity,
       COALESCE(t.quantity, 0::numeric) AS transferred_quantity,
       COALESCE(r.quantity, 0::numeric) - COALESCE(w.quantity, 0::numeric)
         - COALESCE(t.quantity, 0::numeric) AS available_quantity
FROM don.product p LEFT JOIN receipts r USING (product_id)
LEFT JOIN writeoffs w USING (product_id) LEFT JOIN transfers t USING (product_id);

-- Цена реально поступившего товара, сохранённая в составе соответствующего договора.
CREATE VIEW don.v_receipt_prices AS
SELECT i.internal_number, i.agreement_id, i.supplier_id, i.delivery_date,
       l.product_id, l.accepted_quantity, a.supply_price
FROM don.invoice i JOIN don.invoice_line l USING (internal_number)
JOIN don.agreement_line a ON a.agreement_id = i.agreement_id AND a.product_id = l.product_id;
