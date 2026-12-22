# `cluster-sql` Command & AI-Agent Reference (`command.md`)

A complete reference of every CLI flag, REPL command, SQL statement, scalar function, and `.cdb` file format supported by **`cluster-sql`** (`bin/cluster-sql`).

---

## 1. CLI Invocation & Flags

```bash
# Single SQL query on a CSV / TSV / JSONL file
./bin/cluster-sql "SELECT * FROM examples/orders.csv LIMIT 5"

# Query using an active .cdb database
./bin/cluster-sql --db app.cdb "SELECT * FROM users"

# Execute a multi-statement .sql script
./bin/cluster-sql --db app.cdb --script setup.sql

# Read CSV or JSONL from stdin
cat data.csv | ./bin/cluster-sql "SELECT COUNT(*) FROM -" -f csv -q

# Start interactive cl-sql> REPL
./bin/cluster-sql
```

| Flag | Description | Default |
| --- | --- | --- |
| `-d, --db <file.cdb>` | Persistent single-file `.cdb` database | None (auto-set by `CREATE DATABASE` / `USE`) |
| `-p, --password <secret>` | Password for encrypted `.cdb` database (ChaCha20-Poly1305 AEAD) | None |
| `-f, --format <fmt>` | Output format: `table \| csv \| tsv \| json \| jsonl \| md` | `table` |
| `-s, --script <file.sql>` | Execute a multi-statement `;`-separated `.sql` script | None |
| `-o, --output <path>` | Write query output to a file instead of stdout | stdout |
| `--repl` | Launch interactive `cl-sql>` prompt | Auto when 0 args |
| `-q, --quiet` | Suppress `(N rows, X ms)` footer and status messages | Off |
| `-h, --help` | Show CLI help | — |
| `-V, --version` | Show version | — |

---

## 2. Database Management Commands (`.cdb`)

| Command | Description |
| --- | --- |
| `CREATE DATABASE <name>;` | Creates `<name>.cdb` and automatically selects it as active DB |
| `CREATE DATABASE IF NOT EXISTS <name>;` | Creates `<name>.cdb` only if missing (no error if exists) |
| `USE <name>;` | Switches active database to `<name>.cdb` |
| `SHOW DATABASES;` | Lists all `.cdb` files in the current directory with table counts |
| `DROP DATABASE <name>;` | Deletes `<name>.cdb` |
| `DROP DATABASE IF EXISTS <name>;` | Deletes `<name>.cdb` if it exists |
| `ENCRYPT DATABASE '<pass>';` | Encrypts active `.cdb` on disk with ChaCha20-Poly1305 AEAD + 2048-round SHA-256 KDF |
| `UNLOCK DATABASE '<pass>';` | Unlocks an encrypted `.cdb` in the current REPL/script session |
| `DECRYPT DATABASE '<pass>';` | Verifies password and restores `.cdb` to plaintext |

---

## 3. Table DDL & DML Commands (`.cdb`)

| Command | Example |
| --- | --- |
| `CREATE TABLE` | `CREATE TABLE users (id INT, name TEXT, role TEXT, score REAL);` |
| `CREATE TABLE ... AS SELECT` | `CREATE TABLE paid_orders AS SELECT id, city, price FROM examples/orders.csv WHERE status = 'paid';` |
| `ALTER TABLE ... ADD COLUMN` | `ALTER TABLE users ADD COLUMN active INT;` |
| `DROP TABLE [IF EXISTS]` | `DROP TABLE IF EXISTS old_users;` |
| `INSERT INTO` (positional) | `INSERT INTO users VALUES (1, 'Zaid', 'admin', 98.5, 1);` |
| `INSERT INTO` (named cols) | `INSERT INTO users (id, name, role) VALUES (2, 'Aisha', 'dev');` |
| `UPDATE ... SET ... [WHERE]` | `UPDATE users SET active = 1 WHERE score >= 90;` |
| `DELETE FROM ... [WHERE]` | `DELETE FROM users WHERE id = 3;` |
| `SHOW TABLES;` | Lists all tables and row counts in the active `.cdb` database |
| `DESCRIBE <table_or_file>;` | Shows `column`, inferred `type` (`INT`/`REAL`/`TEXT`), `non_null`, `total_rows`, `sample` |

---

## 4. Querying (`SELECT`, `JOIN`, `GROUP BY`, `HAVING`, `ORDER BY`, `UNION`, `COPY`, `EXPLAIN`)

### Supported Clauses
- **Projection:** `SELECT *`, `SELECT DISTINCT col`, `SELECT col AS alias`
- **Sources (`FROM`):** `.csv`, `.tsv`, `.jsonl`, `.ndjson`, `-` / `stdin`, or `.cdb` table name
- **Joins:** `INNER JOIN <src> ON <a.col = b.col>`, `LEFT JOIN <src> ON <a.col = b.col>`
- **Filters (`WHERE`):** `=`, `!=` (`<>`), `<`, `<=`, `>`, `>=`, `BETWEEN a AND b`, `LIKE`, `NOT LIKE`, `IN (...)`, `NOT IN (...)`, `IS NULL`, `IS NOT NULL`, combined with `AND` / `OR`
- **Grouping & Aggregates:** `GROUP BY col1, col2`, `HAVING <cond>`, `COUNT(*)`, `COUNT(col)`, `SUM(col)`, `AVG(col)`, `MIN(col)`, `MAX(col)`
- **Sorting & Paging:** Multi-column `ORDER BY col1 ASC, col2 DESC` (or 1-based column index), `LIMIT N`, `OFFSET M`
- **Set Operations:** `UNION` (deduplicated) and `UNION ALL`
- **Export:** `COPY (<SELECT ...>) TO '<out.(csv|tsv|json|jsonl|md)>';`
- **Plan Inspection:** `EXPLAIN <SELECT ...>;`

### Scalar Functions, `CASE WHEN` & Arithmetic
- **String:** `UPPER(s)`, `LOWER(s)`, `TRIM(s)`, `LENGTH(s)`, `CONCAT(a, b[, c])`, `SUBSTR(s, start[, len])`, `REPLACE(s, old, new)`
- **Math & Nulls:** `ROUND(x, decimals)`, `ABS(x)`, `COALESCE(a, b)`, `a + b`, `a - b`, `a * b`, `a / b`
- **Time:** `NOW()`, `TODAY()` (Unix epoch seconds)
- **Conditional:** `CASE WHEN <col> <op> <val> THEN <then_val> ELSE <else_val> END`

---

## 5. Interactive `cl-sql>` REPL Dot-Commands

| Command | Action |
| --- | --- |
| `.help` | Show REPL dot-commands |
| `.tables` | Run `SHOW TABLES` on active `.cdb` |
| `.schema <file\|table>` | Run `DESCRIBE <file\|table>` |
| `.format <fmt>` | Switch output format (`table`, `csv`, `tsv`, `json`, `jsonl`, `md`) |
| `.quit` / `.exit` | Exit REPL |

---

## 6. `.cdb` File Format Structure

`.cdb` is a clean, deterministic, tab-delimited single-file database format:

```text
#CLUSTER_DB v1
@TABLE users
@COLS id	name	role	score	active
@ROW 1	Zaid	admin	98.5	1
@ROW 2	Aisha	dev	91.0	1
@TABLE paid_orders
@COLS id	city	price
@ROW 101	Delhi	49.50
@ROW 102	Mumbai	120.00
```

- Tabs (`\t`), newlines (`\n`), carriage returns (`\r`), and backslashes (`\`) inside cell values are escaped as `\t`, `\n`, `\r`, `\\`.
