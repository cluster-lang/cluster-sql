// Entry point and interactive REPL for cluster-sql.

import std.sysutil
import std.strings
import src.sql_util
import src.sql_parser
import src.sql_exec
import src.sql_format
import src.sql_http

fn print_usage():
    put "cluster-sql 1.0.0 - Embedded Pure-Cluster SQL Engine for CSV, TSV, JSONL & .cdb"
    put ""
    put "USAGE:"
    put "  cluster-sql \"<SQL>\" [options]"
    put "  cluster-sql --db app.cdb --repl"
    put ""
    put "OPTIONS:"
    put "  -d, --db <file.cdb>      Persistent single-file .cdb database"
    put "  -p, --password <secret>  Password for encrypted .cdb database (ChaCha20-Poly1305)"
    put "  -f, --format <fmt>       table | csv | tsv | json | jsonl | md (default: table)"
    put "      --json-pretty        Indented JSON output (one key per line) for -f json"
    put "  -s, --script <file.sql>  Execute multi-statement .sql script file"
    put "  -o, --output <path>      Write output to file instead of stdout"
    put "      --serve <port>       Start HTTP+JSON SQL server (POST /query, GET /tables)"
    put "      --repl               Start interactive SQL prompt"
    put "  -q, --quiet              Suppress row count / timing footer"
    put "  -h, --help               Show help"
    put "  -V, --version            Show version"

fn run_one_sql(sql: string, &db_path: string, &db_pass: string, format: string, out_path: string, quiet: int, json_pretty: int) -> int:
    t0 := sys_mono_ms()
    q := sql_parse(sql)
    if q.stmt == "COPY":
        sub_q := sql_parse(q.union_sql)
        sub_res := sql_execute_sec(sub_q, db_path, db_pass)
        if sub_res.ok == 0:
            put "SQL Error: " + sub_res.error
            return 1
        mut exp_fmt := "csv"
        if sql_ends_with_ci(q.from_src, ".json") == 1: exp_fmt = "json"
        elif sql_ends_with_ci(q.from_src, ".jsonl") == 1 or sql_ends_with_ci(q.from_src, ".ndjson") == 1: exp_fmt = "jsonl"
        elif sql_ends_with_ci(q.from_src, ".tsv") == 1: exp_fmt = "tsv"
        elif sql_ends_with_ci(q.from_src, ".md") == 1: exp_fmt = "md"
        rendered := fmt_render_table(sub_res.table, exp_fmt, json_pretty)
        file_write(q.from_src, rendered)
        dt := sys_mono_ms() - t0
        if quiet == 0:
            put "[OK] Exported " + to_text(list_size(sub_res.table.rows)) + " row(s) -> " + q.from_src + " (" + to_text(dt) + " ms)"
        return 0
    res := sql_execute_sec(q, db_path, db_pass)
    if res.ok == 0:
        put "SQL Error: " + res.error
        return 1
    if q.stmt == "CREATE_DB" or q.stmt == "USE_DB":
        db_path = sql_norm_db_path(q.table_name)
    elif q.stmt == "DROP_DB":
        if db_path == sql_norm_db_path(q.table_name):
            db_path = ""
    elif q.stmt == "ENCRYPT_DB" or q.stmt == "UNLOCK_DB":
        db_pass = q.table_name
    elif q.stmt == "DECRYPT_DB":
        db_pass = ""
    dt := sys_mono_ms() - t0
    if res.message != "":
        if quiet == 0:
            put res.message + " (" + to_text(dt) + " ms)"
        return 0
    rendered := fmt_render_table(res.table, format, json_pretty)
    if out_path != "":
        file_write(out_path, rendered)
        if quiet == 0:
            put "[OK] Wrote " + to_text(list_size(res.table.rows)) + " row(s) -> " + out_path + " (" + to_text(dt) + " ms)"
    else:
        put rendered
        if quiet == 0 and format == "table":
            put "(" + to_text(list_size(res.table.rows)) + " rows, " + to_text(dt) + " ms)"
    return 0

fn run_multi_sql(sql_text: string, &db_path: string, &db_pass: string, format: string, out_path: string, quiet: int, json_pretty: int) -> int:
    stmts := sql_split_statements(sql_text)
    mut i := 0
    while i < list_size(stmts):
        rc := run_one_sql(stmts[(i)], db_path, db_pass, format, out_path, quiet, json_pretty)
        if rc != 0:
            return rc
        i = i + 1
    return 0

fn repl_prompt():
    sys_posix_write(1, str_cstr("cl-sql> "), 8)

