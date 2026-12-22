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

echo "ALL CLUSTER-SQL TESTS PASSED!"
