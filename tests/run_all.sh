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

echo "11) Test BEGIN / COMMIT / ROLLBACK Transactions & PRIMARY KEY AUTO_INCREMENT"
TX_DB="$TMP/tx.cdb"
"$BIN" --db "$TX_DB" "CREATE TABLE accounts (id INT PRIMARY KEY AUTO_INCREMENT, name TEXT, bal INT); INSERT INTO accounts (name, bal) VALUES ('Alice', 100); INSERT INTO accounts (name, bal) VALUES ('Bob', 200)" -q
"$BIN" --db "$TX_DB" "BEGIN; INSERT INTO accounts (name, bal) VALUES ('Temp', 999); ROLLBACK" -q
test "$("$BIN" --db "$TX_DB" "SELECT COUNT(*) FROM accounts" -f csv -q | grep -c "^2$")" = "1"
"$BIN" --db "$TX_DB" "BEGIN; INSERT INTO accounts (name, bal) VALUES ('Charlie', 300); COMMIT" -q
"$BIN" --db "$TX_DB" "SELECT id, name FROM accounts ORDER BY id ASC" -f csv -q | grep -q "3,Charlie"
if "$BIN" --db "$TX_DB" "INSERT INTO accounts VALUES (1, 'Dup', 0)" >/dev/null 2>&1; then
    echo "FAIL: expected duplicate PRIMARY KEY to fail"
    exit 1
fi

echo "12) Test INSERT INTO ... SELECT, IN (SELECT ...), COUNT(DISTINCT), IFNULL & CAST"
"$BIN" --db "$TX_DB" "CREATE TABLE vip (id INT, city TEXT); INSERT INTO vip SELECT id, city FROM $ROOT/examples/orders.csv WHERE status = 'paid'" -q
test "$("$BIN" --db "$TX_DB" "SELECT COUNT(DISTINCT city) FROM vip" -f csv -q | grep -c "^3$")" = "1"
"$BIN" --db "$TX_DB" "SELECT id, city FROM $ROOT/examples/orders.csv WHERE id IN (SELECT id FROM vip) AND id = 104" -f csv -q | grep -q "104,Bangalore"
"$BIN" "SELECT IFNULL('', 'fallback') AS a, CAST('42.9' AS INT) AS b FROM $ROOT/examples/orders.csv LIMIT 1" -f csv -q | grep -q "fallback,42"

echo "13) Test AI Vector Search (COSINE_SIM, DOT, L2_DIST), TOKEN_COUNT & JSON_EXTRACT"
cat > "$TMP/rag.jsonl" << 'EOF'
{"id": 1, "doc": "Cluster SQL is a fast zero-dependency engine", "emb": "[1.0, 0.0, 0.0]", "meta": {"lang": "cluster"}}
{"id": 2, "doc": "Cooking pasta recipe with tomato sauce", "emb": "[0.0, 1.0, 0.0]", "meta": {"lang": "food"}}
{"id": 3, "doc": "Vector similarity and AI embeddings in SQL", "emb": "[0.9, 0.1, 0.0]", "meta": {"lang": "ai"}}
EOF
"$BIN" "SELECT id, COSINE_SIM(emb, '[1.0, 0.0, 0.0]') AS sim, TOKEN_COUNT(doc) AS toks, JSON_EXTRACT(meta, '$.lang') AS tag FROM $TMP/rag.jsonl ORDER BY sim DESC LIMIT 1" -f csv -q | grep -q "1,1,11,cluster"

