// SQL Tokenizer & Parser for cluster-sql.

import std.strings
import std.strbuf
import src.sql_util

// Token kinds: 1=word/ident, 2=string, 3=number, 4=op/sym
model SqlTok:
    kind: int := 1
    text: string := ""

model SelectItem:
    expr: string := ""
    alias: string := ""
    agg: string := ""     // "", "COUNT", "COUNT_DISTINCT", "SUM", "AVG", "MIN", "MAX"
    arg: string := ""
    fn_name: string := "" // "", "UPPER", "LOWER", "LENGTH", "TRIM", "ROUND", "COALESCE", "IFNULL", "CONCAT", "SUBSTR", "REPLACE", "ABS", "NOW", "TODAY", "CAST", "COSINE_SIM", "DOT", "L2_DIST", "TOKEN_COUNT", "JSON_EXTRACT"
    fn_arg2: string := ""
    fn_arg3: string := ""
    arith_op: string := "" // "", "+", "-", "*", "/"
    rhs: string := ""
    // CASE WHEN col op val THEN then_v ELSE else_v END
    is_case: int := 0
    case_col: string := ""
    case_op: string := "="
    case_val: string := ""
    case_then: string := ""
    case_else: string := ""
    // Window functions: ROW_NUMBER, RANK, SUM OVER (PARTITION BY ... ORDER BY ...)
    win_fn: string := ""
    win_part: string := ""
    win_ord: string := ""
    win_desc: int := 0

model WhereCond:
    col: string := ""
    op: string := "="    // =, !=, <, <=, >, >=, LIKE, NOT LIKE, IN, NOT IN, BETWEEN, IS NULL, IS NOT NULL
    val: string := ""
    val2: string := ""
    in_vals: vector[string]
    subquery_sql: string := ""
    joiner: string := "AND"  // AND / OR linking from previous condition

model SqlQuery:
    stmt: string := "SELECT"   // SELECT, WITH, SUMMARIZE, CREATE, CTAS, DROP, CREATE_DB, DROP_DB, USE_DB, SHOW_DBS, ENCRYPT_DB, UNLOCK_DB, DECRYPT_DB, BEGIN_TX, COMMIT_TX, ROLLBACK_TX, INSERT_SELECT, ALTER_ADD, COPY, EXPLAIN, INSERT, UPDATE, DELETE, SHOW, DESCRIBE
    distinct: int := 0
    select_items: vector[SelectItem]
    exclude_cols: vector[string]
    cte_names: vector[string]
    cte_sqls: vector[string]
    from_src: string := ""
    from_alias: string := ""
    join_type: string := ""    // "", "INNER", "LEFT"
    join_src: string := ""
    join_alias: string := ""
    join_left_col: string := ""
    join_right_col: string := ""
    where_conds: vector[WhereCond]
    group_cols: vector[string]
    having_conds: vector[WhereCond]
    order_cols: vector[string]
    order_descs: vector[int]
    limit_n: int := -1
    offset_n: int := 0
    union_mode: string := ""   // "", "ALL", "DISTINCT"
    union_sql: string := ""
    // DDL/DML fields
    table_name: string := ""
    if_exists: int := 0
    pk_col: string := ""
    auto_inc: int := 0
    col_defs: vector[string]
    insert_cols: vector[string]
    insert_vals: vector[string]
    set_cols: vector[string]
    set_vals: vector[string]
    ok: int := 1
    error: string := ""

fn sql_split_statements(sql: string) -> vector[string]:
    out := vector[string]()
    n := len(sql)
    mut start := 0
    mut i := 0
    mut in_q := 0
    mut q_ch := 0
    while i < n:
        c := byte_at(sql, i)
        if in_q == 1:
            if c == 92 and i + 1 < n:
                i = i + 2
                continue
            if c == q_ch:
                in_q = 0
        else:
            if c == 39 or c == 34 or c == 96:
                in_q = 1
                q_ch = c
            elif c == 59:
                part := str_trim(substring(sql, start, i - start))
                if part != "":
                    list_push(out, part)
                start = i + 1
        i = i + 1
    tail := str_trim(substring(sql, start, n - start))
    if tail != "":
        list_push(out, tail)
    return out