fn run_repl(initial_db: string, initial_pass: string, initial_format: string, initial_pretty: int):
    mut db_path := initial_db
    mut db_pass := initial_pass
    mut format := initial_format
    mut json_pretty := initial_pretty
    put "cluster-sql 1.3.0 REPL (type '.help' for commands, '.quit' to exit)"
    while 1 == 1:
        repl_prompt()
        mut eof := 0
        line := str_trim(sql_read_stdin_line(eof))
        if eof == 1 or line == "exit" or line == "quit" or line == ".quit" or line == ".exit":
            break
        if line == "":
            continue
        if line == ".help":
            put "REPL commands:"
            put "  .tables               List tables in --db"
            put "  .schema <file|table>  Show column types & stats"
            put "  .format <fmt>         Set output format (table|csv|tsv|json|jsonl|md)"
            put "  .quit                 Exit REPL"
            continue
        if line == ".tables":
            run_one_sql("SHOW TABLES", db_path, db_pass, format, "", 0, json_pretty)
            continue
        if sql_starts_with_ci(line, ".schema ") == 1:
            tgt := str_trim(substring(line, 8, len(line) - 8))
            run_one_sql("DESCRIBE " + tgt, db_path, db_pass, format, "", 0, json_pretty)
            continue
        if sql_starts_with_ci(line, ".format ") == 1:
            format = sql_str_lower(str_trim(substring(line, 8, len(line) - 8)))
            put "Format set to: " + format
            continue
        if line == ".pretty":
            json_pretty = if json_pretty == 1: 0 else: 1
            put "JSON pretty: " + (if json_pretty == 1: "on" else: "off")
            continue
        run_multi_sql(line, db_path, db_pass, format, "", 0, json_pretty)

fn main() -> int:
    if sys_arg_has("-h") == 1 or sys_arg_has("--help") == 1:
        print_usage()
        return 0
    if sys_arg_has("-V") == 1 or sys_arg_has("--version") == 1:
        put "cluster-sql 1.0.0 (pure Cluster)"
        return 0

    mut db_path := ""
    mut db_pass := ""
    mut format := "table"
    mut out_path := ""
    mut script_path := ""
    mut serve_port := 0
    mut quiet := 0
    mut repl := 0
    mut json_pretty := 0
    mut sql := ""

    argc := sys_argc()
    mut i := 0
    while i < argc:
        a := sys_arg(i)
        if a == "-d" or a == "--db":
            if i + 1 >= argc:
                put "Error: missing value for " + a
                return 2
            i = i + 1; db_path = sys_arg(i)
        elif a == "-p" or a == "--password":
            if i + 1 >= argc:
                put "Error: missing value for " + a
                return 2
            i = i + 1; db_pass = sys_arg(i)
        elif a == "-f" or a == "--format":
            if i + 1 >= argc:
                put "Error: missing value for " + a
                return 2
            i = i + 1; format = sql_str_lower(sys_arg(i))
        elif a == "-s" or a == "--script":
            if i + 1 >= argc:
                put "Error: missing value for " + a
                return 2
            i = i + 1; script_path = sys_arg(i)
        elif a == "-o" or a == "--output":
            if i + 1 >= argc:
                put "Error: missing value for " + a
                return 2
            i = i + 1; out_path = sys_arg(i)
        elif a == "-q" or a == "--quiet":
            quiet = 1
        elif a == "--json-pretty":
            json_pretty = 1
        elif a == "--serve":
            if i + 1 >= argc:
                put "Error: missing port for --serve"
                return 2
            i = i + 1
            serve_port = sql_parse_x10k(sys_arg(i)) / 10000
        elif a == "--repl":
            repl = 1
        elif str_starts_with(a, "-") == 1:
            put "Error: unknown option: " + a
            return 2
        else:
            if sql == "":
                sql = a
            else:
                sql = sql + " " + a
        i = i + 1

    if serve_port > 0:
        return sql_run_http_server(serve_port, db_path, db_pass, quiet)
    if script_path != "":
        if file_exists(script_path) == 0:
            put "Error: SQL script not found: " + script_path
            return 1
        return run_multi_sql(file_read(script_path), db_path, db_pass, format, out_path, quiet, json_pretty)
    if repl == 1 or (argc == 0):
        run_repl(db_path, db_pass, format, json_pretty)
        return 0
    if sql == "":
        print_usage()
        return 2
    return run_multi_sql(sql, db_path, db_pass, format, out_path, quiet, json_pretty)
