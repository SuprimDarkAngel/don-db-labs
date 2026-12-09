#!/usr/bin/env bash
# Запускается обычным пользователем WSL; sudo используется только для psql/createdb.
set -Eeuo pipefail

PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
DB_NAME="don_lab"
SCALE=10
SEED=42
MONTHS=12
START_DATE=2025-01-01
DIRECT=false
EARLY_TRANSFERS=false

usage() {
    cat <<'HELP'
Пересоздание только схемы don, с удалением всех её данных.
Использование: bash scripts/rebuild.sh [параметры]
  --db NAME          База данных (по умолчанию don_lab)
  --scale N          Масштаб данных 1..1000 (по умолчанию 10)
  --seed N           Начальное значение генератора (по умолчанию 42)
  --months N         Условные месяцы по 30 дней, 4..60 (по умолчанию 12)
  --start-date DATE  Дата начала YYYY-MM-DD (по умолчанию 2025-01-01)
  --early-transfers  Добавить до 50 ранних передач для запроса 3 ЛР5
  --direct           Использовать текущую роль/PGHOST/PGUSER без sudo
  --help             Эта справка
Пример: bash scripts/rebuild.sh --db don_lab_demo --early-transfers
HELP
}

while (($#)); do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        --direct) DIRECT=true; shift ;;
        --early-transfers) EARLY_TRANSFERS=true; shift ;;
        --db|--scale|--seed|--months|--start-date)
            if (($# < 2)); then echo "Нет значения для $1" >&2; exit 2; fi
            case "$1" in
                --db) DB_NAME="$2" ;;
                --scale) SCALE="$2" ;;
                --seed) SEED="$2" ;;
                --months) MONTHS="$2" ;;
                --start-date) START_DATE="$2" ;;
            esac
            shift 2 ;;
        *) echo "Неизвестный параметр: $1" >&2; usage >&2; exit 2 ;;
    esac
done

# Разрешаем простые SQL-идентификаторы; значения никогда не исполняются как команды.
if [[ ! "$DB_NAME" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
    echo "Имя базы: только латинские буквы, цифры и подчёркивание; первая не цифра." >&2
    exit 2
fi
for command in python3 psql pg_isready createdb; do
    command -v "$command" >/dev/null || { echo "Не найдена команда: $command" >&2; exit 1; }
done

if [[ "$DIRECT" == true ]]; then
    PSQL=(psql -X -v ON_ERROR_STOP=1)
    CREATE_DB=(createdb)
    READY=(pg_isready)
else
    command -v sudo >/dev/null || { echo "Нужен sudo или режим --direct" >&2; exit 1; }
    PSQL=(sudo -u postgres psql -X -v ON_ERROR_STOP=1)
    CREATE_DB=(sudo -u postgres createdb)
    READY=(sudo -u postgres pg_isready)
fi

"${READY[@]}" || { echo "Запустите PostgreSQL: sudo service postgresql start" >&2; exit 1; }

# Генерация до изменения базы: неверные параметры/ошибка Python не удалят схему.
mkdir -p -- "$PROJECT_DIR/generated" "$PROJECT_DIR/results"
python3 "$PROJECT_DIR/scripts/generate_data.py" --scale "$SCALE" --seed "$SEED" \
    --months "$MONTHS" --start-date "$START_DATE" --output "$PROJECT_DIR/generated/test_data.sql"

# Собираем весь SQL до изменения базы: отсутствующий файл не должен привести
# к выполнению одного reset и последующему COMMIT пустой схемы.
BUILD_SQL="$PROJECT_DIR/generated/rebuild.sql"
cat -- "$PROJECT_DIR/sql/00_reset.sql" "$PROJECT_DIR/sql/01_schema.sql" \
    "$PROJECT_DIR/sql/02_seed.sql" "$PROJECT_DIR/generated/test_data.sql" \
    "$PROJECT_DIR/sql/03_views.sql" "$PROJECT_DIR/sql/04_checks.sql" > "$BUILD_SQL.tmp"
# Тестовые нарушения добавляются после проверки обычных данных.
# Все операции остаются внутри одной транзакции пересоздания схемы.
if [[ "$EARLY_TRANSFERS" == true ]]; then
    cat >> "$BUILD_SQL.tmp" <<'EARLY_SQL'
-- Намеренные ранние передачи для демонстрации запроса 3 ЛР5.
WITH first_deliveries AS (
    SELECT l.product_id,
           MIN(i.delivery_date) AS first_delivery_date,
           ROUND(MAX(a.supply_price) * 1.20, 2) AS sale_price
    FROM don.invoice_line l
    JOIN don.invoice i USING (internal_number)
    JOIN don.agreement_line a
      ON a.agreement_id = i.agreement_id AND a.product_id = l.product_id
    GROUP BY l.product_id
    ORDER BY l.product_id
    LIMIT 50
),
recipient AS (
    SELECT MIN(enterprise_id) AS enterprise_id
    FROM don.trading_enterprise
    WHERE enterprise_type = 'Универсальное'
),
dispatcher AS (
    SELECT MIN(e.employee_id) AS employee_id
    FROM don.employee e
    JOIN don.position p USING (position_id)
    WHERE p.name = 'Диспетчер'
),
added_documents AS (
    INSERT INTO don.transfer_document (
        document_number, enterprise_id, dispatcher_id, created_at
    )
    SELECT 'TEST-LAB5-EARLY-' || f.product_id,
           r.enterprise_id, d.employee_id, f.first_delivery_date - 1
    FROM first_deliveries f
    CROSS JOIN recipient r
    CROSS JOIN dispatcher d
    ON CONFLICT (document_number) DO NOTHING
    RETURNING document_number
),
added_lines AS (
    INSERT INTO don.transfer_line (
        document_number, product_id, transferred_quantity, sale_price
    )
    SELECT d.document_number, f.product_id, 1, f.sale_price
    FROM added_documents d
    JOIN first_deliveries f
      ON d.document_number = 'TEST-LAB5-EARLY-' || f.product_id
    RETURNING document_number
)
SELECT COUNT(*) AS "Добавлено тестовых передач"
FROM added_lines;
EARLY_SQL
fi
echo 'ANALYZE;' >> "$BUILD_SQL.tmp"
mv -- "$BUILD_SQL.tmp" "$BUILD_SQL"

# Если база уже существует, не пересоздаём её. Другие схемы не затрагиваются.
EXISTS="$("${PSQL[@]}" -d postgres -Atc "SELECT 1 FROM pg_database WHERE datname = '$DB_NAME'")"
if [[ "$EXISTS" != 1 ]]; then
    "${CREATE_DB[@]}" -- "$DB_NAME"
fi

echo "Пересоздаётся схема don в базе $DB_NAME. Её старые данные будут удалены."
# stdin позволяет работать из папок Windows с пробелами/кириллицей, без прав
# чтения файлов проекта для системного пользователя postgres.
# -f - и -1 объединяют все команды в одну транзакцию; ошибка вызывает ROLLBACK.
"${PSQL[@]}" -d "$DB_NAME" --single-transaction -f - < "$BUILD_SQL" 2>&1 \
    | tee "$PROJECT_DIR/results/rebuild.log"

if [[ "$EARLY_TRANSFERS" == true ]]; then
    echo "Готово!"
else
    echo "Готово. Проверки пройдены. Журнал: $PROJECT_DIR/results/rebuild.log"
fi
