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
    agg: string := ""    // "", "COUNT", "SUM", "AVG", "MIN", "MAX"
    arg: string := ""

model WhereCond:
    col: string := ""
    op: string := "="    // =, !=, <, <=, >, >=, LIKE, NOT LIKE, IN, IS NULL, IS NOT NULL
    val: string := ""
    in_vals: vector[string]
    joiner: string := "AND"  // AND / OR linking from previous condition

model SqlQuery:
    stmt: string := "SELECT"   // SELECT, CREATE, INSERT, UPDATE, DELETE, SHOW
    distinct: int := 0
    select_items: vector[SelectItem]
    from_src: string := ""
    from_alias: string := ""
    join_type: string := ""    // "", "INNER", "LEFT"
    join_src: string := ""
    join_alias: string := ""
    join_left_col: string := ""
    join_right_col: string := ""
    where_conds: vector[WhereCond]
    group_cols: vector[string]
    order_col: string := ""
    order_desc: int := 0
    limit_n: int := -1
    offset_n: int := 0
    // DDL/DML fields
    table_name: string := ""
    col_defs: vector[string]
    insert_cols: vector[string]
    insert_vals: vector[string]
    set_cols: vector[string]
    set_vals: vector[string]
    ok: int := 1
    error: string := ""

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
        // Single-char symbols: , ( ) = < > ; *
        if c == 44 or c == 40 or c == 41 or c == 61 or c == 60 or c == 62 or c == 59 or c == 42:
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
    if u == "FROM" or u == "WHERE" or u == "GROUP" or u == "ORDER" or u == "LIMIT" or u == "OFFSET" or u == "INNER" or u == "LEFT" or u == "JOIN" or u == "ON" or u == "SET" or u == "VALUES":
        return 1
    return 0

fn sql_parse_where_clause(toks: vector[SqlTok], &pos: int, &q: SqlQuery):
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
        col := toks[(pos)].text
        pos = pos + 1
        if pos >= nt:
            q.ok = 0; q.error = "Incomplete WHERE condition for: " + col; return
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
        elif sql_tok_kw(toks[(pos)], "NOT") == 1 and pos + 1 < nt and sql_tok_kw(toks[(pos + 1)], "LIKE") == 1:
            pos = pos + 2
            if pos >= nt:
                q.ok = 0; q.error = "Missing pattern after NOT LIKE"; return
            cond.op = "NOT LIKE"
            cond.val = toks[(pos)].text
            pos = pos + 1
        elif sql_tok_kw(toks[(pos)], "LIKE") == 1:
            pos = pos + 1
            if pos >= nt:
                q.ok = 0; q.error = "Missing pattern after LIKE"; return
            cond.op = "LIKE"
            cond.val = toks[(pos)].text
            pos = pos + 1
        elif sql_tok_kw(toks[(pos)], "IN") == 1:
            pos = pos + 1
            if pos < nt and toks[(pos)].text == "(":
                pos = pos + 1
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
                q.ok = 0; q.error = "Missing value after operator " + op; return
            cond.op = if op == "<>": "!=" else: op
            cond.val = toks[(pos)].text
            pos = pos + 1
        list_push(q.where_conds, cond)
        cur_joiner = "AND"

fn sql_parse(sql: string) -> SqlQuery:
    mut q := SqlQuery(
        select_items=vector[SelectItem](),
        where_conds=vector[WhereCond](),
        group_cols=vector[string](),
        col_defs=vector[string](),
        insert_cols=vector[string](),
        insert_vals=vector[string](),
        set_cols=vector[string](),
        set_vals=vector[string]()
    )
    toks := sql_tokenize(sql)
    nt := list_size(toks)
    if nt == 0:
        q.ok = 0; q.error = "Empty SQL query"; return q

    mut pos := 0
    if sql_tok_kw(toks[(0)], "SHOW") == 1:
        q.stmt = "SHOW"
        return q

    if sql_tok_kw(toks[(0)], "CREATE") == 1:
        q.stmt = "CREATE"
        pos = 1
        if pos < nt and sql_tok_kw(toks[(pos)], "TABLE") == 1: pos = pos + 1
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
                    cname := toks[(pos)].text
                    list_push(q.col_defs, cname)
                    pos = pos + 1
                    // Skip optional type tokens (TEXT, INT, REAL, etc.) until ',' or ')'
                    while pos < nt and toks[(pos)].text != "," and toks[(pos)].text != ")":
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
        q.ok = 0; q.error = "Unsupported SQL statement: " + toks[(0)].text; return q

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
        if (u == "COUNT" or u == "SUM" or u == "AVG" or u == "MIN" or u == "MAX") and pos + 1 < nt and toks[(pos + 1)].text == "(":
            item.agg = u
            pos = pos + 2
            if pos < nt:
                item.arg = toks[(pos)].text
                pos = pos + 1
            if pos < nt and toks[(pos)].text == ")":
                pos = pos + 1
            item.expr = u + "(" + item.arg + ")"
            item.alias = item.expr
        else:
            item.expr = toks[(pos)].text
            item.alias = item.expr
            pos = pos + 1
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

    // Optional WHERE, GROUP BY, ORDER BY, LIMIT, OFFSET in standard order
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
        elif sql_tok_kw(toks[(pos)], "ORDER") == 1:
            pos = pos + 1
            if pos < nt and sql_tok_kw(toks[(pos)], "BY") == 1: pos = pos + 1
            if pos < nt:
                q.order_col = toks[(pos)].text
                pos = pos + 1
            if pos < nt and (sql_tok_kw(toks[(pos)], "DESC") == 1 or sql_tok_kw(toks[(pos)], "ASC") == 1):
                if sql_tok_kw(toks[(pos)], "DESC") == 1:
                    q.order_desc = 1
                pos = pos + 1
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