fn sql_tokenize(sql: string) -> vector[SqlTok]:
    toks := vector[SqlTok]()
    n := len(sql)
    mut i := 0
    while i < n:
        c := byte_at(sql, i)
        if c <= 32:
            i = i + 1
            continue
        // Single-quoted or double-quoted string literal
        if c == 39 or c == 34:
            q := c
            i = i + 1
            sb := strbuf_new(32)
            while i < n:
                ch := byte_at(sql, i)
                if ch == q:
                    if i + 1 < n and byte_at(sql, i + 1) == q:
                        strbuf_push_char(sb, q)
                        i = i + 2
                        continue
                    i = i + 1
                    break
                if ch == 92 and i + 1 < n:
                    strbuf_push_char(sb, byte_at(sql, i + 1))
                    i = i + 2
                    continue
                strbuf_push_char(sb, ch)
                i = i + 1
            list_push(toks, SqlTok(kind=2, text=strbuf_finish(sb)))
            strbuf_free(sb)
            continue
        // Backtick quoted identifier/file path
        if c == 96:
            i = i + 1
            s0 := i
            while i < n and byte_at(sql, i) != 96:
                i = i + 1
            list_push(toks, SqlTok(kind=1, text=substring(sql, s0, i - s0)))
            if i < n: i = i + 1
            continue
        // Two-char operators: !=, <>, <=, >=
        if i + 1 < n:
            c2 := byte_at(sql, i + 1)
            if (c == 33 and c2 == 61) or (c == 60 and c2 == 62) or (c == 60 and c2 == 61) or (c == 62 and c2 == 61):
                list_push(toks, SqlTok(kind=4, text=substring(sql, i, 2)))
                i = i + 2
                continue
        // Single-char symbols: , ( ) = < > ; * + (and standalone - or /)
        if c == 44 or c == 40 or c == 41 or c == 61 or c == 60 or c == 62 or c == 59 or c == 42 or c == 43:
            list_push(toks, SqlTok(kind=4, text=substring(sql, i, 1)))
            i = i + 1
            continue
        if (c == 45 or c == 47) and (i == 0 or byte_at(sql, i - 1) <= 32) and (i + 1 >= n or byte_at(sql, i + 1) <= 32):
            list_push(toks, SqlTok(kind=4, text=substring(sql, i, 1)))
            i = i + 1
            continue
        // Numbers (including negative)
        if (c >= 48 and c <= 57) or (c == 45 and i + 1 < n and byte_at(sql, i + 1) >= 48 and byte_at(sql, i + 1) <= 57):
            s0 := i
            i = i + 1
            while i < n and ((byte_at(sql, i) >= 48 and byte_at(sql, i) <= 57) or byte_at(sql, i) == 46):
                i = i + 1
            list_push(toks, SqlTok(kind=3, text=substring(sql, s0, i - s0)))
            continue
        // Identifiers / file paths (allow letters, digits, _, ., /, -, :)
        s0 := i
        while i < n:
            ch := byte_at(sql, i)
            if ch <= 32 or ch == 44 or ch == 40 or ch == 41 or ch == 61 or ch == 60 or ch == 62 or ch == 59 or ch == 39 or ch == 34:
                break
            i = i + 1
        list_push(toks, SqlTok(kind=1, text=substring(sql, s0, i - s0)))
    return toks

fn sql_tok_kw(t: SqlTok, kw_upper: string) -> int:
    if t.kind == 1 and sql_str_upper(t.text) == kw_upper:
        return 1
    return 0

fn sql_is_clause_kw(t: SqlTok) -> int:
    if t.kind != 1:
        return 0
    u := sql_str_upper(t.text)
    if u == "FROM" or u == "WHERE" or u == "GROUP" or u == "HAVING" or u == "ORDER" or u == "LIMIT" or u == "OFFSET" or u == "INNER" or u == "LEFT" or u == "JOIN" or u == "ON" or u == "SET" or u == "VALUES" or u == "UNION":
        return 1
    return 0

