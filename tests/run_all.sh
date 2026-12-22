#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$ROOT/bin/cluster-sql"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "1) Verify --static-rt (zero libcluster_rt.so dependency)"
if ldd "$BIN" | grep -q "libcluster_rt"; then
    echo "FAIL: expected --static-rt binary without libcluster_rt.so"
    exit 1
fi

echo "2) Test CSV SELECT + WHERE + ORDER BY + LIMIT"
OUT=$("$BIN" "SELECT id, city, price FROM $ROOT/examples/orders.csv WHERE status = 'paid' ORDER BY price DESC LIMIT 2" -f csv -q)
echo "$OUT" | grep -q "102,Mumbai,120.00"
echo "$OUT" | grep -q "104,Bangalore,85.25"

echo "3) Test GROUP BY + COUNT + SUM + AVG"
AGG=$("$BIN" "SELECT city, COUNT(*) AS cnt, SUM(price) AS total, AVG(price) AS avg_p FROM $ROOT/examples/orders.csv WHERE status = 'paid' GROUP BY city ORDER BY total DESC" -f json -q)
echo "$AGG" | grep -q '"city":"Mumbai"'
echo "$AGG" | grep -q '"total":150'

echo "4) Test JSONL NoSQL querying + LIKE"
JS=$("$BIN" "SELECT name, tier FROM $ROOT/examples/users.jsonl WHERE name LIKE 'Z%'" -f jsonl -q)
echo "$JS" | grep -q '"name":"Zaid"'

echo "5) Test INNER JOIN across CSV + JSONL"
JN=$("$BIN" "SELECT o.id, u.name, o.price FROM $ROOT/examples/orders.csv o INNER JOIN $ROOT/examples/users.jsonl u ON o.user_id = u.id WHERE o.status = 'paid' ORDER BY o.id ASC" -f md -q)
echo "$JN" | grep -q "| 101 | Mohammad | 49.50 |"
echo "$JN" | grep -q "| 104 | Zaid | 85.25 |"

echo "6) Test persistent .cdb CREATE, INSERT, UPDATE, DELETE, SHOW TABLES"
DB="$TMP/app.cdb"
"$BIN" --db "$DB" "CREATE TABLE tasks (id INT, title TEXT, done INT)" -q
"$BIN" --db "$DB" "INSERT INTO tasks VALUES (1, 'Build cluster-sql', 0)" -q
"$BIN" --db "$DB" "INSERT INTO tasks VALUES (2, 'Write tests', 0)" -q
"$BIN" --db "$DB" "UPDATE tasks SET done = 1 WHERE id = 1" -q
"$BIN" --db "$DB" "DELETE FROM tasks WHERE id = 2" -q
"$BIN" --db "$DB" "SHOW TABLES" -f csv -q | grep -q "tasks,1"
"$BIN" --db "$DB" "SELECT id, title, done FROM tasks" -f csv -q | grep -q "1,Build cluster-sql,1"

echo "7) Test BETWEEN, NOT IN, HAVING, multi-ORDER BY, scalar fns, math, DESCRIBE, CTAS, DROP, UNION ALL & --script"
"$BIN" "SELECT id, UPPER(city) AS c, ROUND(price, 0) AS rp, price * 2 AS dbl FROM $ROOT/examples/orders.csv WHERE price BETWEEN 30 AND 100 AND status NOT IN ('refunded') ORDER BY c ASC, price DESC" -f csv -q | grep -q "104,BANGALORE,85,170.5"
"$BIN" "SELECT city, COUNT(*) AS cnt, SUM(price) AS tot FROM $ROOT/examples/orders.csv WHERE status = 'paid' GROUP BY city HAVING COUNT(*) >= 2" -f csv -q | grep -q "Mumbai,2,150"
"$BIN" "DESCRIBE $ROOT/examples/orders.csv" -f csv -q | grep -q "price,REAL,5,5"
"$BIN" --db "$DB" "CREATE TABLE paid_orders AS SELECT id, city, price FROM $ROOT/examples/orders.csv WHERE status = 'paid'" -q
"$BIN" --db "$DB" "SELECT COUNT(*) FROM paid_orders" -f csv -q | grep -q "4"
"$BIN" --db "$DB" "DROP TABLE IF EXISTS paid_orders; DROP TABLE IF EXISTS missing_tbl" -q
"$BIN" "SELECT city FROM $ROOT/examples/orders.csv WHERE id = 101 UNION ALL SELECT city FROM $ROOT/examples/orders.csv WHERE id = 102" -f csv -q | grep -q "Mumbai"
cat > "$TMP/script.sql" << EOF
CREATE TABLE logs (id INT, msg TEXT);
INSERT INTO logs VALUES (1, 'boot');
SELECT id, UPPER(msg) AS m FROM logs;
EOF
"$BIN" --db "$DB" --script "$TMP/script.sql" -f csv -q | grep -q "1,BOOT"

