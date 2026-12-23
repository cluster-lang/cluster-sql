// SQL Query Execution Engine (SELECT, JOIN, WHERE, GROUP BY, ORDER BY, LIMIT, .cdb DDL/DML).

import std.strings
import src.sql_util
import src.sql_parser

model ExecResult:
    ok: int := 1
    error: string := ""
    message: string := ""
    table: TableData
    affected: int := 0

fn sql_find_col(cols: vector[string], name: string) -> int:
    // Exact match first, then suffix match after '.' (for aliased JOIN columns like u.name)
    mut i := 0
    while i < list_size(cols):
        if cols[(i)] == name:
            return i
        i = i + 1
    low := sql_str_lower(name)
    i = 0
    while i < list_size(cols):
        if sql_str_lower(cols[(i)]) == low:
            return i
        i = i + 1
    // Try stripping prefix before '.'
    mut dot := -1
    mut k := 0
    while k < len(name):
        if byte_at(name, k) == 46:
            dot = k
            break
        k = k + 1
    if dot >= 0:
        short_nm := sql_str_lower(substring(name, dot + 1, len(name) - dot - 1))
        i = 0
        while i < list_size(cols):
            if sql_str_lower(cols[(i)]) == short_nm:
                return i
            i = i + 1
    // Also match if col has alias prefix and query used bare name
    i = 0
    while i < list_size(cols):
        c := cols[(i)]
        mut cd := -1
        k = 0
        while k < len(c):
            if byte_at(c, k) == 46:
                cd = k
                break
            k = k + 1
        if cd >= 0 and sql_str_lower(substring(c, cd + 1, len(c) - cd - 1)) == low:
            return i
        i = i + 1
    return -1

fn sql_eval_cond(cols: vector[string], row: vector[string], cond: WhereCond) -> int:
    ci := sql_find_col(cols, cond.col)
    val := if ci >= 0 and ci < list_size(row): row[(ci)] else: ""
    if cond.op == "IS NULL":
        return if val == "": 1 else: 0
    if cond.op == "IS NOT NULL":
        return if val != "": 1 else: 0
    if cond.op == "LIKE":
        return sql_like_match(val, cond.val)
    if cond.op == "NOT LIKE":
        return if sql_like_match(val, cond.val) == 1: 0 else: 1
    if cond.op == "BETWEEN":
        return if sql_cmp_values(val, cond.val) >= 0 and sql_cmp_values(val, cond.val2) <= 0: 1 else: 0
    if cond.op == "IN" or cond.op == "NOT IN":
        mut found := 0
        mut k := 0
        while k < list_size(cond.in_vals):
            if sql_cmp_values(val, cond.in_vals[(k)]) == 0:
                found = 1
                break
            k = k + 1
        if cond.op == "NOT IN":
            return if found == 1: 0 else: 1
        return found
    cmp := sql_cmp_values(val, cond.val)
    if cond.op == "=": return if cmp == 0: 1 else: 0
    if cond.op == "!=": return if cmp != 0: 1 else: 0
    if cond.op == "<": return if cmp < 0: 1 else: 0
    if cond.op == "<=": return if cmp <= 0: 1 else: 0
    if cond.op == ">": return if cmp > 0: 1 else: 0
    if cond.op == ">=": return if cmp >= 0: 1 else: 0
    return 0

fn sql_eval_where(cols: vector[string], row: vector[string], conds: vector[WhereCond]) -> int:
    nc := list_size(conds)
    if nc == 0:
        return 1
    mut acc := sql_eval_cond(cols, row, conds[(0)])
    mut i := 1
    while i < nc:
        c := conds[(i)]
        cur := sql_eval_cond(cols, row, c)
        if c.joiner == "OR":
            acc = if acc == 1 or cur == 1: 1 else: 0
        else:
            acc = if acc == 1 and cur == 1: 1 else: 0
        i = i + 1
    return acc

fn sql_compute_agg(agg: string, arg: string, cols: vector[string], rows: vector[vector[string]]) -> string:
    if agg == "COUNT_DISTINCT":
        ci := sql_find_col(cols, arg)
        seen := vector[string]()
        mut i := 0
        while i < list_size(rows):
            v := if ci >= 0 and ci < list_size(rows[(i)]): rows[(i)][(ci)] else: ""
            if v != "":
                mut dup := 0
                mut k := 0
                while k < list_size(seen):
                    if seen[(k)] == v:
                        dup = 1
                        break
                    k = k + 1
                if dup == 0:
                    list_push(seen, v)
            i = i + 1
        return to_text(list_size(seen))
    if agg == "COUNT":
        if arg == "*":
            return to_text(list_size(rows))
        ci := sql_find_col(cols, arg)
        mut cnt := 0
        mut i := 0
        while i < list_size(rows):
            if ci >= 0 and rows[(i)][(ci)] != "":
                cnt = cnt + 1
            i = i + 1
        return to_text(cnt)

    ci := sql_find_col(cols, arg)
    if ci < 0:
        return ""
    if agg == "SUM" or agg == "AVG":
        mut total := 0
        mut cnt := 0
        mut i := 0
        while i < list_size(rows):
            v := rows[(i)][(ci)]
            if sql_is_numeric(v) == 1:
                total = total + sql_parse_x10k(v)
                cnt = cnt + 1
            i = i + 1
        if cnt == 0:
            return "0"
        if agg == "SUM":
            return sql_fmt_x10k(total)
        return sql_fmt_x10k(total / cnt)

    if agg == "MIN" or agg == "MAX":
        mut best := ""
        mut has_best := 0
        mut i := 0
        while i < list_size(rows):
            v := rows[(i)][(ci)]
            if v != "":
                if has_best == 0:
                    best = v; has_best = 1
                else:
                    cmp := sql_cmp_values(v, best)
                    if (agg == "MIN" and cmp < 0) or (agg == "MAX" and cmp > 0):
                        best = v
            i = i + 1
        return best
    return ""

fn sql_row_key(row: vector[string]) -> string:
    mut k := ""
    mut i := 0
    while i < list_size(row):
        if i > 0: k = k + "\x1f"
        k = k + row[(i)]
        i = i + 1
    return k