fn sql_parse_cond_list(toks: vector[SqlTok], &pos: int, &conds: vector[WhereCond], &err: string):
    nt := list_size(toks)
    mut cur_joiner := "AND"
    while pos < nt:
        if toks[(pos)].text == ";" or sql_is_clause_kw(toks[(pos)]) == 1:
            break
        if sql_tok_kw(toks[(pos)], "AND") == 1:
            cur_joiner = "AND"
            pos = pos + 1
            continue
        if sql_tok_kw(toks[(pos)], "OR") == 1:
            cur_joiner = "OR"
            pos = pos + 1
            continue
        mut col := toks[(pos)].text
        pos = pos + 1
        if pos + 2 < nt and toks[(pos)].text == "(":
            col = col + "(" + toks[(pos + 1)].text + ")"
            pos = pos + 2
            if pos < nt and toks[(pos)].text == ")":
                pos = pos + 1
        if pos >= nt:
            err = "Incomplete condition for: " + col
            return
        mut cond := WhereCond(col=col, in_vals=vector[string](), joiner=cur_joiner)
        if sql_tok_kw(toks[(pos)], "IS") == 1:
            pos = pos + 1
            if pos < nt and sql_tok_kw(toks[(pos)], "NOT") == 1:
                pos = pos + 1
                if pos < nt and sql_tok_kw(toks[(pos)], "NULL") == 1:
                    pos = pos + 1
                cond.op = "IS NOT NULL"
            else:
                if pos < nt and sql_tok_kw(toks[(pos)], "NULL") == 1:
                    pos = pos + 1
                cond.op = "IS NULL"
        elif sql_tok_kw(toks[(pos)], "BETWEEN") == 1:
            pos = pos + 1
            if pos >= nt:
                err = "Missing lower bound after BETWEEN"
                return
            cond.val = toks[(pos)].text
            pos = pos + 1
            if pos < nt and sql_tok_kw(toks[(pos)], "AND") == 1:
                pos = pos + 1
            if pos >= nt:
                err = "Missing upper bound after BETWEEN ... AND"
                return
            cond.val2 = toks[(pos)].text
            cond.op = "BETWEEN"
            pos = pos + 1
        elif sql_tok_kw(toks[(pos)], "NOT") == 1 and pos + 1 < nt and sql_tok_kw(toks[(pos + 1)], "LIKE") == 1:
            pos = pos + 2
            if pos >= nt:
                err = "Missing pattern after NOT LIKE"
                return
            cond.op = "NOT LIKE"
            cond.val = toks[(pos)].text
            pos = pos + 1
        elif sql_tok_kw(toks[(pos)], "NOT") == 1 and pos + 1 < nt and sql_tok_kw(toks[(pos + 1)], "IN") == 1:
            pos = pos + 2
            if pos < nt and toks[(pos)].text == "(":
                pos = pos + 1
                if pos < nt and sql_tok_kw(toks[(pos)], "SELECT") == 1:
                    mut sub := ""
                    mut depth := 1
                    while pos < nt and depth > 0:
                        if toks[(pos)].text == "(": depth = depth + 1
                        elif toks[(pos)].text == ")":
                            depth = depth - 1
                            if depth == 0:
                                pos = pos + 1
                                break
                        if sub != "": sub = sub + " "
                        if toks[(pos)].kind == 2: sub = sub + "'" + toks[(pos)].text + "'"
                        else: sub = sub + toks[(pos)].text
                        pos = pos + 1
                    cond.subquery_sql = sub
                else:
                    while pos < nt and toks[(pos)].text != ")":
                        if toks[(pos)].text != ",":
                            list_push(cond.in_vals, toks[(pos)].text)
                        pos = pos + 1
                    if pos < nt and toks[(pos)].text == ")":
                        pos = pos + 1
            cond.op = "NOT IN"
        elif sql_tok_kw(toks[(pos)], "LIKE") == 1:
            pos = pos + 1
            if pos >= nt:
                err = "Missing pattern after LIKE"
                return
            cond.op = "LIKE"
            cond.val = toks[(pos)].text
            pos = pos + 1
        elif sql_tok_kw(toks[(pos)], "IN") == 1:
            pos = pos + 1
            if pos < nt and toks[(pos)].text == "(":
                pos = pos + 1
                if pos < nt and sql_tok_kw(toks[(pos)], "SELECT") == 1:
                    mut sub := ""
                    mut depth := 1
                    while pos < nt and depth > 0:
                        if toks[(pos)].text == "(": depth = depth + 1
                        elif toks[(pos)].text == ")":
                            depth = depth - 1
                            if depth == 0:
                                pos = pos + 1
                                break
                        if sub != "": sub = sub + " "
                        if toks[(pos)].kind == 2: sub = sub + "'" + toks[(pos)].text + "'"
                        else: sub = sub + toks[(pos)].text
                        pos = pos + 1
                    cond.subquery_sql = sub
                else:
                    while pos < nt and toks[(pos)].text != ")":
                        if toks[(pos)].text != ",":
                            list_push(cond.in_vals, toks[(pos)].text)
                        pos = pos + 1
                    if pos < nt and toks[(pos)].text == ")":
                        pos = pos + 1
            cond.op = "IN"
        else:
            op := toks[(pos)].text
            pos = pos + 1
            if pos >= nt:
                err = "Missing value after operator " + op
                return
            cond.op = if op == "<>": "!=" else: op
            cond.val = toks[(pos)].text
            pos = pos + 1
        list_push(conds, cond)
        cur_joiner = "AND"

fn sql_parse_where_clause(toks: vector[SqlTok], &pos: int, &q: SqlQuery):
    mut err := ""
    sql_parse_cond_list(toks, pos, q.where_conds, err)
    if err != "":
        q.ok = 0
        q.error = err

