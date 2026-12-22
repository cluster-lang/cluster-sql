# cluster-sql

> **Status:** Active development — ready for testing and real-world use. Built **100% in pure Cluster** (`.cl`) with **zero external dependencies** (`184 KB` self-contained Linux binary).

An embedded SQL + NoSQL-JSONL query engine and single-file `.cdb` database CLI. Query `.csv`, `.tsv`, and `.jsonl` files directly from disk or `stdin` in **~1 ms** with zero Python, Pandas, DuckDB, or SQLite/MySQL/PostgreSQL server setup.

---

## Features
- **Direct File SQL (Zero ETL):** Query `.csv`, `.tsv`, `.jsonl` / `.ndjson`, or `stdin` (`FROM -`) directly.
- **Full Analytical Queries:** `SELECT [DISTINCT]`, `CASE WHEN ... THEN ... ELSE ... END`, scalar functions (`UPPER`, `LOWER`, `LENGTH`, `TRIM`, `ROUND`, `COALESCE`, `CONCAT`, `SUBSTR`, `REPLACE`, `ABS`, `NOW`, `TODAY`), arithmetic (`+`, `-`, `*`, `/`), `WHERE` (`=`, `!=`, `<`, `<=`, `>`, `>=`, `BETWEEN`, `LIKE`, `NOT LIKE`, `IN`, `NOT IN`, `IS NULL`, `IS NOT NULL`, `AND`, `OR`), `INNER JOIN` / `LEFT JOIN`, `GROUP BY`, `HAVING`, `COUNT`/`SUM`/`AVG`/`MIN`/`MAX`, multi-column `ORDER BY [ASC|DESC]`, `LIMIT`, `OFFSET`, and `UNION` / `UNION ALL`.
- **Schema Inspection, Export & Persistent `.cdb` DB:** `CREATE DATABASE`, `USE`, `DROP DATABASE`, `SHOW DATABASES`, `DESCRIBE <file_or_table>`, `EXPLAIN <SELECT ...>`, `COPY (<SELECT ...>) TO '<file>'`, `CREATE TABLE`, `CREATE TABLE ... AS SELECT ...` (CTAS), `ALTER TABLE ... ADD COLUMN ...`, `DROP TABLE [IF EXISTS]`, `INSERT INTO`, `UPDATE`, `DELETE`, `SHOW TABLES`, plus multi-statement `;` and `--script <file.sql>`.
- **6 Output Formats:** `-f table` (default), `csv`, `tsv`, `json`, `jsonl`, `md`.
- **Interactive `cl-sql>` REPL:** Run `cluster-sql` (or `--repl`) with `.tables`, `.schema`, `.format`, `.help`, `.quit`.

---

## Quick Start

```bash
# Query CSV with WHERE, ORDER BY, LIMIT
./bin/cluster-sql "SELECT id, city, price FROM examples/orders.csv WHERE status = 'paid' ORDER BY price DESC LIMIT 2"

# Aggregate & GROUP BY as JSON
./bin/cluster-sql "SELECT city, COUNT(*) AS cnt, SUM(price) AS total FROM examples/orders.csv GROUP BY city ORDER BY total DESC" -f json

# Join CSV + JSONL directly
./bin/cluster-sql "SELECT o.id, u.name, o.price FROM examples/orders.csv o INNER JOIN examples/users.jsonl u ON o.user_id = u.id" -f md

# Persistent embedded .cdb database
./bin/cluster-sql --db app.cdb "CREATE TABLE tasks (id INT, title TEXT, done INT)"
./bin/cluster-sql --db app.cdb "INSERT INTO tasks VALUES (1, 'Ship cluster-sql', 1)"
./bin/cluster-sql --db app.cdb "SELECT * FROM tasks"
```

## License
See [LICENSE](LICENSE).