fn sql_eval_item(it: SelectItem, cols: vector[string], row: vector[string]) -> string:
    if it.is_case == 1:
        cond := WhereCond(col=it.case_col, op=it.case_op, val=it.case_val, in_vals=vector[string](), joiner="AND")
        if sql_eval_cond(cols, row, cond) == 1:
            ci_t := sql_find_col(cols, it.case_then)
            return if ci_t >= 0 and ci_t < list_size(row): row[(ci_t)] else: it.case_then
        ci_e := sql_find_col(cols, it.case_else)
        return if ci_e >= 0 and ci_e < list_size(row): row[(ci_e)] else: it.case_else
    if it.fn_name != "":
        if it.fn_name == "NOW" or it.fn_name == "TODAY":
            return to_text(sys_time_ms() / 1000)
        ci := sql_find_col(cols, it.arg)
        v := if ci >= 0 and ci < list_size(row): row[(ci)] else: it.arg
        if it.fn_name == "UPPER": return sql_str_upper(v)
        if it.fn_name == "LOWER": return sql_str_lower(v)
        if it.fn_name == "TRIM": return str_trim(v)
        if it.fn_name == "LENGTH": return to_text(len(v))
        if it.fn_name == "ABS":
            if sql_is_numeric(v) == 0: return v
            vx := sql_parse_x10k(v)
            return sql_fmt_x10k(if vx < 0: -vx else: vx)
        if it.fn_name == "CONCAT":
            ci2 := sql_find_col(cols, it.fn_arg2)
            v2 := if ci2 >= 0 and ci2 < list_size(row): row[(ci2)] else: it.fn_arg2
            if it.fn_arg3 != "":
                ci3 := sql_find_col(cols, it.fn_arg3)
                v3 := if ci3 >= 0 and ci3 < list_size(row): row[(ci3)] else: it.fn_arg3
                return v + v2 + v3
            return v + v2
        if it.fn_name == "SUBSTR":
            mut st_i := if sql_is_numeric(it.fn_arg2) == 1: (sql_parse_x10k(it.fn_arg2) / 10000) - 1 else: 0
            if st_i < 0: st_i = 0
            if st_i >= len(v): return ""
            mut ln := len(v) - st_i
            if it.fn_arg3 != "" and sql_is_numeric(it.fn_arg3) == 1:
                ln = sql_parse_x10k(it.fn_arg3) / 10000
            if ln < 0: ln = 0
            if st_i + ln > len(v): ln = len(v) - st_i
            return substring(v, st_i, ln)
        if it.fn_name == "REPLACE":
            if it.fn_arg2 == "": return v
            olen := len(it.fn_arg2)
            sb := strbuf_new(len(v) + 16)
            mut ri := 0
            while ri < len(v):
                if ri + olen <= len(v) and substring(v, ri, olen) == it.fn_arg2:
                    strbuf_push(sb, it.fn_arg3)
                    ri = ri + olen
                else:
                    strbuf_push_char(sb, byte_at(v, ri))
                    ri = ri + 1
            out := strbuf_finish(sb)
            strbuf_free(sb)
            return out
        if it.fn_name == "COALESCE" or it.fn_name == "IFNULL":
            if v != "": return v
            ci2 := sql_find_col(cols, it.fn_arg2)
            return if ci2 >= 0 and ci2 < list_size(row): row[(ci2)] else: it.fn_arg2
        if it.fn_name == "CAST":
            if it.fn_arg2 == "INT":
                return if sql_is_numeric(v) == 1: to_text(sql_parse_x10k(v) / 10000) else: "0"
            if it.fn_arg2 == "REAL" or it.fn_arg2 == "FLOAT":
                return if sql_is_numeric(v) == 1: sql_fmt_x10k(sql_parse_x10k(v)) else: "0"
            return v
        if it.fn_name == "TOKEN_COUNT":
            return to_text(sql_token_count(v))
        if it.fn_name == "JSON_EXTRACT":
            return sql_json_extract(v, it.fn_arg2)
        if it.fn_name == "COSINE_SIM" or it.fn_name == "DOT" or it.fn_name == "L2_DIST":
            ci2 := sql_find_col(cols, it.fn_arg2)
            v2 := if ci2 >= 0 and ci2 < list_size(row): row[(ci2)] else: it.fn_arg2
            if it.fn_name == "COSINE_SIM": return sql_cosine_sim(v, v2)
            if it.fn_name == "DOT": return sql_dot_prod(v, v2)
            return sql_l2_dist(v, v2)
        if it.fn_name == "ROUND":
            if sql_is_numeric(v) == 0: return v
            vx := sql_parse_x10k(v)
            mut dec := 0
            if it.fn_arg2 != "" and sql_is_numeric(it.fn_arg2) == 1:
                dec = sql_parse_x10k(it.fn_arg2) / 10000
            if dec <= 0:
                half := if vx >= 0: 5000 else: -5000
                return to_text((vx + half) / 10000)
            if dec == 1:
                half := if vx >= 0: 500 else: -500
                return sql_fmt_x10k(((vx + half) / 1000) * 1000)
            if dec == 2:
                half := if vx >= 0: 50 else: -50
                return sql_fmt_x10k(((vx + half) / 100) * 100)
            return sql_fmt_x10k(vx)
    if it.arith_op != "":
        ci1 := sql_find_col(cols, it.expr)
        mut lval := it.expr
        // Extract lhs token before arith_op
        oplen := len(it.expr) - len(it.rhs) - 1
        lhs_name := if oplen > 0: substring(it.expr, 0, oplen) else: it.expr
        lci := sql_find_col(cols, lhs_name)
        lval = if lci >= 0 and lci < list_size(row): row[(lci)] else: lhs_name
        rci := sql_find_col(cols, it.rhs)
        rval := if rci >= 0 and rci < list_size(row): row[(rci)] else: it.rhs
        if sql_is_numeric(lval) == 1 and sql_is_numeric(rval) == 1:
            ax := sql_parse_x10k(lval)
            bx := sql_parse_x10k(rval)
            if it.arith_op == "+": return sql_fmt_x10k(ax + bx)
            if it.arith_op == "-": return sql_fmt_x10k(ax - bx)
            if it.arith_op == "*": return sql_fmt_x10k((ax * bx) / 10000)
            if it.arith_op == "/":
                if bx == 0: return ""
                return sql_fmt_x10k((ax * 10000) / bx)
        if it.arith_op == "+":
            return lval + rval
        return ""
    ci := sql_find_col(cols, it.expr)
    if ci >= 0 and ci < list_size(row):
        return row[(ci)]
    return ""

