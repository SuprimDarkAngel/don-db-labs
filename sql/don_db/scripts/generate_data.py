"""
Генерируется SQL; подключения к PostgreSQL этот скрипт не делает.
Деньги/количества вычисляются через Decimal, поэтому нет ошибок float.
"""

import argparse
from datetime import date, datetime, time, timedelta
from decimal import Decimal
from pathlib import Path
import random
import sys


def sql_value(value):
    """SQL-литерал. В том числе корректно экранирует апострофы в строках."""
    if value is None:
        return "NULL"
    if isinstance(value, (int, Decimal)):
        return str(value)
    if isinstance(value, (date, datetime)):
        value = value.isoformat()
    return "'" + str(value).replace("'", "''") + "'"


class SqlWriter:
    """INSERT по 500 строк: не создаём один гигантский SQL-запрос."""
    def __init__(self, stream):
        self.stream = stream
        self.counts = {}

    def insert(self, table, columns, rows):
        chunk = []
        for row in rows:
            chunk.append("(" + ", ".join(sql_value(v) for v in row) + ")")
            self.counts[table] = self.counts.get(table, 0) + 1
            if len(chunk) == 500:
                self.flush(table, columns, chunk)
                chunk = []
        if chunk:
            self.flush(table, columns, chunk)

    def flush(self, table, columns, chunk):
        self.stream.write(f"INSERT INTO don.{table} ({columns}) VALUES\n")
        self.stream.write(",\n".join(chunk) + ";\n\n")


def generate_people(writer, scale):
    writer.insert("employee", "employee_id, personnel_number, position_id, last_name, first_name, "
                  "patronymic, passport_series, passport_number, address, phone, hired_on", (
        (i, f"{i:06d}", (i - 1) % 4 + 1, f"Сотрудников{i}", "Алексей", "Иванович",
         "0000", f"{i:06d}", f"Тестовый город, ул. Учебная, {i}",
         f"+7-000-{i:07d}", date(2024, 1, 1))
        for i in range(1, 8 * scale + 1)
    ))


def generate_suppliers(writer, count):
    writer.insert("supplier", "supplier_id, license_number, company_name, legal_address, phone, "
                  "contact_last_name, contact_first_name, contact_patronymic", (
        (i, f"TEST-LIC-{i:06d}", f'ООО «Тестовый поставщик {i}»',
         f"Тестовый город, ул. Поставщиков, {i}", f"+7-000-{1000000+i:07d}",
         f"Поставщиков{i}", "Иван", "Петрович") for i in range(1, count + 1)
    ))


def generate_products(writer, count, rng):
    writer.insert("product", "product_id, category_id, name, article, packaging, manufacturer, "
                  "weight, length, width, height", (
        (i, (i - 1) % 6 + 1, f"Учебный товар {i}", f"ART-{i:06d}", "Коробка",
         f"Тестовый изготовитель {(i - 1) % 5 + 1}", Decimal(rng.randint(100, 5000))/1000,
         Decimal(rng.randint(100, 500))/10, Decimal("10.000"), Decimal("5.000"))
        for i in range(1, count + 1)
    ))