fn sql_parse(sql: string) -> SqlQuery:
    mut q := SqlQuery(
        select_items=vector[SelectItem](),
        where_conds=vector[WhereCond](),
        group_cols=vector[string](),
        having_conds=vector[WhereCond](),
        order_cols=vector[string](),
        order_descs=vector[int](),
        exclude_cols=vector[string](),
        cte_names=vector[string](),
        cte_sqls=vector[string](),
        col_defs=vector[string](),
        insert_cols=vector[string](),
        insert_vals=vector[string](),
        set_cols=vector[string](),
        set_vals=vector[string]()
    )
    toks := sql_tokenize(sql)
    nt := list_size(toks)
    if nt == 0:
        q.ok = 0
        q.error = "Empty SQL query"
        return q

    mut pos := 0
    if sql_tok_kw(toks[(0)], "SHOW") == 1:
        if nt >= 2 and sql_tok_kw(toks[(1)], "DATABASES") == 1:
            q.stmt = "SHOW_DBS"
            return q
        q.stmt = "SHOW"
        return q

    if sql_tok_kw(toks[(0)], "BEGIN") == 1:
        q.stmt = "BEGIN_TX"
        return q
    if sql_tok_kw(toks[(0)], "COMMIT") == 1:
        q.stmt = "COMMIT_TX"
        return q
    if sql_tok_kw(toks[(0)], "ROLLBACK") == 1:
        q.stmt = "ROLLBACK_TX"
        return q

    if sql_tok_kw(toks[(0)], "USE") == 1:
        q.stmt = "USE_DB"
        if nt < 2:
            q.ok = 0
            q.error = "Expected database name after USE"
            return q
        q.table_name = toks[(1)].text
        return q

    if sql_tok_kw(toks[(0)], "ENCRYPT") == 1 or sql_tok_kw(toks[(0)], "UNLOCK") == 1 or sql_tok_kw(toks[(0)], "DECRYPT") == 1 or sql_tok_kw(toks[(0)], "AUTH") == 1:
        kw0 := sql_str_upper(toks[(0)].text)
        if kw0 == "ENCRYPT":
            q.stmt = "ENCRYPT_DB"
        elif kw0 == "DECRYPT":
            q.stmt = "DECRYPT_DB"
        else:
            q.stmt = "UNLOCK_DB"
        pos = 1
        if pos < nt and sql_tok_kw(toks[(pos)], "DATABASE") == 1: pos = pos + 1
        if pos >= nt:
            q.ok = 0
            q.error = "Expected password after " + kw0
            return q
        q.table_name = toks[(pos)].text
        return q

    if sql_tok_kw(toks[(0)], "SET") == 1 and nt >= 3 and sql_tok_kw(toks[(1)], "PASSWORD") == 1:
        q.stmt = "ENCRYPT_DB"
        pos = 2
        if toks[(pos)].text == "=" and pos + 1 < nt: pos = pos + 1
        q.table_name = toks[(pos)].text
        return q

    if sql_tok_kw(toks[(0)], "DESCRIBE") == 1 or sql_tok_kw(toks[(0)], "DESC") == 1:
        q.stmt = "DESCRIBE"
        if nt < 2:
            q.ok = 0
            q.error = "Expected file or table name after DESCRIBE"
            return q
        q.from_src = toks[(1)].text
        return q

    if sql_tok_kw(toks[(0)], "SUMMARIZE") == 1:
        q.stmt = "SUMMARIZE"
        if nt < 2:
            q.ok = 0
            q.error = "Expected file or table name after SUMMARIZE"
            return q
        q.from_src = toks[(1)].text
        return q

    if sql_tok_kw(toks[(0)], "WITH") == 1:
        q.stmt = "WITH"
        pos = 1
        while pos < nt:
            if toks[(pos)].text == ",":
                pos = pos + 1
                continue
            if sql_tok_kw(toks[(pos)], "SELECT") == 1:
                break
            cname := toks[(pos)].text
            pos = pos + 1
            if pos < nt and sql_tok_kw(toks[(pos)], "AS") == 1: pos = pos + 1
            if pos < nt and toks[(pos)].text == "(":
                pos = pos + 1
                mut sub := ""
                mut depth := 1
                while pos < nt and depth > 0:
                    if toks[(pos)].text == "(": depth = depth + 1
                    elif toks[(pos)].text == ")":
                        depth = depth - 1
                        if depth == 0:
                            pos = pos + 1
                            break
                    if sub != "": sub = sub + " "
                    if toks[(pos)].kind == 2: sub = sub + "'" + toks[(pos)].text + "'"
                    else: sub = sub + toks[(pos)].text
                    pos = pos + 1
                list_push(q.cte_names, cname)
                list_push(q.cte_sqls, sub)
            else:
                break
        mut main_s := ""
        while pos < nt:
            if main_s != "": main_s = main_s + " "
            if toks[(pos)].kind == 2: main_s = main_s + "'" + toks[(pos)].text + "'"
            else: main_s = main_s + toks[(pos)].text
            pos = pos + 1
        q.union_sql = main_s
        return q

    if sql_tok_kw(toks[(0)], "FROM") == 1 and nt >= 3:
        // DuckDB-style FROM-first syntax: FROM src [SELECT ...] [WHERE ...] [LIMIT ...]
        src_t := if toks[(1)].kind == 2: "'" + toks[(1)].text + "'" else: toks[(1)].text
        mut has_sel := 0
        mut si_k := 2
        while si_k < nt:
            if sql_tok_kw(toks[(si_k)], "SELECT") == 1:
                has_sel = 1
                break
            si_k = si_k + 1
        mut rebuilt := ""
        if has_sel == 1:
            mut k2 := si_k
            while k2 < nt:
                if sql_is_clause_kw(toks[(k2)]) == 1 and sql_tok_kw(toks[(k2)], "FROM") == 0:
                    break
                if rebuilt != "": rebuilt = rebuilt + " "
                if toks[(k2)].kind == 2: rebuilt = rebuilt + "'" + toks[(k2)].text + "'"
                else: rebuilt = rebuilt + toks[(k2)].text
                k2 = k2 + 1
            rebuilt = rebuilt + " FROM " + src_t
            while k2 < nt:
                rebuilt = rebuilt + " " + (if toks[(k2)].kind == 2: "'" + toks[(k2)].text + "'" else: toks[(k2)].text)
                k2 = k2 + 1
        else:
            rebuilt = "SELECT * FROM " + src_t
            mut k2 := 2
            while k2 < nt:
                rebuilt = rebuilt + " " + (if toks[(k2)].kind == 2: "'" + toks[(k2)].text + "'" else: toks[(k2)].text)
                k2 = k2 + 1
        return sql_parse(rebuilt)

    if sql_tok_kw(toks[(0)], "EXPLAIN") == 1:
        q.stmt = "EXPLAIN"
        up := sql_str_upper(sql)
        mut e_idx := 7
        while e_idx < len(sql) and byte_at(sql, e_idx) <= 32:
            e_idx = e_idx + 1
        q.union_sql = substring(sql, e_idx, len(sql) - e_idx)
        return q

    if sql_tok_kw(toks[(0)], "COPY") == 1:
        q.stmt = "COPY"
        // COPY (SELECT ...) TO 'out.csv'
        mut lp := -1
        mut rp := -1
        mut depth := 0
        mut k := 0
        while k < len(sql):
            ch := byte_at(sql, k)
            if ch == 40:
                if lp < 0: lp = k
                depth = depth + 1
            elif ch == 41:
                depth = depth - 1
                if depth == 0 and lp >= 0:
                    rp = k
                    break
            k = k + 1
        if lp < 0 or rp <= lp:
            q.ok = 0
            q.error = "Expected COPY (SELECT ...) TO 'file'"
            return q
        q.union_sql = str_trim(substring(sql, lp + 1, rp - lp - 1))
        rest_toks := sql_tokenize(substring(sql, rp + 1, len(sql) - rp - 1))
        if list_size(rest_toks) >= 2 and sql_tok_kw(rest_toks[(0)], "TO") == 1:
            q.from_src = rest_toks[(1)].text
        elif list_size(rest_toks) >= 1:
            q.from_src = rest_toks[(0)].text
        else:
            q.ok = 0
            q.error = "Missing destination path after COPY (...) TO"
        return q

    if sql_tok_kw(toks[(0)], "ALTER") == 1:
        q.stmt = "ALTER_ADD"
        pos = 1
        if pos < nt and sql_tok_kw(toks[(pos)], "TABLE") == 1: pos = pos + 1
        if pos >= nt:
            q.ok = 0
            q.error = "Expected table name after ALTER TABLE"
            return q
        q.table_name = toks[(pos)].text
        pos = pos + 1
        if pos < nt and sql_tok_kw(toks[(pos)], "ADD") == 1: pos = pos + 1
        if pos < nt and sql_tok_kw(toks[(pos)], "COLUMN") == 1: pos = pos + 1
        if pos >= nt:
            q.ok = 0
            q.error = "Expected column name in ALTER TABLE ADD COLUMN"
            return q
        list_push(q.col_defs, toks[(pos)].text)
        return q

    if sql_tok_kw(toks[(0)], "DROP") == 1:
        q.stmt = "DROP"
        pos = 1
        if pos < nt and (sql_tok_kw(toks[(pos)], "DATABASE") == 1 or sql_tok_kw(toks[(pos)], "SCHEMA") == 1):
            q.stmt = "DROP_DB"
            pos = pos + 1
            if pos + 1 < nt and sql_tok_kw(toks[(pos)], "IF") == 1 and sql_tok_kw(toks[(pos + 1)], "EXISTS") == 1:
                q.if_exists = 1
                pos = pos + 2
            if pos >= nt:
                q.ok = 0
                q.error = "Expected database name after DROP DATABASE"
                return q
            q.table_name = toks[(pos)].text
            return q
        if pos < nt and sql_tok_kw(toks[(pos)], "TABLE") == 1: pos = pos + 1
        if pos + 1 < nt and sql_tok_kw(toks[(pos)], "IF") == 1 and sql_tok_kw(toks[(pos + 1)], "EXISTS") == 1:
            q.if_exists = 1
            pos = pos + 2
        if pos >= nt:
            q.ok = 0
            q.error = "Expected table name after DROP TABLE"
            return q
        q.table_name = toks[(pos)].text
        return q

    if sql_tok_kw(toks[(0)], "CREATE") == 1:
        q.stmt = "CREATE"
        pos = 1
        if pos < nt and (sql_tok_kw(toks[(pos)], "DATABASE") == 1 or sql_tok_kw(toks[(pos)], "SCHEMA") == 1):
            q.stmt = "CREATE_DB"
            pos = pos + 1
            if pos + 2 < nt and sql_tok_kw(toks[(pos)], "IF") == 1 and sql_tok_kw(toks[(pos + 1)], "NOT") == 1 and sql_tok_kw(toks[(pos + 2)], "EXISTS") == 1:
                q.if_exists = 1
                pos = pos + 3
            if pos >= nt:
                q.ok = 0
                q.error = "Expected database name after CREATE DATABASE"
                return q
            q.table_name = toks[(pos)].text
            return q
        if pos < nt and sql_tok_kw(toks[(pos)], "TABLE") == 1: pos = pos + 1
        if pos >= nt:
            q.ok = 0
            q.error = "Expected table name"
            return q
        q.table_name = toks[(pos)].text
        pos = pos + 1
        if pos < nt and sql_tok_kw(toks[(pos)], "AS") == 1:
            q.stmt = "CTAS"
            up := sql_str_upper(sql)
            mut s_idx := -1
            mut k := 0
            while k + 6 <= len(up):
                if substring(up, k, 6) == "SELECT":
                    s_idx = k
                    break
                k = k + 1
            if s_idx < 0:
                q.ok = 0
                q.error = "Expected SELECT after CREATE TABLE ... AS"
                return q
            q.union_sql = substring(sql, s_idx, len(sql) - s_idx)
            return q
        if pos < nt and toks[(pos)].text == "(":
            pos = pos + 1
            while pos < nt and toks[(pos)].text != ")":
                if toks[(pos)].text != ",":
                    cname := toks[(pos)].text
                    list_push(q.col_defs, cname)
                    pos = pos + 1
                    while pos < nt and toks[(pos)].text != "," and toks[(pos)].text != ")":
                        kw_c := sql_str_upper(toks[(pos)].text)
                        if kw_c == "PRIMARY":
                            q.pk_col = cname
                        elif kw_c == "AUTO_INCREMENT" or kw_c == "AUTOINCREMENT":
                            q.auto_inc = 1
                            if q.pk_col == "": q.pk_col = cname
                        pos = pos + 1
                else:
                    pos = pos + 1
        return q

    if sql_tok_kw(toks[(0)], "INSERT") == 1:
        q.stmt = "INSERT"
        pos = 1
        if pos < nt and sql_tok_kw(toks[(pos)], "INTO") == 1: pos = pos + 1
        if pos >= nt:
            q.ok = 0
            q.error = "Expected table name"
            return q
        q.table_name = toks[(pos)].text
        pos = pos + 1
        if pos < nt and toks[(pos)].text == "(":
            pos = pos + 1
            while pos < nt and toks[(pos)].text != ")":
                if toks[(pos)].text != ",":
                    list_push(q.insert_cols, toks[(pos)].text)
                pos = pos + 1
            if pos < nt: pos = pos + 1
        if pos < nt and sql_tok_kw(toks[(pos)], "SELECT") == 1:
            q.stmt = "INSERT_SELECT"
            up := sql_str_upper(sql)
            mut s_idx := -1
            mut k := 0
            while k + 6 <= len(up):
                if substring(up, k, 6) == "SELECT":
                    s_idx = k
                    break
                k = k + 1
            if s_idx >= 0:
                q.union_sql = substring(sql, s_idx, len(sql) - s_idx)
            return q
        if pos < nt and sql_tok_kw(toks[(pos)], "VALUES") == 1: pos = pos + 1
        if pos < nt and toks[(pos)].text == "(":
            pos = pos + 1
            while pos < nt and toks[(pos)].text != ")":
                if toks[(pos)].text != ",":
                    list_push(q.insert_vals, toks[(pos)].text)
                pos = pos + 1
        return q

    if sql_tok_kw(toks[(0)], "UPDATE") == 1:
        q.stmt = "UPDATE"
        pos = 1
        if pos >= nt:
            q.ok = 0
            q.error = "Expected table name"
            return q
        q.table_name = toks[(pos)].text
        pos = pos + 1
        if pos < nt and sql_tok_kw(toks[(pos)], "SET") == 1: pos = pos + 1
        while pos < nt and sql_tok_kw(toks[(pos)], "WHERE") == 0 and toks[(pos)].text != ";":
            if toks[(pos)].text == ",":
                pos = pos + 1
                continue
            sc := toks[(pos)].text
            pos = pos + 1
            if pos < nt and toks[(pos)].text == "=": pos = pos + 1
            if pos >= nt:
                q.ok = 0
                q.error = "Expected value in SET"
                return q
            list_push(q.set_cols, sc)
            list_push(q.set_vals, toks[(pos)].text)
            pos = pos + 1
        if pos < nt and sql_tok_kw(toks[(pos)], "WHERE") == 1:
            pos = pos + 1
            sql_parse_where_clause(toks, pos, q)
        return q

    if sql_tok_kw(toks[(0)], "DELETE") == 1:
        q.stmt = "DELETE"
        pos = 1
        if pos < nt and sql_tok_kw(toks[(pos)], "FROM") == 1: pos = pos + 1
        if pos >= nt:
            q.ok = 0
            q.error = "Expected table name"
            return q
        q.table_name = toks[(pos)].text
        pos = pos + 1
        if pos < nt and sql_tok_kw(toks[(pos)], "WHERE") == 1:
            pos = pos + 1
            sql_parse_where_clause(toks, pos, q)
        return q

    if sql_tok_kw(toks[(0)], "SELECT") == 0:
        q.ok = 0
        q.error = "Unsupported SQL statement: " + toks[(0)].text
        return q

    q.stmt = "SELECT"
    pos = 1
    if pos < nt and sql_tok_kw(toks[(pos)], "DISTINCT") == 1:
        q.distinct = 1
        pos = pos + 1

    // Parse select list until FROM
    while pos < nt and sql_tok_kw(toks[(pos)], "FROM") == 0 and toks[(pos)].text != ";":
        if toks[(pos)].text == ",":
            pos = pos + 1
            continue
        mut item := SelectItem()
        u := sql_str_upper(toks[(pos)].text)
        if (u == "ROW_NUMBER" or u == "RANK") and pos + 1 < nt and toks[(pos + 1)].text == "(":
            item.win_fn = u
            pos = pos + 2
            if pos < nt and toks[(pos)].text == ")": pos = pos + 1
            item.expr = u + "()"
            item.alias = u
        elif (u == "COUNT" or u == "SUM" or u == "AVG" or u == "MIN" or u == "MAX") and pos + 1 < nt and toks[(pos + 1)].text == "(":
            item.agg = u
            pos = pos + 2
            if u == "COUNT" and pos < nt and sql_tok_kw(toks[(pos)], "DISTINCT") == 1:
                item.agg = "COUNT_DISTINCT"
                pos = pos + 1
            if pos < nt:
                item.arg = toks[(pos)].text
                pos = pos + 1
            if pos < nt and toks[(pos)].text == ")":
                pos = pos + 1
            item.expr = u + "(" + item.arg + ")"
            item.alias = item.expr
            if pos < nt and sql_tok_kw(toks[(pos)], "OVER") == 1:
                item.win_fn = u
                item.agg = ""
        elif (u == "UPPER" or u == "LOWER" or u == "LENGTH" or u == "TRIM" or u == "ROUND" or u == "COALESCE" or u == "IFNULL" or u == "CONCAT" or u == "SUBSTR" or u == "REPLACE" or u == "ABS" or u == "NOW" or u == "TODAY" or u == "CAST" or u == "COSINE_SIM" or u == "DOT" or u == "L2_DIST" or u == "TOKEN_COUNT" or u == "JSON_EXTRACT") and pos + 1 < nt and toks[(pos + 1)].text == "(":
            item.fn_name = u
            pos = pos + 2
            if pos < nt and toks[(pos)].text != ")":
                item.arg = toks[(pos)].text
                pos = pos + 1
            if u == "CAST" and pos < nt and sql_tok_kw(toks[(pos)], "AS") == 1:
                pos = pos + 1
                if pos < nt:
                    item.fn_arg2 = sql_str_upper(toks[(pos)].text)
                    pos = pos + 1
            if pos < nt and toks[(pos)].text == ",":
                pos = pos + 1
                if pos < nt:
                    item.fn_arg2 = toks[(pos)].text
                    pos = pos + 1
            if pos < nt and toks[(pos)].text == ",":
                pos = pos + 1
                if pos < nt:
                    item.fn_arg3 = toks[(pos)].text
                    pos = pos + 1
            if pos < nt and toks[(pos)].text == ")":
                pos = pos + 1
            item.expr = u + "(" + item.arg + ")"
            item.alias = item.expr
        elif u == "CASE":
            item.is_case = 1
            pos = pos + 1
            if pos < nt and sql_tok_kw(toks[(pos)], "WHEN") == 1: pos = pos + 1
            if pos < nt:
                item.case_col = toks[(pos)].text
                pos = pos + 1
            if pos < nt:
                op_t := toks[(pos)].text
                item.case_op = if op_t == "<>": "!=" else: op_t
                pos = pos + 1
            if pos < nt:
                item.case_val = toks[(pos)].text
                pos = pos + 1
            if pos < nt and sql_tok_kw(toks[(pos)], "THEN") == 1: pos = pos + 1
            if pos < nt:
                item.case_then = toks[(pos)].text
                pos = pos + 1
            if pos < nt and sql_tok_kw(toks[(pos)], "ELSE") == 1:
                pos = pos + 1
                if pos < nt:
                    item.case_else = toks[(pos)].text
                    pos = pos + 1
            if pos < nt and sql_tok_kw(toks[(pos)], "END") == 1: pos = pos + 1
            item.expr = "CASE"
            item.alias = "case"
        else:
            item.expr = toks[(pos)].text
            item.alias = item.expr
            pos = pos + 1
            if item.expr == "*" and pos < nt and sql_tok_kw(toks[(pos)], "EXCLUDE") == 1:
                pos = pos + 1
                if pos < nt and toks[(pos)].text == "(":
                    pos = pos + 1
                    while pos < nt and toks[(pos)].text != ")":
                        if toks[(pos)].text != ",":
                            list_push(q.exclude_cols, toks[(pos)].text)
                        pos = pos + 1
                    if pos < nt: pos = pos + 1
            elif pos + 1 < nt and (toks[(pos)].text == "+" or toks[(pos)].text == "-" or toks[(pos)].text == "*" or toks[(pos)].text == "/"):
                item.arith_op = toks[(pos)].text
                item.rhs = toks[(pos + 1)].text
                item.expr = item.expr + item.arith_op + item.rhs
                item.alias = item.expr
                pos = pos + 2
        if item.win_fn != "" and pos < nt and sql_tok_kw(toks[(pos)], "OVER") == 1:
            pos = pos + 1
            if pos < nt and toks[(pos)].text == "(":
                pos = pos + 1
                while pos < nt and toks[(pos)].text != ")":
                    if sql_tok_kw(toks[(pos)], "PARTITION") == 1:
                        pos = pos + 1
                        if pos < nt and sql_tok_kw(toks[(pos)], "BY") == 1: pos = pos + 1
                        if pos < nt: item.win_part = toks[(pos)].text; pos = pos + 1
                    elif sql_tok_kw(toks[(pos)], "ORDER") == 1:
                        pos = pos + 1
                        if pos < nt and sql_tok_kw(toks[(pos)], "BY") == 1: pos = pos + 1
                        if pos < nt: item.win_ord = toks[(pos)].text; pos = pos + 1
                        if pos < nt and (sql_tok_kw(toks[(pos)], "DESC") == 1 or sql_tok_kw(toks[(pos)], "ASC") == 1):
                            if sql_tok_kw(toks[(pos)], "DESC") == 1: item.win_desc = 1
                            pos = pos + 1
                    else:
                        pos = pos + 1
                if pos < nt: pos = pos + 1
        if pos < nt and sql_tok_kw(toks[(pos)], "AS") == 1 and pos + 1 < nt:
            item.alias = toks[(pos + 1)].text
            pos = pos + 2
        list_push(q.select_items, item)

    if pos < nt and sql_tok_kw(toks[(pos)], "FROM") == 1:
        pos = pos + 1
        if pos >= nt:
            q.ok = 0
            q.error = "Expected source after FROM"
            return q
        q.from_src = toks[(pos)].text
        pos = pos + 1
        if pos < nt and sql_tok_kw(toks[(pos)], "AS") == 1 and pos + 1 < nt:
            q.from_alias = toks[(pos + 1)].text
            pos = pos + 2
        elif pos < nt and sql_is_clause_kw(toks[(pos)]) == 0 and toks[(pos)].text != ";":
            q.from_alias = toks[(pos)].text
            pos = pos + 1

    // Optional JOIN
    if pos < nt and (sql_tok_kw(toks[(pos)], "INNER") == 1 or sql_tok_kw(toks[(pos)], "LEFT") == 1 or sql_tok_kw(toks[(pos)], "JOIN") == 1):
        q.join_type = "INNER"
        if sql_tok_kw(toks[(pos)], "LEFT") == 1:
            q.join_type = "LEFT"
            pos = pos + 1
        elif sql_tok_kw(toks[(pos)], "INNER") == 1:
            pos = pos + 1
        if pos < nt and sql_tok_kw(toks[(pos)], "JOIN") == 1: pos = pos + 1
        if pos >= nt:
            q.ok = 0
            q.error = "Expected table/file after JOIN"
            return q
        q.join_src = toks[(pos)].text
        pos = pos + 1
        if pos < nt and sql_tok_kw(toks[(pos)], "AS") == 1 and pos + 1 < nt:
            q.join_alias = toks[(pos + 1)].text
            pos = pos + 2
        elif pos < nt and sql_is_clause_kw(toks[(pos)]) == 0 and toks[(pos)].text != ";":
            q.join_alias = toks[(pos)].text
            pos = pos + 1
        if pos < nt and sql_tok_kw(toks[(pos)], "ON") == 1:
            pos = pos + 1
            if pos + 2 < nt:
                q.join_left_col = toks[(pos)].text
                q.join_right_col = toks[(pos + 2)].text
                pos = pos + 3

    // Optional WHERE, GROUP BY, HAVING, ORDER BY, LIMIT, OFFSET, UNION in standard order
    while pos < nt and toks[(pos)].text != ";":
        if sql_tok_kw(toks[(pos)], "WHERE") == 1:
            pos = pos + 1
            sql_parse_where_clause(toks, pos, q)
            if q.ok == 0: return q
        elif sql_tok_kw(toks[(pos)], "GROUP") == 1:
            pos = pos + 1
            if pos < nt and sql_tok_kw(toks[(pos)], "BY") == 1: pos = pos + 1
            while pos < nt and sql_is_clause_kw(toks[(pos)]) == 0 and toks[(pos)].text != ";":
                if toks[(pos)].text != ",":
                    list_push(q.group_cols, toks[(pos)].text)
                pos = pos + 1
        elif sql_tok_kw(toks[(pos)], "HAVING") == 1:
            pos = pos + 1
            mut herr := ""
            sql_parse_cond_list(toks, pos, q.having_conds, herr)
            if herr != "":
                q.ok = 0
                q.error = herr
                return q
        elif sql_tok_kw(toks[(pos)], "ORDER") == 1:
            pos = pos + 1
            if pos < nt and sql_tok_kw(toks[(pos)], "BY") == 1: pos = pos + 1
            while pos < nt and sql_is_clause_kw(toks[(pos)]) == 0 and toks[(pos)].text != ";":
                if toks[(pos)].text == ",":
                    pos = pos + 1
                    continue
                ocol := toks[(pos)].text
                mut odesc := 0
                pos = pos + 1
                if pos < nt and (sql_tok_kw(toks[(pos)], "DESC") == 1 or sql_tok_kw(toks[(pos)], "ASC") == 1):
                    if sql_tok_kw(toks[(pos)], "DESC") == 1:
                        odesc = 1
                    pos = pos + 1
                list_push(q.order_cols, ocol)
                list_push(q.order_descs, odesc)
        elif sql_tok_kw(toks[(pos)], "UNION") == 1:
            pos = pos + 1
            q.union_mode = "DISTINCT"
            if pos < nt and sql_tok_kw(toks[(pos)], "ALL") == 1:
                q.union_mode = "ALL"
            up := sql_str_upper(sql)
            mut u_idx := -1
            mut k := 0
            while k + 5 <= len(up):
                if substring(up, k, 5) == "UNION":
                    u_idx = k + 5
                    break
                k = k + 1
            if u_idx >= 0:
                mut rhs_s := str_trim(substring(sql, u_idx, len(sql) - u_idx))
                if sql_starts_with_ci(rhs_s, "ALL") == 1:
                    rhs_s = str_trim(substring(rhs_s, 3, len(rhs_s) - 3))
                q.union_sql = rhs_s
            break
        elif sql_tok_kw(toks[(pos)], "LIMIT") == 1:
            pos = pos + 1
            if pos < nt:
                q.limit_n = sql_parse_x10k(toks[(pos)].text) / 10000
                pos = pos + 1
        elif sql_tok_kw(toks[(pos)], "OFFSET") == 1:
            pos = pos + 1
            if pos < nt:
                q.offset_n = sql_parse_x10k(toks[(pos)].text) / 10000
                pos = pos + 1
        else:
            pos = pos + 1

    return q