extern fn remove(path: ptr) -> int

fn sql_norm_db_path(name: string) -> string:
    if sql_ends_with_ci(name, ".cdb") == 1:
        return name
    return name + ".cdb"

fn sql_col_excluded(cname: string, excl: vector[string]) -> int:
    low := sql_str_lower(cname)
    mut i := 0
    while i < list_size(excl):
        if sql_str_lower(excl[(i)]) == low:
            return 1
        i = i + 1
    return 0

fn sql_compute_window_col(it: SelectItem, cols: vector[string], rows: vector[vector[string]]) -> vector[string]:
    nr := list_size(rows)
    res := vector[string]()
    mut i := 0
    while i < nr:
        list_push(res, "")
        i = i + 1
    if nr == 0:
        return res
    p_idx := if it.win_part != "": sql_find_col(cols, it.win_part) else: -1
    o_idx := if it.win_ord != "": sql_find_col(cols, it.win_ord) else: -1
    a_idx := if it.arg != "" and it.arg != "*": sql_find_col(cols, it.arg) else: -1

    // Group row indices by partition key
    pkeys := vector[string]()
    pbuckets := vector[vector[int]]()
    i = 0
    while i < nr:
        pk := if p_idx >= 0 and p_idx < list_size(rows[(i)]): rows[(i)][(p_idx)] else: "__ALL__"
        mut found := -1
        mut k := 0
        while k < list_size(pkeys):
            if pkeys[(k)] == pk:
                found = k
                break
            k = k + 1
        if found < 0:
            list_push(pkeys, pk)
            b := vector[int]()
            list_push(b, i)
            list_push(pbuckets, b)
        else:
            list_push(pbuckets[(found)], i)
        i = i + 1

    mut bi := 0
    while bi < list_size(pbuckets):
        b := pbuckets[(bi)]
        nb := list_size(b)
        // Sort bucket indices if ORDER BY inside OVER()
        if o_idx >= 0:
            mut x := 0
            while x < nb:
                mut y := x + 1
                while y < nb:
                    cmp := sql_cmp_values(rows[(b[(x)])][(o_idx)], rows[(b[(y)])][(o_idx)])
                    if (it.win_desc == 0 and cmp > 0) or (it.win_desc == 1 and cmp < 0):
                        tmp := b[(x)]
                        b[(x)] = b[(y)]
                        b[(y)] = tmp
                    y = y + 1
                x = x + 1
        mut run_sum := 0
        mut rank_val := 1
        mut j := 0
        while j < nb:
            ridx := b[(j)]
            if it.win_fn == "ROW_NUMBER":
                res[(ridx)] = to_text(j + 1)
            elif it.win_fn == "RANK":
                if j > 0 and o_idx >= 0 and sql_cmp_values(rows[(b[(j - 1)])][(o_idx)], rows[(ridx)][(o_idx)]) != 0:
                    rank_val = j + 1
                res[(ridx)] = to_text(rank_val)
            elif it.win_fn == "SUM":
                if a_idx >= 0 and sql_is_numeric(rows[(ridx)][(a_idx)]) == 1:
                    run_sum = run_sum + sql_parse_x10k(rows[(ridx)][(a_idx)])
                res[(ridx)] = sql_fmt_x10k(run_sum)
            elif it.win_fn == "COUNT":
                res[(ridx)] = to_text(j + 1)
            j = j + 1
        bi = bi + 1
    return res

fn sql_load_with_ctes(src_name: string, db_path: string, db_pass: string, cte_names: vector[string], cte_tables: vector[TableData], &err: string) -> TableData:
    low := sql_str_lower(src_name)
    mut i := 0
    while i < list_size(cte_names):
        if sql_str_lower(cte_names[(i)]) == low:
            return cte_tables[(i)]
        i = i + 1
    return sql_load_source_sec(src_name, db_path, db_pass, err)