def generate_enterprises(writer, scale):
    count = 8 * scale
    writer.insert("trading_enterprise", "enterprise_id, enterprise_number, name, enterprise_type, "
                  "address, phone, director_last_name, director_first_name, director_patronymic", (
        (i, None if i % 3 == 0 else f"SHOP-{i:04d}",
         None if i % 3 == 1 else f"Учебный магазин {i}",
         "Универсальное" if i % 2 else "Специализированное",
         f"Тестовый город, ул. Магазинов, {i}", f"+7-000-{2000000+i:07d}",
         f"Директоров{i}", "Пётр", "Александрович") for i in range(1, count + 1)
    ))
    categories = {i: {(i // 2 - 1) % 6 + 1, (i // 2) % 6 + 1}
                  for i in range(2, count + 1, 2)}
    writer.insert("enterprise_category", "enterprise_id, category_id",
                  ((i, c) for i in sorted(categories) for c in sorted(categories[i])))
    return count, categories


def generate_agreements(writer, supplier_count, active_products, product_count, scale, months, start, rng):
    """Договоры через 60 дней, действие 46 календарных дней: пересечений нет.

    Есть повторные поставки, опоздания и недопоставки. Последний период открыт
    на дату снимка, чтобы были как завершённые, так и незавершённые договоры.
    """
    snapshot = start + timedelta(days=months * 30 + 15)
    agreements, lines, invoices, invoice_lines, receipt_events = [], [], [], [], []
    last_by_supplier, offers = {}, {}
    coordinators = list(range(1, 8 * scale + 1, 4))
    warehouse_staff = list(range(2, 8 * scale + 1, 4))
    active_suppliers = max(1, supplier_count * 4 // 5)
    agreement_id = 0

    for offset in range(0, months * 30 + 1, 60):
        created = start + timedelta(days=offset)
        expires = created + timedelta(days=45)
        for supplier_id in range(1, active_suppliers + 1):
            agreement_id += 1
            # Последние 20% поставщиков имеют предложения, но не имеют договоров.
            scenario = (supplier_id + offset // 60) % 3
            late = scenario == 1
            short = scenario == 2
            first_day = created + timedelta(days=18 if late else 7)
            second_day = created + timedelta(days=30 if late else 22)
            status = None if expires > snapshot else ("Нарушен" if late or short else "Выполнен")
            agreements.append((agreement_id, supplier_id, rng.choice(coordinators),
                               last_by_supplier.get(supplier_id),
                               datetime.combine(created, time(9)), expires, status))
            last_by_supplier[supplier_id] = agreement_id
            goods = [((supplier_id - 1) * 3 + j) % active_products + 1 for j in range(3)]
            quantities, prices = {}, {}
            for product_id in goods:
                # За периоды цена меняется: данные подходят для LAG/LEAD в ЛР5.
                price = (Decimal(100 + product_id * 3 + supplier_id % 11)
                         + Decimal(offset // 60 * 5) + Decimal(rng.randint(0, 99))/100)
                ordered = Decimal(rng.randint(80, 160))
                first_qty = (ordered * Decimal("0.40")).quantize(Decimal("0.001"))
                second_qty = ordered * (Decimal("0.30") if short else Decimal("0.60"))
                second_qty = second_qty.quantize(Decimal("0.001"))
                delivered = (first_qty if first_day <= snapshot else Decimal(0))
                delivered += second_qty if second_day <= snapshot else Decimal(0)
                lines.append((agreement_id, product_id, price, ordered,
                              created + timedelta(days=10), delivered))
                quantities[product_id] = (first_qty, second_qty)
                prices[product_id] = price
                offers[supplier_id, product_id] = price + Decimal("2.00")

            for part, receipt_day in enumerate((first_day, second_day)):
                if receipt_day > snapshot:
                    continue
                number = f"НК-{agreement_id:08d}-{part + 1}"
                invoices.append((number, f"ПОСТ-{offset // 60:03d}-{part+1}", supplier_id,
                                 agreement_id, rng.choice(warehouse_staff), receipt_day))
                for product_id in goods:
                    quantity = quantities[product_id][part]
                    invoice_lines.append((number, product_id, quantity))
                    receipt_events.append((receipt_day, number, product_id, quantity, prices[product_id]))

    # Предложения также существуют у поставщиков без договоров.
    for supplier_id in range(1, supplier_count + 1):
        for j in range(3):
            product_id = ((supplier_id - 1) * 3 + j) % active_products + 1
            offers.setdefault((supplier_id, product_id), Decimal(110 + product_id * 3))
    # Остальные товары зарегистрированы как предложения, но ещё не закупались.
    for product_id in range(active_products + 1, product_count + 1):
        offers[supplier_count, product_id] = Decimal(110 + product_id * 3)

    writer.insert("supplier_offer", "supplier_id, product_id, current_supply_price",
                  ((s, p, price) for (s, p), price in sorted(offers.items())))
    writer.insert("supply_agreement", "agreement_id, supplier_id, coordinator_id, previous_agreement_id, "
                  "created_at, valid_until, execution_status", agreements)
    writer.insert("agreement_line", "agreement_id, product_id, supply_price, ordered_quantity, "
                  "first_delivery_deadline, delivered_quantity", lines)
    writer.insert("invoice", "internal_number, supplier_document_number, supplier_id, agreement_id, "
                  "accepted_by_id, delivery_date", invoices)
    writer.insert("invoice_line", "internal_number, product_id, accepted_quantity", invoice_lines)
    return receipt_events, snapshot


def generate_outgoing(writer, receipt_events, enterprise_count, enterprise_categories, scale, snapshot, rng):
    """Проходим события по датам: цена учитывает только уже поступивший товар.

    После поступления передаём 25% и списываем 5% его количества. Таким образом,
    даже на промежуточные даты расход не превышает поступления.
    """
    max_prices = {}
    dispatchers = list(range(3, 8 * scale + 1, 4))
    warehouse_staff = list(range(2, 8 * scale + 1, 4))
    transfers, transfer_lines, writeoffs, writeoff_lines = [], [], [], []
    # Сначала все поступления даты, затем передачи: соответствует дневной точности FA.
    by_day = {}
    for event in receipt_events:
        by_day.setdefault(event[0], []).append(event)
    counter = 0
    for day in sorted(by_day):
        events = sorted(by_day[day], key=lambda e: (e[1], e[2]))
        for _, _, product_id, _, price in events:
            max_prices[product_id] = max(max_prices.get(product_id, Decimal(0)), price)
        for _, _, product_id, quantity, _ in events:
            counter += 1
            category = (product_id - 1) % 6 + 1
            eligible = [i for i in range(1, enterprise_count + 1)
                        if i % 2 or category in enterprise_categories[i]]
            # Последнее предприятие оставляем без передач для LEFT JOIN.
            eligible = [i for i in eligible if i != enterprise_count]
            enterprise_id = rng.choice(eligible)
            number = f"ПР-{counter:09d}"
            transferred = (quantity * Decimal("0.25")).quantize(Decimal("0.001"))
            sale_price = (max_prices[product_id] * Decimal("1.20")).quantize(Decimal("0.01"))
            transfers.append((number, enterprise_id, rng.choice(dispatchers), datetime.combine(day, time(12))))
            transfer_lines.append((number, product_id, transferred, sale_price))
            # Списания включают стандартные и нестандартную причину.
            reason = (counter - 1) % 4 + 1
            writeoffs.append((counter, reason, rng.choice(warehouse_staff),
                              "Повреждение тестовой упаковки при переучёте" if reason == 4 else None, day))
            writeoff_lines.append((counter, product_id,
                                   (quantity * Decimal("0.05")).quantize(Decimal("0.001"))))

    writer.insert("transfer_document", "document_number, enterprise_id, dispatcher_id, created_at", transfers)
    writer.insert("transfer_line", "document_number, product_id, transferred_quantity, sale_price", transfer_lines)
    writer.insert("writeoff_document", "writeoff_id, reason_id, responsible_employee_id, custom_reason, writeoff_date", writeoffs)
    writer.insert("writeoff_line", "writeoff_id, product_id, written_off_quantity", writeoff_lines)


def synchronize_sequences(stream):
    for table, column in (("supplier", "supplier_id"), ("product", "product_id"),
                          ("employee", "employee_id"), ("trading_enterprise", "enterprise_id"),
                          ("supply_agreement", "agreement_id"), ("writeoff_document", "writeoff_id")):
        stream.write(f"SELECT setval(pg_get_serial_sequence('don.{table}', '{column}'), "
                     f"COALESCE((SELECT max({column}) FROM don.{table}), 1), "
                     f"EXISTS (SELECT 1 FROM don.{table}));\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scale", type=int, default=10,
                        help="Масштаб 1..1000; по умолчанию 10: 100 поставщиков, 300 товаров")
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument("--months", type=int, default=12, help="Период: условные месяцы по 30 дней")
    parser.add_argument("--start-date", type=date.fromisoformat, default=date(2025, 1, 1))
    parser.add_argument("--output", type=Path,
                        default=Path(__file__).resolve().parents[1] / "generated" / "test_data.sql")
    args = parser.parse_args()
    if not 1 <= args.scale <= 1000:
        parser.error("--scale должен быть от 1 до 1000")
    if not 4 <= args.months <= 60:
        parser.error("--months должен быть от 4 до 60")
    # Проверяем диапазон дат до открытия/перезаписи выходного файла.
    try:
        snapshot = args.start_date + timedelta(days=args.months * 30 + 60)
    except OverflowError:
        parser.error("Период выходит за допустимый диапазон дат Python")
    if args.start_date < date(2024, 1, 1):
        parser.error("--start-date должен быть не ранее 2024-01-01 (дата приёма тестовых сотрудников)")

    rng = random.Random(args.seed)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    temporary = args.output.with_name(args.output.name + ".tmp")
    try:
        with temporary.open("w", encoding="utf-8", newline="\n") as stream:
            stream.write("-- Синтетические данные. Выполнять после 01_schema.sql и 02_seed.sql.\n")
            stream.write(f"-- scale={args.scale}; seed={args.seed}; months={args.months}; start={args.start_date}\n")
            stream.write("SET standard_conforming_strings = on;\n\n")
            writer = SqlWriter(stream)
            suppliers, products = 10 * args.scale, 30 * args.scale
            generate_people(writer, args.scale)
            generate_suppliers(writer, suppliers)
            generate_products(writer, products, rng)
            enterprises, categories = generate_enterprises(writer, args.scale)
            events, snapshot = generate_agreements(writer, suppliers, products * 4 // 5, products,
                                                  args.scale, args.months, args.start_date, rng)
            generate_outgoing(writer, events, enterprises, categories, args.scale, snapshot, rng)
            synchronize_sequences(stream)
            stream.write(f"\n-- Дата снимка тестовых данных: {snapshot}\n")
        temporary.replace(args.output)
    except Exception:
        temporary.unlink(missing_ok=True)
        raise
    print(f"Создан {args.output}; дата снимка {snapshot}; seed={args.seed}")
    for table, count in writer.counts.items():
        print(f"  {table}: {count}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