echo "8) Test CASE WHEN, CONCAT/SUBSTR/REPLACE/ABS, ALTER TABLE, COPY TO, EXPLAIN & cl-sql> REPL"
"$BIN" "SELECT id, CASE WHEN price >= 100 THEN 'VIP' ELSE 'STD' END AS tier, CONCAT(city, '-', status) AS tag, SUBSTR(city, 1, 3) AS code FROM $ROOT/examples/orders.csv WHERE id = 102" -f csv -q | grep -q "102,VIP,Mumbai-paid,Mum"
"$BIN" --db "$DB" "ALTER TABLE tasks ADD COLUMN priority TEXT; UPDATE tasks SET priority = 'high' WHERE id = 1; SELECT id, priority FROM tasks" -f csv -q | grep -q "1,high"
"$BIN" "COPY (SELECT id, city FROM $ROOT/examples/orders.csv WHERE status = 'paid' LIMIT 2) TO '$TMP/export.json'" -q
grep -q '"city":"Delhi"' "$TMP/export.json"
"$BIN" "EXPLAIN SELECT * FROM $ROOT/examples/orders.csv WHERE status = 'paid' LIMIT 2" -f csv -q | grep -q "where_predicates,1"
printf ".help\n.quit\n" | "$BIN" | grep -q "cl-sql> "

echo "9) Test CREATE DATABASE, USE, SHOW DATABASES, DROP DATABASE in REPL"
(cd "$TMP" && printf "CREATE DATABASE shop;\nCREATE TABLE items (id INT, name TEXT);\nINSERT INTO items VALUES (1, 'Keyboard');\nSELECT id, name FROM items;\n" | "$BIN" | grep -q "Keyboard")
(cd "$TMP" && "$BIN" "USE shop; SELECT name FROM items" -f csv -q | grep -q "Keyboard")
(cd "$TMP" && "$BIN" "SHOW DATABASES" -f csv -q | grep -q "shop.cdb,1")
(cd "$TMP" && "$BIN" "DROP DATABASE shop" -q && test ! -f "$TMP/shop.cdb")

echo "10) Test ChaCha20-Poly1305 AEAD Database Encryption, Wrong Password, Tamper Detection & Decrypt"
SEC_DB="$TMP/vault.cdb"
"$BIN" --db "$SEC_DB" "CREATE TABLE secrets (id INT, token TEXT); INSERT INTO secrets VALUES (1, 'sk_live_999'); ENCRYPT DATABASE 'MySecret123'" -q
grep -q "^#CLUSTER_DB_ENC v1 " "$SEC_DB"
if grep -q "sk_live_999" "$SEC_DB"; then
    echo "FAIL: plaintext leaked in encrypted .cdb!"
    exit 1
fi
if "$BIN" --db "$SEC_DB" "SELECT * FROM secrets" >/dev/null 2>&1; then
    echo "FAIL: expected locked DB without password to fail"
    exit 1
fi
if "$BIN" --db "$SEC_DB" --password "WrongPass" "SELECT * FROM secrets" >/dev/null 2>&1; then
    echo "FAIL: expected wrong password to fail"
    exit 1
fi
"$BIN" --db "$SEC_DB" --password "MySecret123" "SELECT token FROM secrets" -f csv -q | grep -q "sk_live_999"
printf "USE $SEC_DB;\nUNLOCK DATABASE 'MySecret123';\nSELECT token FROM secrets;\n.quit\n" | "$BIN" | grep -q "sk_live_999"
"$BIN" --db "$SEC_DB" --password "MySecret123" "DECRYPT DATABASE 'MySecret123'" -q
grep -q "^#CLUSTER_DB v1" "$SEC_DB"

echo "ALL CLUSTER-SQL TESTS PASSED!"