fn sql_execute_with_ctes(q: SqlQuery, db_path: string, db_pass: string, cte_names: vector[string], cte_tables: vector[TableData]) -> ExecResult:
    if q.ok == 0:
        return ExecResult(ok=0, error=q.error, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))

    if q.stmt == "WITH":
        c_names := vector[string]()
        c_tables := vector[TableData]()
        mut i := 0
        while i < list_size(cte_names):
            list_push(c_names, cte_names[(i)])
            list_push(c_tables, cte_tables[(i)])
            i = i + 1
        i = 0
        while i < list_size(q.cte_names):
            cq := sql_parse(q.cte_sqls[(i)])
            cres := sql_execute_with_ctes(cq, db_path, db_pass, c_names, c_tables)
            if cres.ok == 0:
                return cres
            list_push(c_names, q.cte_names[(i)])
            list_push(c_tables, cres.table)
            i = i + 1
        mq := sql_parse(q.union_sql)
        return sql_execute_with_ctes(mq, db_path, db_pass, c_names, c_tables)

    if q.stmt == "BEGIN_TX":
        if db_path == "" or file_exists(db_path) == 0:
            return ExecResult(ok=0, error="BEGIN requires an active existing database", table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        bak := db_path + ".txbak"
        file_write(bak, file_read(db_path))
        return ExecResult(ok=1, message="Transaction started", table=TableData(cols=vector[string](), rows=vector[vector[string]]()))

    if q.stmt == "COMMIT_TX":
        if db_path != "":
            bak := db_path + ".txbak"
            if file_exists(bak) == 1:
                remove(str_cstr(bak))
        return ExecResult(ok=1, message="Committed", table=TableData(cols=vector[string](), rows=vector[vector[string]]()))

    if q.stmt == "ROLLBACK_TX":
        if db_path == "":
            return ExecResult(ok=0, error="ROLLBACK requires an active database", table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        bak := db_path + ".txbak"
        if file_exists(bak) == 0:
            return ExecResult(ok=0, error="No active transaction to roll back", table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        file_write(db_path, file_read(bak))
        remove(str_cstr(bak))
        return ExecResult(ok=1, message="Rolled back", table=TableData(cols=vector[string](), rows=vector[vector[string]]()))

    if q.stmt == "ENCRYPT_DB":
        if db_path == "" or file_exists(db_path) == 0:
            return ExecResult(ok=0, error="No active database to encrypt (use --db or USE <db>)", table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        names := vector[string]()
        tables := vector[TableData]()
        mut err := ""
        sql_cdb_load_all_sec(db_path, db_pass, names, tables, err)
        if err != "":
            return ExecResult(ok=0, error=err, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        sql_cdb_save_all_sec(db_path, q.table_name, names, tables)
        return ExecResult(ok=1, message="Encrypted database " + db_path + " (ChaCha20-Poly1305 AEAD)", table=TableData(cols=vector[string](), rows=vector[vector[string]]()))

    if q.stmt == "UNLOCK_DB":
        if db_path == "" or file_exists(db_path) == 0:
            return ExecResult(ok=0, error="No active database to unlock (use --db or USE <db>)", table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        names := vector[string]()
        tables := vector[TableData]()
        mut err := ""
        sql_cdb_load_all_sec(db_path, q.table_name, names, tables, err)
        if err != "":
            return ExecResult(ok=0, error=err, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        return ExecResult(ok=1, message="Unlocked database " + db_path, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))

    if q.stmt == "DECRYPT_DB":
        if db_path == "" or file_exists(db_path) == 0:
            return ExecResult(ok=0, error="No active database to decrypt", table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        names := vector[string]()
        tables := vector[TableData]()
        mut err := ""
        sql_cdb_load_all_sec(db_path, q.table_name, names, tables, err)
        if err != "":
            return ExecResult(ok=0, error=err, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        sql_cdb_save_all_sec(db_path, "", names, tables)
        return ExecResult(ok=1, message="Decrypted database " + db_path + " to plaintext .cdb", table=TableData(cols=vector[string](), rows=vector[vector[string]]()))

    if q.stmt == "SHOW_DBS":
        entries := fs_list_dir(".")
        drows := vector[vector[string]]()
        mut i := 0
        while i < list_size(entries):
            nm := entries[(i)]
            if sql_ends_with_ci(nm, ".cdb") == 1:
                if sql_cdb_is_encrypted(nm) == 1:
                    list_push(drows, [nm, "LOCKED (AEAD)"])
                else:
                    names := vector[string]()
                    tables := vector[TableData]()
                    sql_cdb_load_all(nm, names, tables)
                    list_push(drows, [nm, to_text(list_size(names))])
            i = i + 1
        return ExecResult(ok=1, table=TableData(cols=["database", "tables"], rows=drows))

    if q.stmt == "CREATE_DB":
        p := sql_norm_db_path(q.table_name)
        if file_exists(p) == 1:
            if q.if_exists == 1:
                return ExecResult(ok=1, message="Database already exists: " + p, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
            return ExecResult(ok=0, error="Database already exists: " + p, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        sql_cdb_save_all_sec(p, db_pass, vector[string](), vector[TableData]())
        return ExecResult(ok=1, message="Created & selected database " + p, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))

    if q.stmt == "USE_DB":
        p := sql_norm_db_path(q.table_name)
        if file_exists(p) == 0:
            return ExecResult(ok=0, error="Database not found: " + p, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        return ExecResult(ok=1, message="Switched to database " + p, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))

    if q.stmt == "DROP_DB":
        p := sql_norm_db_path(q.table_name)
        if file_exists(p) == 0:
            if q.if_exists == 1:
                return ExecResult(ok=1, message="Database did not exist: " + p, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
            return ExecResult(ok=0, error="Database not found: " + p, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        remove(str_cstr(p))
        return ExecResult(ok=1, message="Dropped database " + p, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))

    if q.stmt == "SHOW":
        if db_path == "" or file_exists(db_path) == 0:
            return ExecResult(ok=1, table=TableData(cols=["table_name", "rows"], rows=vector[vector[string]]()))
        names := vector[string]()
        tables := vector[TableData]()
        mut err := ""
        sql_cdb_load_all_sec(db_path, db_pass, names, tables, err)
        if err != "":
            return ExecResult(ok=0, error=err, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        out_rows := vector[vector[string]]()
        mut i := 0
        while i < list_size(names):
            list_push(out_rows, [names[(i)], to_text(list_size(tables[(i)].rows))])
            i = i + 1
        return ExecResult(ok=1, table=TableData(cols=["table_name", "rows"], rows=out_rows))

    if q.stmt == "SUMMARIZE":
        mut err := ""
        tbl := sql_load_with_ctes(q.from_src, db_path, db_pass, cte_names, cte_tables, err)
        if err != "":
            return ExecResult(ok=0, error=err, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        srows := vector[vector[string]]()
        nrows := list_size(tbl.rows)
        mut c := 0
        while c < list_size(tbl.cols):
            mut cnt := 0
            mut nulls := 0
            mut all_int := 1
            mut all_num := 1
            mut sum_x := 0
            mut num_cnt := 0
            mut min_v := ""
            mut max_v := ""
            mut r := 0
            while r < nrows:
                v := if c < list_size(tbl.rows[(r)]): tbl.rows[(r)][(c)] else: ""
                if v == "":
                    nulls = nulls + 1
                else:
                    cnt = cnt + 1
                    if min_v == "" or sql_cmp_values(v, min_v) < 0: min_v = v
                    if max_v == "" or sql_cmp_values(v, max_v) > 0: max_v = v
                    if sql_is_numeric(v) == 1:
                        sum_x = sum_x + sql_parse_x10k(v)
                        num_cnt = num_cnt + 1
                        if str_contains(v, ".") == 1: all_int = 0
                    else:
                        all_int = 0
                        all_num = 0
                r = r + 1
            mut typ := "TEXT"
            if cnt > 0 and all_int == 1: typ = "INT"
            elif cnt > 0 and all_num == 1: typ = "REAL"
            avg_s := if num_cnt > 0: sql_fmt_x10k(sum_x / num_cnt) else: ""
            list_push(srows, [tbl.cols[(c)], typ, min_v, max_v, avg_s, to_text(cnt), to_text(nulls)])
            c = c + 1
        return ExecResult(ok=1, table=TableData(cols=["column_name", "column_type", "min", "max", "avg", "count", "null_count"], rows=srows))

    if q.stmt == "DESCRIBE":
        mut err := ""
        tbl := sql_load_with_ctes(q.from_src, db_path, db_pass, cte_names, cte_tables, err)
        if err != "":
            return ExecResult(ok=0, error=err, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        drows := vector[vector[string]]()
        nrows := list_size(tbl.rows)
        mut c := 0
        while c < list_size(tbl.cols):
            mut non_null := 0
            mut all_int := 1
            mut all_num := 1
            mut sample := ""
            mut r := 0
            while r < nrows:
                v := if c < list_size(tbl.rows[(r)]): tbl.rows[(r)][(c)] else: ""
                if v != "":
                    non_null = non_null + 1
                    if sample == "": sample = v
                    if sql_is_numeric(v) == 0:
                        all_int = 0
                        all_num = 0
                    elif str_contains(v, ".") == 1:
                        all_int = 0
                r = r + 1
            mut typ := "TEXT"
            if non_null > 0 and all_int == 1: typ = "INT"
            elif non_null > 0 and all_num == 1: typ = "REAL"
            list_push(drows, [tbl.cols[(c)], typ, to_text(non_null), to_text(nrows), sample])
            c = c + 1
        return ExecResult(ok=1, table=TableData(cols=["column", "type", "non_null", "total_rows", "sample"], rows=drows))

    if q.stmt == "EXPLAIN":
        sub_q := sql_parse(q.union_sql)
        if sub_q.ok == 0:
            return ExecResult(ok=0, error=sub_q.error, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        erows := vector[vector[string]]()
        list_push(erows, ["statement", sub_q.stmt])
        list_push(erows, ["source", sub_q.from_src])
        if sub_q.join_src != "":
            list_push(erows, ["join", sub_q.join_type + " JOIN " + sub_q.join_src + " ON " + sub_q.join_left_col + "=" + sub_q.join_right_col])
        list_push(erows, ["where_predicates", to_text(list_size(sub_q.where_conds))])
        list_push(erows, ["group_by_cols", to_text(list_size(sub_q.group_cols))])
        list_push(erows, ["order_by_cols", to_text(list_size(sub_q.order_cols))])
        if sub_q.limit_n >= 0:
            list_push(erows, ["limit", to_text(sub_q.limit_n)])
        return ExecResult(ok=1, table=TableData(cols=["step", "detail"], rows=erows))

    if q.stmt == "ALTER_ADD":
        if db_path == "":
            return ExecResult(ok=0, error="ALTER TABLE requires --db <file.cdb>", table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        names := vector[string]()
        tables := vector[TableData]()
        mut err := ""
        sql_cdb_load_all_sec(db_path, db_pass, names, tables, err)
        if err != "": return ExecResult(ok=0, error=err, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        target := sql_str_lower(q.table_name)
        mut tidx := -1
        mut i := 0
        while i < list_size(names):
            if sql_str_lower(names[(i)]) == target:
                tidx = i
                break
            i = i + 1
        if tidx < 0:
            return ExecResult(ok=0, error="Table not found: " + q.table_name, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        new_col := q.col_defs[(0)]
        list_push(tables[(tidx)].cols, new_col)
        mut ri := 0
        while ri < list_size(tables[(tidx)].rows):
            list_push(tables[(tidx)].rows[(ri)], "")
            ri = ri + 1
        sql_cdb_save_all_sec(db_path, db_pass, names, tables)
        return ExecResult(ok=1, message="Added column " + new_col + " to " + q.table_name, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))

    if q.stmt == "CTAS":
        if db_path == "":
            return ExecResult(ok=0, error="CREATE TABLE ... AS SELECT requires --db <file.cdb>", table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        sub_q := sql_parse(q.union_sql)
        sub_res := sql_execute_sec(sub_q, db_path, db_pass)
        if sub_res.ok == 0:
            return sub_res
        names := vector[string]()
        tables := vector[TableData]()
        mut err := ""
        sql_cdb_load_all_sec(db_path, db_pass, names, tables, err)
        if err != "": return ExecResult(ok=0, error=err, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        target := sql_str_lower(q.table_name)
        mut tidx := -1
        mut i := 0
        while i < list_size(names):
            if sql_str_lower(names[(i)]) == target:
                tidx = i
                break
            i = i + 1
        if tidx >= 0:
            tables[(tidx)] = sub_res.table
        else:
            list_push(names, q.table_name)
            list_push(tables, sub_res.table)
        sql_cdb_save_all_sec(db_path, db_pass, names, tables)
        cnt := list_size(sub_res.table.rows)
        return ExecResult(ok=1, affected=cnt, message="Created table " + q.table_name + " (" + to_text(cnt) + " rows)", table=TableData(cols=vector[string](), rows=vector[vector[string]]()))

    if q.stmt == "DROP":
        if db_path == "":
            return ExecResult(ok=0, error="DROP TABLE requires --db <file.cdb>", table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        names := vector[string]()
        tables := vector[TableData]()
        mut err := ""
        sql_cdb_load_all_sec(db_path, db_pass, names, tables, err)
        if err != "": return ExecResult(ok=0, error=err, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        target := sql_str_lower(q.table_name)
        new_names := vector[string]()
        new_tables := vector[TableData]()
        mut dropped := 0
        mut i := 0
        while i < list_size(names):
            if sql_str_lower(names[(i)]) == target:
                dropped = 1
            else:
                list_push(new_names, names[(i)])
                list_push(new_tables, tables[(i)])
            i = i + 1
        if dropped == 0:
            if q.if_exists == 1:
                return ExecResult(ok=1, message="Table did not exist: " + q.table_name, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
            return ExecResult(ok=0, error="Table not found: " + q.table_name, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        sql_cdb_save_all_sec(db_path, db_pass, new_names, new_tables)
        return ExecResult(ok=1, message="Dropped table " + q.table_name, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))

    if q.stmt == "CREATE" or q.stmt == "INSERT" or q.stmt == "INSERT_SELECT" or q.stmt == "UPDATE" or q.stmt == "DELETE":
        if db_path == "":
            return ExecResult(ok=0, error="DDL/DML requires --db <file.cdb>", table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        names := vector[string]()
        tables := vector[TableData]()
        mut err := ""
        sql_cdb_load_all_sec(db_path, db_pass, names, tables, err)
        if err != "": return ExecResult(ok=0, error=err, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        target := sql_str_lower(q.table_name)
        mut tidx := -1
        mut i := 0
        while i < list_size(names):
            if sql_str_lower(names[(i)]) == target:
                tidx = i
                break
            i = i + 1

        if q.stmt == "CREATE":
            if tidx >= 0:
                return ExecResult(ok=0, error="Table already exists: " + q.table_name, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
            list_push(names, q.table_name)
            list_push(tables, TableData(cols=q.col_defs, rows=vector[vector[string]](), pk_col=q.pk_col, auto_inc=q.auto_inc, next_ai=1))
            sql_cdb_save_all_sec(db_path, db_pass, names, tables)
            return ExecResult(ok=1, message="Created table " + q.table_name, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))

        if tidx < 0:
            return ExecResult(ok=0, error="Table not found: " + q.table_name, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))

        if q.stmt == "INSERT_SELECT":
            sub_q := sql_parse(q.union_sql)
            sub_res := sql_execute_sec(sub_q, db_path, db_pass)
            if sub_res.ok == 0:
                return sub_res
            tbl := tables[(tidx)]
            ncols := list_size(tbl.cols)
            mut ins_cnt := 0
            mut ri := 0
            while ri < list_size(sub_res.table.rows):
                srow := sub_res.table.rows[(ri)]
                row := vector[string]()
                mut c := 0
                while c < ncols:
                    list_push(row, "")
                    c = c + 1
                if list_size(q.insert_cols) > 0:
                    mut k := 0
                    while k < list_size(q.insert_cols) and k < list_size(srow):
                        ci := sql_find_col(tbl.cols, q.insert_cols[(k)])
                        if ci >= 0: row[(ci)] = srow[(k)]
                        k = k + 1
                else:
                    mut k := 0
                    while k < ncols and k < list_size(srow):
                        row[(k)] = srow[(k)]
                        k = k + 1
                if tbl.auto_inc == 1 and tbl.pk_col != "":
                    pk_i := sql_find_col(tbl.cols, tbl.pk_col)
                    if pk_i >= 0 and row[(pk_i)] == "":
                        row[(pk_i)] = to_text(tbl.next_ai)
                        tables[(tidx)].next_ai = tables[(tidx)].next_ai + 1
                list_push(tables[(tidx)].rows, row)
                ins_cnt = ins_cnt + 1
                ri = ri + 1
            sql_cdb_save_all_sec(db_path, db_pass, names, tables)
            return ExecResult(ok=1, affected=ins_cnt, message="Inserted " + to_text(ins_cnt) + " row(s)", table=TableData(cols=vector[string](), rows=vector[vector[string]]()))

        if q.stmt == "INSERT":
            tbl := tables[(tidx)]
            ncols := list_size(tbl.cols)
            row := vector[string]()
            mut c := 0
            while c < ncols:
                list_push(row, "")
                c = c + 1
            if list_size(q.insert_cols) > 0:
                mut k := 0
                while k < list_size(q.insert_cols) and k < list_size(q.insert_vals):
                    ci := sql_find_col(tbl.cols, q.insert_cols[(k)])
                    if ci >= 0: row[(ci)] = q.insert_vals[(k)]
                    k = k + 1
            else:
                mut k := 0
                while k < ncols and k < list_size(q.insert_vals):
                    row[(k)] = q.insert_vals[(k)]
                    k = k + 1
            // Enforce AUTO_INCREMENT and PRIMARY KEY uniqueness
            if tbl.pk_col != "":
                pk_i := sql_find_col(tbl.cols, tbl.pk_col)
                if pk_i >= 0:
                    if row[(pk_i)] == "" and tbl.auto_inc == 1:
                        row[(pk_i)] = to_text(tbl.next_ai)
                        tables[(tidx)].next_ai = tables[(tidx)].next_ai + 1
                    elif tbl.auto_inc == 1 and sql_is_numeric(row[(pk_i)]) == 1:
                        nv := sql_parse_x10k(row[(pk_i)]) / 10000
                        if nv >= tables[(tidx)].next_ai:
                            tables[(tidx)].next_ai = nv + 1
                    mut rchk := 0
                    while rchk < list_size(tbl.rows):
                        if tbl.rows[(rchk)][(pk_i)] == row[(pk_i)] and row[(pk_i)] != "":
                            return ExecResult(ok=0, error="Duplicate PRIMARY KEY value: " + row[(pk_i)], table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
                        rchk = rchk + 1
            list_push(tables[(tidx)].rows, row)
            sql_cdb_save_all_sec(db_path, db_pass, names, tables)
            return ExecResult(ok=1, affected=1, message="Inserted 1 row", table=TableData(cols=vector[string](), rows=vector[vector[string]]()))

        if q.stmt == "UPDATE":
            tbl := tables[(tidx)]
            mut upd := 0
            mut ri := 0
            while ri < list_size(tbl.rows):
                if sql_eval_where(tbl.cols, tbl.rows[(ri)], q.where_conds) == 1:
                    mut si := 0
                    while si < list_size(q.set_cols):
                        ci := sql_find_col(tbl.cols, q.set_cols[(si)])
                        if ci >= 0:
                            tbl.rows[(ri)][(ci)] = q.set_vals[(si)]
                        si = si + 1
                    upd = upd + 1
                ri = ri + 1
            sql_cdb_save_all_sec(db_path, db_pass, names, tables)
            return ExecResult(ok=1, affected=upd, message="Updated " + to_text(upd) + " row(s)", table=TableData(cols=vector[string](), rows=vector[vector[string]]()))

        if q.stmt == "DELETE":
            tbl := tables[(tidx)]
            kept := vector[vector[string]]()
            mut del := 0
            mut ri := 0
            while ri < list_size(tbl.rows):
                if sql_eval_where(tbl.cols, tbl.rows[(ri)], q.where_conds) == 1:
                    del = del + 1
                else:
                    list_push(kept, tbl.rows[(ri)])
                ri = ri + 1
            tables[(tidx)].rows = kept
            sql_cdb_save_all_sec(db_path, db_pass, names, tables)
            return ExecResult(ok=1, affected=del, message="Deleted " + to_text(del) + " row(s)", table=TableData(cols=vector[string](), rows=vector[vector[string]]()))

    // SELECT
    mut err := ""
    mut src_tbl := sql_load_with_ctes(q.from_src, db_path, db_pass, cte_names, cte_tables, err)
    if err != "":
        return ExecResult(ok=0, error=err, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))

    // Prefix columns if from_alias or join is used
    if q.from_alias != "":
        mut ci := 0
        while ci < list_size(src_tbl.cols):
            src_tbl.cols[(ci)] = q.from_alias + "." + src_tbl.cols[(ci)]
            ci = ci + 1

    if q.join_src != "":
        mut jtbl := sql_load_with_ctes(q.join_src, db_path, db_pass, cte_names, cte_tables, err)
        if err != "":
            return ExecResult(ok=0, error=err, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        if q.join_alias != "":
            mut jci := 0
            while jci < list_size(jtbl.cols):
                jtbl.cols[(jci)] = q.join_alias + "." + jtbl.cols[(jci)]
                jci = jci + 1
        lcol := sql_find_col(src_tbl.cols, q.join_left_col)
        rcol := sql_find_col(jtbl.cols, q.join_right_col)
        if lcol < 0 or rcol < 0:
            return ExecResult(ok=0, error="JOIN ON column not found", table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        joined_cols := vector[string]()
        mut c := 0
        while c < list_size(src_tbl.cols):
            list_push(joined_cols, src_tbl.cols[(c)])
            c = c + 1
        c = 0
        while c < list_size(jtbl.cols):
            list_push(joined_cols, jtbl.cols[(c)])
            c = c + 1
        joined_rows := vector[vector[string]]()
        mut li := 0
        while li < list_size(src_tbl.rows):
            lrow := src_tbl.rows[(li)]
            lval := lrow[(lcol)]
            mut matched := 0
            mut ri := 0
            while ri < list_size(jtbl.rows):
                rrow := jtbl.rows[(ri)]
                if sql_cmp_values(lval, rrow[(rcol)]) == 0:
                    combined := vector[string]()
                    c = 0
                    while c < list_size(lrow):
                        list_push(combined, lrow[(c)])
                        c = c + 1
                    c = 0
                    while c < list_size(rrow):
                        list_push(combined, rrow[(c)])
                        c = c + 1
                    list_push(joined_rows, combined)
                    matched = 1
                ri = ri + 1
            if matched == 0 and q.join_type == "LEFT":
                combined := vector[string]()
                c = 0
                while c < list_size(lrow):
                    list_push(combined, lrow[(c)])
                    c = c + 1
                c = 0
                while c < list_size(jtbl.cols):
                    list_push(combined, "")
                    c = c + 1
                list_push(joined_rows, combined)
            li = li + 1
        src_tbl = TableData(cols=joined_cols, rows=joined_rows)

    // Resolve IN / NOT IN (SELECT ...) subqueries before row filtering
    mut wi := 0
    while wi < list_size(q.where_conds):
        if q.where_conds[(wi)].subquery_sql != "":
            sq := sql_parse(q.where_conds[(wi)].subquery_sql)
            sres := sql_execute_sec(sq, db_path, db_pass)
            if sres.ok == 0:
                return sres
            mut sr := 0
            while sr < list_size(sres.table.rows):
                if list_size(sres.table.rows[(sr)]) > 0:
                    list_push(q.where_conds[(wi)].in_vals, sres.table.rows[(sr)][(0)])
                sr = sr + 1
        wi = wi + 1

    // Filter WHERE
    filtered := vector[vector[string]]()
    mut ri := 0
    while ri < list_size(src_tbl.rows):
        if sql_eval_where(src_tbl.cols, src_tbl.rows[(ri)], q.where_conds) == 1:
            list_push(filtered, src_tbl.rows[(ri)])
        ri = ri + 1

    // Check if aggregates or GROUP BY are present
    mut has_agg := if list_size(q.group_cols) > 0: 1 else: 0
    mut si := 0
    while si < list_size(q.select_items):
        if q.select_items[(si)].agg != "":
            has_agg = 1
        si = si + 1

    mut out_cols := vector[string]()
    mut out_rows := vector[vector[string]]()

    if has_agg == 1:
        // Group rows
        grp_keys := vector[string]()
        grp_rows := vector[vector[vector[string]]]()
        if list_size(q.group_cols) == 0:
            list_push(grp_keys, "__ALL__")
            list_push(grp_rows, filtered)
        else:
            g_idx := vector[int]()
            mut gi := 0
            while gi < list_size(q.group_cols):
                list_push(g_idx, sql_find_col(src_tbl.cols, q.group_cols[(gi)]))
                gi = gi + 1
            ri = 0
            while ri < list_size(filtered):
                row := filtered[(ri)]
                mut gk := ""
                gi = 0
                while gi < list_size(g_idx):
                    if gi > 0: gk = gk + "\x1f"
                    idx := g_idx[(gi)]
                    gk = gk + (if idx >= 0: row[(idx)] else: "")
                    gi = gi + 1
                mut found_g := -1
                mut k := 0
                while k < list_size(grp_keys):
                    if grp_keys[(k)] == gk:
                        found_g = k
                        break
                    k = k + 1
                if found_g < 0:
                    list_push(grp_keys, gk)
                    bucket := vector[vector[string]]()
                    list_push(bucket, row)
                    list_push(grp_rows, bucket)
                else:
                    list_push(grp_rows[(found_g)], row)
                ri = ri + 1

        si = 0
        while si < list_size(q.select_items):
            list_push(out_cols, q.select_items[(si)].alias)
            si = si + 1
        mut gk_i := 0
        having_cols := vector[string]()
        si = 0
        while si < list_size(q.select_items):
            list_push(having_cols, q.select_items[(si)].expr)
            si = si + 1
        while gk_i < list_size(grp_rows):
            bucket := grp_rows[(gk_i)]
            orow := vector[string]()
            si = 0
            while si < list_size(q.select_items):
                it := q.select_items[(si)]
                if it.agg != "":
                    list_push(orow, sql_compute_agg(it.agg, it.arg, src_tbl.cols, bucket))
                else:
                    ci := sql_find_col(src_tbl.cols, it.expr)
                    list_push(orow, if ci >= 0 and list_size(bucket) > 0: bucket[(0)][(ci)] else: "")
                si = si + 1
            mut pass_h := 1
            if list_size(q.having_conds) > 0:
                pass_h = if sql_eval_where(out_cols, orow, q.having_conds) == 1 or sql_eval_where(having_cols, orow, q.having_conds) == 1: 1 else: 0
            if pass_h == 1:
                list_push(out_rows, orow)
            gk_i = gk_i + 1
    else:
        // Projection (expand '*', EXCLUDE, evaluate window functions, scalar functions & arithmetic)
        win_cols := vector[vector[string]]()
        si = 0
        while si < list_size(q.select_items):
            it := q.select_items[(si)]
            if it.win_fn != "":
                list_push(win_cols, sql_compute_window_col(it, src_tbl.cols, filtered))
            else:
                list_push(win_cols, vector[string]())
            if it.expr == "*":
                mut ci := 0
                while ci < list_size(src_tbl.cols):
                    if sql_col_excluded(src_tbl.cols[(ci)], q.exclude_cols) == 0:
                        list_push(out_cols, src_tbl.cols[(ci)])
                    ci = ci + 1
            else:
                if it.fn_name == "" and it.arith_op == "" and it.is_case == 0 and it.win_fn == "":
                    ci := sql_find_col(src_tbl.cols, it.expr)
                    if ci < 0:
                        return ExecResult(ok=0, error="Unknown column: " + it.expr, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
                list_push(out_cols, it.alias)
            si = si + 1

        seen_keys := vector[string]()
        ri = 0
        while ri < list_size(filtered):
            src_r := filtered[(ri)]
            orow := vector[string]()
            si = 0
            while si < list_size(q.select_items):
                it := q.select_items[(si)]
                if it.expr == "*":
                    mut ci := 0
                    while ci < list_size(src_tbl.cols):
                        if sql_col_excluded(src_tbl.cols[(ci)], q.exclude_cols) == 0:
                            list_push(orow, if ci < list_size(src_r): src_r[(ci)] else: "")
                        ci = ci + 1
                elif it.win_fn != "":
                    list_push(orow, win_cols[(si)][(ri)])
                else:
                    list_push(orow, sql_eval_item(it, src_tbl.cols, src_r))
                si = si + 1
            if q.distinct == 1:
                rk := sql_row_key(orow)
                mut dup := 0
                mut dk := 0
                while dk < list_size(seen_keys):
                    if seen_keys[(dk)] == rk:
                        dup = 1
                        break
                    dk = dk + 1
                if dup == 0:
                    list_push(seen_keys, rk)
                    list_push(out_rows, orow)
            else:
                list_push(out_rows, orow)
            ri = ri + 1

    // UNION / UNION ALL
    if q.union_mode != "" and q.union_sql != "":
        uq := sql_parse(q.union_sql)
        ures := sql_execute_sec(uq, db_path, db_pass)
        if ures.ok == 0:
            return ures
        mut ui := 0
        while ui < list_size(ures.table.rows):
            urow := ures.table.rows[(ui)]
            if q.union_mode == "DISTINCT":
                uk := sql_row_key(urow)
                mut dup := 0
                mut ok_i := 0
                while ok_i < list_size(out_rows):
                    if sql_row_key(out_rows[(ok_i)]) == uk:
                        dup = 1
                        break
                    ok_i = ok_i + 1
                if dup == 0:
                    list_push(out_rows, urow)
            else:
                list_push(out_rows, urow)
            ui = ui + 1

    // Multi-column ORDER BY (supports column names or 1-based column indices)
    n_ord := list_size(q.order_cols)
    if n_ord > 0:
        ord_idxs := vector[int]()
        mut oi := 0
        while oi < n_ord:
            oc := q.order_cols[(oi)]
            mut o_idx := sql_find_col(out_cols, oc)
            if o_idx < 0 and sql_is_numeric(oc) == 1:
                p1 := sql_parse_x10k(oc) / 10000 - 1
                if p1 >= 0 and p1 < list_size(out_cols):
                    o_idx = p1
            list_push(ord_idxs, o_idx)
            oi = oi + 1
        nrows := list_size(out_rows)
        mut a := 0
        while a < nrows:
            mut b := a + 1
            while b < nrows:
                mut swap := 0
                oi = 0
                while oi < n_ord:
                    idx := ord_idxs[(oi)]
                    if idx >= 0:
                        cmp := sql_cmp_values(out_rows[(a)][(idx)], out_rows[(b)][(idx)])
                        if cmp != 0:
                            desc := q.order_descs[(oi)]
                            if (desc == 0 and cmp > 0) or (desc == 1 and cmp < 0):
                                swap = 1
                            break
                    oi = oi + 1
                if swap == 1:
                    tmp := out_rows[(a)]
                    out_rows[(a)] = out_rows[(b)]
                    out_rows[(b)] = tmp
                b = b + 1
            a = a + 1

    // OFFSET + LIMIT
    if q.offset_n > 0 or q.limit_n >= 0:
        sliced := vector[vector[string]]()
        mut start := q.offset_n
        if start < 0: start = 0
        mut end := list_size(out_rows)
        if q.limit_n >= 0 and start + q.limit_n < end:
            end = start + q.limit_n
        mut k := start
        while k < end:
            list_push(sliced, out_rows[(k)])
            k = k + 1
        n_res := list_size(sliced)
        return ExecResult(ok=1, table=TableData(cols=out_cols, rows=sliced), affected=n_res)

    n_all := list_size(out_rows)
    return ExecResult(ok=1, table=TableData(cols=out_cols, rows=out_rows), affected=n_all)

fn sql_execute_sec(q: SqlQuery, db_path: string, db_pass: string) -> ExecResult:
    return sql_execute_with_ctes(q, db_path, db_pass, vector[string](), vector[TableData]())

fn sql_execute(q: SqlQuery, db_path: string) -> ExecResult:
    return sql_execute_sec(q, db_path, "")
