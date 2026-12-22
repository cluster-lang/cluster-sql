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
    if cond.op == "IN":
        mut k := 0
        while k < list_size(cond.in_vals):
            if sql_cmp_values(val, cond.in_vals[(k)]) == 0:
                return 1
            k = k + 1
        return 0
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

fn sql_execute(q: SqlQuery, db_path: string) -> ExecResult:
    if q.ok == 0:
        return ExecResult(ok=0, error=q.error, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))

    if q.stmt == "SHOW":
        if db_path == "" or file_exists(db_path) == 0:
            return ExecResult(ok=1, table=TableData(cols=["table_name", "rows"], rows=vector[vector[string]]()))
        names := vector[string]()
        tables := vector[TableData]()
        sql_cdb_load_all(db_path, names, tables)
        out_rows := vector[vector[string]]()
        mut i := 0
        while i < list_size(names):
            list_push(out_rows, [names[(i)], to_text(list_size(tables[(i)].rows))])
            i = i + 1
        return ExecResult(ok=1, table=TableData(cols=["table_name", "rows"], rows=out_rows))

    if q.stmt == "CREATE" or q.stmt == "INSERT" or q.stmt == "UPDATE" or q.stmt == "DELETE":
        if db_path == "":
            return ExecResult(ok=0, error="DDL/DML requires --db <file.cdb>", table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
        names := vector[string]()
        tables := vector[TableData]()
        sql_cdb_load_all(db_path, names, tables)
        target := sql_str_lower(q.table_name)
        mut tidx := -1
        mut i := 0
        while i < list_size(names):
            if sql_str_lower(names[(i)]) == target:
                tidx = i; break
            i = i + 1

        if q.stmt == "CREATE":
            if tidx >= 0:
                return ExecResult(ok=0, error="Table already exists: " + q.table_name, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
            list_push(names, q.table_name)
            list_push(tables, TableData(cols=q.col_defs, rows=vector[vector[string]]()))
            sql_cdb_save_all(db_path, names, tables)
            return ExecResult(ok=1, message="Created table " + q.table_name, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))

        if tidx < 0:
            return ExecResult(ok=0, error="Table not found: " + q.table_name, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))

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
            list_push(tables[(tidx)].rows, row)
            sql_cdb_save_all(db_path, names, tables)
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
            sql_cdb_save_all(db_path, names, tables)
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
            sql_cdb_save_all(db_path, names, tables)
            return ExecResult(ok=1, affected=del, message="Deleted " + to_text(del) + " row(s)", table=TableData(cols=vector[string](), rows=vector[vector[string]]()))

    // SELECT
    mut err := ""
    mut src_tbl := sql_load_source(q.from_src, db_path, err)
    if err != "":
        return ExecResult(ok=0, error=err, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))

    // Prefix columns if from_alias or join is used
    if q.from_alias != "":
        mut ci := 0
        while ci < list_size(src_tbl.cols):
            src_tbl.cols[(ci)] = q.from_alias + "." + src_tbl.cols[(ci)]
            ci = ci + 1

    if q.join_src != "":
        mut jtbl := sql_load_source(q.join_src, db_path, err)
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
            list_push(out_rows, orow)
            gk_i = gk_i + 1
    else:
        // Projection (expand '*')
        proj_idx := vector[int]()
        si = 0
        while si < list_size(q.select_items):
            it := q.select_items[(si)]
            if it.expr == "*":
                mut ci := 0
                while ci < list_size(src_tbl.cols):
                    list_push(out_cols, src_tbl.cols[(ci)])
                    list_push(proj_idx, ci)
                    ci = ci + 1
            else:
                ci := sql_find_col(src_tbl.cols, it.expr)
                if ci < 0:
                    return ExecResult(ok=0, error="Unknown column: " + it.expr, table=TableData(cols=vector[string](), rows=vector[vector[string]]()))
                list_push(out_cols, it.alias)
                list_push(proj_idx, ci)
            si = si + 1

        seen_keys := vector[string]()
        ri = 0
        while ri < list_size(filtered):
            src_r := filtered[(ri)]
            orow := vector[string]()
            mut pi := 0
            while pi < list_size(proj_idx):
                list_push(orow, src_r[(proj_idx[(pi)])])
                pi = pi + 1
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

    // ORDER BY (supports column name or 1-based column index)
    if q.order_col != "":
        mut o_idx := sql_find_col(out_cols, q.order_col)
        if o_idx < 0 and sql_is_numeric(q.order_col) == 1:
            p1 := sql_parse_x10k(q.order_col) / 10000 - 1
            if p1 >= 0 and p1 < list_size(out_cols):
                o_idx = p1
        if o_idx >= 0:
            nrows := list_size(out_rows)
            mut a := 0
            while a < nrows:
                mut b := a + 1
                while b < nrows:
                    cmp := sql_cmp_values(out_rows[(a)][(o_idx)], out_rows[(b)][(o_idx)])
                    if (q.order_desc == 0 and cmp > 0) or (q.order_desc == 1 and cmp < 0):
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