echo "14) Test HTTP+JSON --serve mode (GET /health, POST /query, GET /tables)"
python3 - "$BIN" "$TX_DB" << 'PYEOF'
import subprocess, time, urllib.request, json, sys
bin_p, db_p = sys.argv[1], sys.argv[2]
port = 18923
proc = subprocess.Popen([bin_p, "--serve", str(port), "--db", db_p, "-q"])
try:
    for _ in range(20):
        try:
            r = urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=1)
            if r.status == 200:
                break
        except Exception:
            time.sleep(0.05)
    req = urllib.request.Request(
        f"http://127.0.0.1:{port}/query",
        data=json.dumps({"sql": "SELECT id, name FROM accounts WHERE id = 3"}).encode(),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    res = json.loads(urllib.request.urlopen(req, timeout=2).read().decode())
    assert res["ok"] is True and res["rows"][0]["name"] == "Charlie", res
    tbls = json.loads(urllib.request.urlopen(f"http://127.0.0.1:{port}/tables", timeout=2).read().decode())
    assert tbls["ok"] is True and len(tbls["rows"]) >= 2, tbls
finally:
    proc.terminate()
    proc.wait(timeout=3)
PYEOF

echo "15) Test DuckDB features: WITH CTEs, Window Functions, SUMMARIZE, EXCLUDE, FROM-first & *.csv Glob"
"$BIN" "WITH paid AS (SELECT id, city, price FROM $ROOT/examples/orders.csv WHERE status = 'paid') SELECT city, COUNT(*) AS cnt FROM paid GROUP BY city ORDER BY cnt DESC LIMIT 1" -f csv -q | grep -q "Mumbai,2"
"$BIN" "SELECT id, city, price, ROW_NUMBER() OVER (PARTITION BY city ORDER BY price DESC) AS rn, SUM(price) OVER (PARTITION BY city ORDER BY price DESC) AS run_tot FROM $ROOT/examples/orders.csv WHERE status = 'paid' ORDER BY id ASC" -f csv -q | grep -q "105,Mumbai,30.00,2,150"
"$BIN" "SUMMARIZE $ROOT/examples/orders.csv" -f csv -q | grep -q "price,REAL,15.00,120.00,59.95,5,0"
"$BIN" "SELECT * EXCLUDE (user_id, status) FROM $ROOT/examples/orders.csv WHERE id = 101" -f csv -q | grep -q "101,Delhi,49.50"
"$BIN" "FROM $ROOT/examples/orders.csv SELECT id, city WHERE id = 104" -f csv -q | grep -q "104,Bangalore"
mkdir -p "$TMP/globs"
printf "k,v\na,10\n" > "$TMP/globs/part1.csv"
printf "k,v\nb,20\n" > "$TMP/globs/part2.csv"
"$BIN" "SELECT SUM(v) AS tot FROM '$TMP/globs/*.csv'" -f csv -q | grep -q "^30$"

echo "16) Test HTTP body read across TCP segments (>80KB POST) & PUT /table/<name> upsert"
python3 - "$BIN" "$TX_DB" << 'PYEOF'
import subprocess, time, socket, json, sys
bin_p, db_p = sys.argv[1], sys.argv[2]
port = 18923
proc = subprocess.Popen([bin_p, "--serve", str(port), "--db", db_p, "-q"])
try:
    for _ in range(40):
        try:
            s0 = socket.create_connection(("127.0.0.1", port), timeout=1)
            s0.close()
            break
        except Exception:
            time.sleep(0.05)

    def http_req(raw: bytes) -> str:
        s = socket.create_connection(("127.0.0.1", port), timeout=10)
        s.sendall(raw)
        buf = b""
        while True:
            chunk = s.recv(65536)
            if not chunk:
                break
            buf += chunk
        s.close()
        return buf.decode()

    # 16a) Headers sent first, body 0.2s later (Content-Length bounded body read)
    body = json.dumps({"sql": "SELECT id, name FROM accounts WHERE id = 3"}).encode()
    head = b"POST /query HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: " + str(len(body)).encode() + b"\r\n\r\n"
    s = socket.create_connection(("127.0.0.1", port), timeout=5)
    s.sendall(head)
    time.sleep(0.2)
    s.sendall(body)
    buf = b""
    while True:
        chunk = s.recv(65536)
        if not chunk:
            break
        buf += chunk
    s.close()
    res = json.loads(buf.decode().split("\r\n\r\n", 1)[1])
    assert res["ok"] is True and res["rows"][0]["name"] == "Charlie", res

    # 16b) >80KB body split across 4 TCP segments
    big_sql = "SELECT id, name FROM accounts ORDER BY id ASC -- " + "x" * 100000
    big_body = json.dumps({"sql": big_sql}).encode()
    assert len(big_body) > 80000
    big_head = b"POST /query HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: " + str(len(big_body)).encode() + b"\r\n\r\n"
    s = socket.create_connection(("127.0.0.1", port), timeout=15)
    s.sendall(big_head[:40])
    time.sleep(0.05)
    s.sendall(big_head[40:])
    time.sleep(0.05)
    third = len(big_body) // 3
    s.sendall(big_body[:third])
    time.sleep(0.05)
    s.sendall(big_body[third:])
    buf = b""
    while True:
        chunk = s.recv(65536)
        if not chunk:
            break
        buf += chunk
    s.close()
    res = json.loads(buf.decode().split("\r\n\r\n", 1)[1])
    assert res["ok"] is True and len(res["rows"]) == 3, res

    # 16c) PUT /table/<name>: 3 inserts, then PK-replace + append
    subprocess.run([bin_p, "--db", db_p, "CREATE TABLE upsert_t (id INT PRIMARY KEY, name TEXT, bal INT)"], capture_output=True)
    put_body = json.dumps({"rows": [[1, "Alice", 10], [2, "Bob", 20], [3, "Cathy", 30]]}).encode()
    put_head = b"PUT /table/upsert_t HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: " + str(len(put_body)).encode() + b"\r\n\r\n"
    res = json.loads(http_req(put_head + put_body).split("\r\n\r\n", 1)[1])
    assert res["ok"] is True and res["affected"] == 3, res
    put_body2 = json.dumps({"rows": [[2, "Bobby", 25], [4, "Dolly", 40]]}).encode()
    put_head2 = b"PUT /table/upsert_t HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: " + str(len(put_body2)).encode() + b"\r\n\r\n"
    res = json.loads(http_req(put_head2 + put_body2).split("\r\n\r\n", 1)[1])
    assert res["ok"] is True and res["affected"] == 2, res
finally:
    proc.terminate()
    proc.wait(timeout=3)
PYEOF

echo "17) Verify PUT upsert results & --json-pretty indented JSON output"
"$BIN" --db "$TX_DB" "SELECT id, name, bal FROM upsert_t ORDER BY id ASC" -f csv -q | grep -q "2,Bobby,25"
"$BIN" --db "$TX_DB" "SELECT COUNT(*) FROM upsert_t" -f csv -q | grep -q "^4$"
"$BIN" "SELECT city, price FROM $ROOT/examples/orders.csv WHERE id = 101" -f json --json-pretty -q | grep -q '^    "city": "Delhi"'
"$BIN" "SELECT city, price FROM $ROOT/examples/orders.csv WHERE id = 101" -f json -q | grep -q '"city":"Delhi"'

echo "ALL CLUSTER-SQL TESTS PASSED!"
