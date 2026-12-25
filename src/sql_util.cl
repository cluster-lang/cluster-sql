// Utility, CSV/TSV/JSONL loader, .cdb persistence, and value helpers for cluster-sql.

import std.strings
import std.strbuf
import std.sysutil
import std.crypto

extern fn fopen(path: ptr, mode: ptr) -> ptr
extern fn fread(buf: ptr, sz: int, cnt: int, fp: ptr) -> int
extern fn fclose(fp: ptr) -> int

model TableData:
    cols: vector[string]
    rows: vector[vector[string]]
    pk_col: string := ""
    auto_inc: int := 0
    next_ai: int := 1
    // Sorted parallel PK index: pk_keys[i] is the PK value of pk_rows[i], sorted ascending.
    // Populated by sql_pk_rebuild(); empty when the table has no PRIMARY KEY or on load
    // (the .cdb file stores only @STATS lines; the index is rebuilt on demand).
    pk_keys: vector[string] := vector[string]()
    pk_rows: vector[int] := vector[int]()
    // Per-column column statistics (persisted as "@STATS c<TAB>min<TAB>max<TAB>nulls<TAB>ndistinct"
    // lines in the .cdb file). Empty by default; recomputed on every save.
    st_min: vector[string] := vector[string]()
    st_max: vector[string] := vector[string]()
    st_nulls: vector[int] := vector[int]()
    st_ndist: vector[int] := vector[int]()

fn sql_str_lower(s: string) -> string:
    n := len(s)
    sb := strbuf_new(n + 4)
    mut i := 0
    while i < n:
        c := byte_at(s, i)
        if c >= 65 and c <= 90:
            strbuf_push_char(sb, c + 32)
        else:
            strbuf_push_char(sb, c)
        i = i + 1
    return strbuf_take(sb)

fn sql_str_upper(s: string) -> string:
    n := len(s)
    sb := strbuf_new(n + 4)
    mut i := 0
    while i < n:
        c := byte_at(s, i)
        if c >= 97 and c <= 122:
            strbuf_push_char(sb, c - 32)
        else:
            strbuf_push_char(sb, c)
        i = i + 1
    return strbuf_take(sb)

fn sql_starts_with_ci(s: string, pref: string) -> int:
    if len(s) < len(pref):
        return 0
    if sql_str_lower(substring(s, 0, len(pref))) == sql_str_lower(pref):
        return 1
    return 0

fn sql_ends_with_ci(s: string, suf: string) -> int:
    if len(s) < len(suf):
        return 0
    if sql_str_lower(substring(s, len(s) - len(suf), len(suf))) == sql_str_lower(suf):
        return 1
    return 0

fn sql_is_numeric(s: string) -> int:
    t := str_trim(s)
    n := len(t)
    if n == 0:
        return 0
    mut i := 0
    if byte_at(t, 0) == 45 or byte_at(t, 0) == 43:
        i = 1
    if i >= n:
        return 0
    mut digits := 0
    mut dots := 0
    while i < n:
        c := byte_at(t, i)
        if c >= 48 and c <= 57:
            digits = digits + 1
        elif c == 46 and dots == 0:
            dots = 1
        else:
            return 0
        i = i + 1
    return if digits > 0: 1 else: 0

// Parse decimal string into scaled integer x10000 for exact arithmetic without float drift
fn sql_parse_x10k(s: string) -> int:
    t := str_trim(s)
    n := len(t)
    if n == 0:
        return 0
    mut i := 0
    mut sign := 1
    if byte_at(t, 0) == 45:
        sign = -1
        i = 1
    elif byte_at(t, 0) == 43:
        i = 1
    mut whole := 0
    while i < n and byte_at(t, i) >= 48 and byte_at(t, i) <= 57:
        whole = whole * 10 + (byte_at(t, i) - 48)
        i = i + 1
    mut frac := 0
    mut mult := 1000
    if i < n and byte_at(t, i) == 46:
        i = i + 1
        while i < n and mult >= 1 and byte_at(t, i) >= 48 and byte_at(t, i) <= 57:
            frac = frac + (byte_at(t, i) - 48) * mult
            mult = mult / 10
            i = i + 1
    return sign * (whole * 10000 + frac)

fn sql_fmt_x10k(v: int) -> string:
    mut av := v
    mut neg := 0
    if av < 0:
        neg = 1
        av = -av
    whole := av / 10000
    rem := av % 10000
    if rem == 0:
        return if neg == 1: "-" + to_text(whole) else: to_text(whole)
    d1 := rem / 1000
    d2 := (rem / 100) % 10
    d3 := (rem / 10) % 10
    d4 := rem % 10
    mut fstr := to_text(d1) + to_text(d2) + to_text(d3) + to_text(d4)
    while len(fstr) > 1 and byte_at(fstr, len(fstr) - 1) == 48:
        fstr = substring(fstr, 0, len(fstr) - 1)
    if byte_at(fstr, len(fstr) - 1) == 48:
        fstr = substring(fstr, 0, len(fstr) - 1)
    res := to_text(whole) + "." + fstr
    return if neg == 1: "-" + res else: res

fn sql_cmp_values(a: string, b: string) -> int:
    if sql_is_numeric(a) == 1 and sql_is_numeric(b) == 1:
        ax := sql_parse_x10k(a)
        bx := sql_parse_x10k(b)
        if ax < bx: return -1
        if ax > bx: return 1
        return 0
    if a < b: return -1
    if a > b: return 1
    return 0

// Case-insensitive SQL LIKE matching (% = any sequence, _ = single char)
fn sql_like_match(val: string, pat: string) -> int:
    s := sql_str_lower(val)
    p := sql_str_lower(pat)
    slen := len(s)
    plen := len(p)
    mut si := 0
    mut pi := 0
    mut star_pi := -1
    mut star_si := 0
    while si < slen:
        if pi < plen and (byte_at(p, pi) == 95 or byte_at(p, pi) == byte_at(s, si)):
            si = si + 1
            pi = pi + 1
        elif pi < plen and byte_at(p, pi) == 37:
            star_pi = pi
            star_si = si
            pi = pi + 1
        elif star_pi >= 0:
            pi = star_pi + 1
            star_si = star_si + 1
            si = star_si
        else:
            return 0
    while pi < plen and byte_at(p, pi) == 37:
        pi = pi + 1
    return if pi == plen: 1 else: 0

fn sql_split_lines(src: string) -> vector[string]:
    out := vector[string]()
    n := len(src)
    mut start := 0
    mut i := 0
    while i < n:
        if byte_at(src, i) == 10:
            mut end := i
            if end > start and byte_at(src, end - 1) == 13:
                end = end - 1
            list_push(out, substring(src, start, end - start))
            start = i + 1
        i = i + 1
    if start < n:
        mut end := n
        if end > start and byte_at(src, end - 1) == 13:
            end = end - 1
        list_push(out, substring(src, start, end - start))
    return out

fn sql_parse_csv_line(line: string, delim: int) -> vector[string]:
    out := vector[string]()
    n := len(line)
    sb := strbuf_new(64)
    mut i := 0
    mut in_q := 0
    while i < n:
        c := byte_at(line, i)
        if in_q == 1:
            if c == 34:
                if i + 1 < n and byte_at(line, i + 1) == 34:
                    strbuf_push_char(sb, 34)
                    i = i + 2
                    continue
                in_q = 0
            else:
                strbuf_push_char(sb, c)
        else:
            if c == 34 and sb.len == 0:
                in_q = 1
            elif c == delim:
                list_push(out, str_trim(strbuf_finish(sb)))
                strbuf_clear(sb)
            else:
                strbuf_push_char(sb, c)
        i = i + 1
    list_push(out, str_trim(strbuf_finish(sb)))
    strbuf_free(sb)
    return out

fn sql_load_csv(src: string, delim: int) -> TableData:
    t := TableData()
    t.cols = vector[string]()
    t.rows = vector[vector[string]]()
    lines := sql_split_lines(src)
    if list_size(lines) == 0:
        return t
    t.cols = sql_parse_csv_line(lines[(0)], delim)
    ncols := list_size(t.cols)
    mut r := 1
    while r < list_size(lines):
        ln := str_trim(lines[(r)])
        if ln != "":
            row := sql_parse_csv_line(lines[(r)], delim)
            while list_size(row) < ncols:
                list_push(row, "")
            list_push(t.rows, row)
        r = r + 1
    return t

fn sql_read_json_str(s: string, &pos: int) -> string:
    n := len(s)
    if pos >= n or byte_at(s, pos) != 34:
        return ""
    pos = pos + 1
    sb := strbuf_new(32)
    while pos < n:
        c := byte_at(s, pos)
        if c == 92 and pos + 1 < n:
            nc := byte_at(s, pos + 1)
            if nc == 110: strbuf_push_char(sb, 10)
            elif nc == 116: strbuf_push_char(sb, 9)
            elif nc == 114: strbuf_push_char(sb, 13)
            else: strbuf_push_char(sb, nc)
            pos = pos + 2
            continue
        if c == 34:
            pos = pos + 1
            break
        strbuf_push_char(sb, c)
        pos = pos + 1
    return strbuf_take(sb)

fn sql_parse_json_obj(line: string, &keys: vector[string], &vals: vector[string]):
    n := len(line)
    mut i := 0
    while i < n and byte_at(line, i) != 123:
        i = i + 1
    if i >= n:
        return
    i = i + 1
    while i < n:
        while i < n and (byte_at(line, i) <= 32 or byte_at(line, i) == 44):
            i = i + 1
        if i >= n or byte_at(line, i) == 125:
            break
        if byte_at(line, i) != 34:
            i = i + 1
            continue
        k := sql_read_json_str(line, i)
        while i < n and byte_at(line, i) != 58:
            i = i + 1
        if i >= n:
            break
        i = i + 1
        while i < n and byte_at(line, i) <= 32:
            i = i + 1
        mut v := ""
        if i < n and byte_at(line, i) == 34:
            v = sql_read_json_str(line, i)
        elif i < n and (byte_at(line, i) == 123 or byte_at(line, i) == 91):
            open_c := byte_at(line, i)
            close_c := if open_c == 123: 125 else: 93
            vs := i
            mut depth := 1
            i = i + 1
            mut in_s := 0
            while i < n and depth > 0:
                ch := byte_at(line, i)
                if in_s == 1:
                    if ch == 92 and i + 1 < n:
                        i = i + 2
                        continue
                    if ch == 34:
                        in_s = 0
                else:
                    if ch == 34: in_s = 1
                    elif ch == open_c: depth = depth + 1
                    elif ch == close_c: depth = depth - 1
                i = i + 1
            v = substring(line, vs, i - vs)
        else:
            vs := i
            while i < n and byte_at(line, i) != 44 and byte_at(line, i) != 125 and byte_at(line, i) > 32:
                i = i + 1
            v = substring(line, vs, i - vs)
            if v == "null":
                v = ""
        list_push(keys, k)
        list_push(vals, v)

fn sql_load_jsonl(src: string) -> TableData:
    t := TableData()
    t.cols = vector[string]()
    t.rows = vector[vector[string]]()
    lines := sql_split_lines(src)
    all_keys := vector[vector[string]]()
    all_vals := vector[vector[string]]()

    mut li := 0
    while li < list_size(lines):
        ln := str_trim(lines[(li)])
        if ln != "" and byte_at(ln, 0) == 123:
            ks := vector[string]()
            vs := vector[string]()
            sql_parse_json_obj(ln, ks, vs)
            mut ki := 0
            while ki < list_size(ks):
                k := ks[(ki)]
                mut found := 0
                mut ci := 0
                while ci < list_size(t.cols):
                    if t.cols[(ci)] == k:
                        found = 1
                        break
                    ci = ci + 1
                if found == 0:
                    list_push(t.cols, k)
                ki = ki + 1
            list_push(all_keys, ks)
            list_push(all_vals, vs)
        li = li + 1

    ncols := list_size(t.cols)
    mut ri := 0
    while ri < list_size(all_keys):
        row := vector[string]()
        mut c := 0
        while c < ncols:
            list_push(row, "")
            c = c + 1
        ks := all_keys[(ri)]
        vs := all_vals[(ri)]
        mut ki := 0
        while ki < list_size(ks):
            k := ks[(ki)]
            c = 0
            while c < ncols:
                if t.cols[(c)] == k:
                    row[(c)] = vs[(ki)]
                    break
                c = c + 1
            ki = ki + 1
        list_push(t.rows, row)
        ri = ri + 1
    return t

fn sql_read_stdin_all() -> string:
    sb := strbuf_new(4096)
    buf := mem_alloc(4096)
    while 1 == 1:
        n := sys_posix_read(0, buf, 4096)
        if n <= 0:
            break
        strbuf_push_bytes(sb, buf, n)
    mem_free(buf)
    return strbuf_take(sb)

fn sql_read_stdin_line(&eof: int) -> string:
    one := mem_alloc(2)
    sb := strbuf_new(128)
    eof = 0
    while 1 == 1:
        n := sys_posix_read(0, one, 1)
        if n <= 0:
            if sb.len == 0:
                eof = 1
            break
        b := ptr_read_u8(one)
        if b == 10:
            break
        if b != 13:
            strbuf_push_char(sb, b)
    mem_free(one)
    return strbuf_take(sb)

fn sql_load_one_file(path: string) -> TableData:
    raw := file_read(path)
    if sql_ends_with_ci(path, ".jsonl") == 1 or sql_ends_with_ci(path, ".ndjson") == 1:
        return sql_load_jsonl(raw)
    if sql_ends_with_ci(path, ".tsv") == 1:
        return sql_load_csv(raw, 9)
    return sql_load_csv(raw, 44)

fn sql_load_source_sec(src_name: string, db_path: string, db_pass: string, &err: string) -> TableData:
    if src_name == "stdin" or src_name == "-":
        raw := sql_read_stdin_all()
        trimmed := str_trim(raw)
        if len(trimmed) > 0 and byte_at(trimmed, 0) == 123:
            return sql_load_jsonl(raw)
        return sql_load_csv(raw, 44)

    if str_contains(src_name, "*") == 1:
        mut slash := -1
        mut k := 0
        while k < len(src_name):
            if byte_at(src_name, k) == 47: slash = k
            k = k + 1
        dir := if slash >= 0: substring(src_name, 0, slash) else: "."
        pat := if slash >= 0: substring(src_name, slash + 1, len(src_name) - slash - 1) else: src_name
        psb := strbuf_new(len(pat) + 4)
        mut pk := 0
        while pk < len(pat):
            pc := byte_at(pat, pk)
            strbuf_push_char(psb, if pc == 42: 37 else: pc)
            pk = pk + 1
        like_pat := strbuf_take(psb)
        entries := fs_list_dir(dir)
        mut merged := TableData(cols=vector[string](), rows=vector[vector[string]]())
        mut found_any := 0
        mut ei := 0
        while ei < list_size(entries):
            nm := entries[(ei)]
            if nm != "." and nm != ".." and sql_like_match(nm, like_pat) == 1:
                fp := if dir == ".": nm else: dir + "/" + nm
                if fs_is_dir(fp) == 0:
                    sub := sql_load_one_file(fp)
                    if found_any == 0:
                        merged.cols = sub.cols
                        found_any = 1
                    mut ri := 0
                    while ri < list_size(sub.rows):
                        list_push(merged.rows, sub.rows[(ri)])
                        ri = ri + 1
            ei = ei + 1
        if found_any == 0:
            err = "No files matched glob: " + src_name
        return merged

    if file_exists(src_name) == 1:
        return sql_load_one_file(src_name)

    // Try .cdb database table lookup
    if db_path != "" and file_exists(db_path) == 1:
        return sql_cdb_read_table_sec(db_path, db_pass, src_name, err)

    err = "Table or file not found: " + src_name
    return TableData(cols=vector[string](), rows=vector[vector[string]]())

fn sql_load_source(src_name: string, db_path: string, &err: string) -> TableData:
    return sql_load_source_sec(src_name, db_path, "", err)

// --- Embedded .cdb Single-File Persistent Database Format ---
// Format: sections starting with "@TABLE <name>" followed by "@COLS c1\tc2..." and "@ROW v1\tv2..."
fn sql_escape_cell(s: string) -> string:
    n := len(s)
    sb := strbuf_new(n + 4)
    mut i := 0
    while i < n:
        c := byte_at(s, i)
        if c == 9: strbuf_push(sb, "\\t")
        elif c == 10: strbuf_push(sb, "\\n")
        elif c == 13: strbuf_push(sb, "\\r")
        elif c == 92: strbuf_push(sb, "\\\\")
        else: strbuf_push_char(sb, c)
        i = i + 1
    return strbuf_take(sb)

fn sql_unescape_cell(s: string) -> string:
    n := len(s)
    sb := strbuf_new(n + 4)
    mut i := 0
    while i < n:
        c := byte_at(s, i)
        if c == 92 and i + 1 < n:
            nc := byte_at(s, i + 1)
            if nc == 116: strbuf_push_char(sb, 9)
            elif nc == 110: strbuf_push_char(sb, 10)
            elif nc == 114: strbuf_push_char(sb, 13)
            else: strbuf_push_char(sb, nc)
            i = i + 2
            continue
        strbuf_push_char(sb, c)
        i = i + 1
    return strbuf_take(sb)

fn sql_split_tab_cells(line: string) -> vector[string]:
    out := vector[string]()
    n := len(line)
    mut start := 0
    mut i := 0
    while i <= n:
        if i == n or byte_at(line, i) == 9:
            list_push(out, sql_unescape_cell(substring(line, start, i - start)))
            start = i + 1
        i = i + 1
    return out

fn sql_random_bytes(n: int) -> vector[int]:
    out := vector[int]()
    fp := fopen(str_cstr("/dev/urandom"), str_cstr("rb"))
    if fp != null:
        buf := mem_alloc(n + 4)
        got := fread(buf, 1, n, fp)
        fclose(fp)
        mut i := 0
        while i < got:
            list_push(out, ptr_read_u8(ptr_add(buf, i)) & 255)
            i = i + 1
        mem_free(buf)
    mut seed := sys_time_ms() ^ (sys_mono_ms() * 1315423911)
    while list_size(out) < n:
        seed = (seed * 6364136223846793005 + 1442695040888963407)
        list_push(out, (seed >> 24) & 255)
    return out

fn sql_derive_key32(pass: string, salt16: vector[int]) -> vector[int]:
    salt_hex := bytes_to_hex(salt16)
    mut acc := sha256(salt_hex + ":" + pass)
    mut r := 0
    while r < 256:
        acc = sha256(acc + ":" + salt_hex)
        r = r + 1
    ikm := str_to_bytes(acc)
    prk := hkdf_extract(salt16, ikm)
    info := str_to_bytes("cluster-sql-cdb-v1")
    return hkdf_expand(prk, info, 32)

fn sql_cdb_parse_text(raw: string, &names: vector[string], &tables: vector[TableData]):
    lines := sql_split_lines(raw)
    mut cur_idx := -1
    mut i := 0
    while i < list_size(lines):
        ln := lines[(i)]
        if str_starts_with(ln, "@TABLE ") == 1:
            tname := str_trim(substring(ln, 7, len(ln) - 7))
            list_push(names, tname)
            list_push(tables, TableData(cols=vector[string](), rows=vector[vector[string]]()))
            cur_idx = list_size(names) - 1
        elif str_starts_with(ln, "@COLS ") == 1 and cur_idx >= 0:
            tables[(cur_idx)].cols = sql_split_tab_cells(substring(ln, 6, len(ln) - 6))
        elif str_starts_with(ln, "@PK ") == 1 and cur_idx >= 0:
            tables[(cur_idx)].pk_col = str_trim(substring(ln, 4, len(ln) - 4))
        elif str_starts_with(ln, "@AI ") == 1 and cur_idx >= 0:
            tables[(cur_idx)].auto_inc = 1
            tables[(cur_idx)].next_ai = sql_parse_x10k(str_trim(substring(ln, 4, len(ln) - 4))) / 10000
        elif str_starts_with(ln, "@ROW ") == 1 and cur_idx >= 0:
            row := sql_split_tab_cells(substring(ln, 5, len(ln) - 5))
            list_push(tables[(cur_idx)].rows, row)
        elif str_starts_with(ln, "@STATS ") == 1 and cur_idx >= 0:
            cells := sql_split_tab_cells(substring(ln, 7, len(ln) - 7))
            if list_size(cells) == 5:
                cname := cells[(0)]
                ci := sql_find_col(tables[(cur_idx)].cols, cname)
                if ci >= 0 and ci < list_size(tables[(cur_idx)].st_min):
                    tables[(cur_idx)].st_min[(ci)] = cells[(1)]
                    tables[(cur_idx)].st_max[(ci)] = cells[(2)]
                    tables[(cur_idx)].st_nulls[(ci)] = sql_parse_x10k(cells[(3)]) / 10000
                    tables[(cur_idx)].st_ndist[(ci)] = sql_parse_x10k(cells[(4)]) / 10000
        i = i + 1
    // Build the sorted PK index for every table that declares a PRIMARY KEY
    mut ti := 0
    while ti < list_size(names):
        tbl := tables[(ti)]
        if tbl.pk_col != "" and list_size(tbl.pk_keys) == 0:
            sql_pk_rebuild(tables[(ti)])
        ti = ti + 1

// Rebuild the sorted PK index (pk_keys, pk_rows) of one table from its rows.
// O(n log n); called after INSERT/DELETE (full rebuild) and after UPDATE touching the PK col.
fn sql_pk_rebuild(t: TableData):
    t.pk_keys = vector[string]()
    t.pk_rows = vector[int]()
    pk_i := sql_find_col(t.cols, t.pk_col)
    if pk_i < 0:
        return
    // Collect (key, row) pairs, then sort ascending by sql_cmp_values carrying row
    // indices along (selection sort over a copy of the working vectors)
    mut skeys := vector[string]()
    mut srows := vector[int]()
    mut ri := 0
    while ri < list_size(t.rows):
        key := if pk_i < list_size(t.rows[(ri)]): t.rows[(ri)][(pk_i)] else: ""
        if key == "":
            ri = ri + 1
            continue
        list_push(skeys, key)
        list_push(srows, ri)
        ri = ri + 1
    mut n := list_size(skeys)
    mut i := 0
    while i < n:
        mut bi := i
        mut j := i + 1
        while j < n:
            if sql_cmp_values(skeys[(j)], skeys[(bi)]) < 0:
                bi = j
            j = j + 1
        if bi != i:
            tk := skeys[(bi)]
            tr := srows[(bi)]
            skeys[(bi)] = skeys[(i)]
            srows[(bi)] = srows[(i)]
            skeys[(i)] = tk
            srows[(i)] = tr
        i = i + 1
    t.pk_keys = skeys
    t.pk_rows = srows

// Binary search for a PK value in the sorted pk_keys vector.
// Returns the row index whose pk equals the key, or -1.
fn sql_pk_lookup(t: TableData, key: string) -> int:
    mut lo := 0
    mut hi := list_size(t.pk_keys)
    while lo < hi:
        mid := (lo + hi) / 2
        c := sql_cmp_values(key, t.pk_keys[(mid)])
        if c == 0:
            return t.pk_rows[(mid)]
        if c < 0:
            hi = mid
        else:
            lo = mid + 1
    return -1

fn sql_cdb_is_encrypted(db_path: string) -> int:
    if file_exists(db_path) == 0:
        return 0
    raw := file_read(db_path)
    return if str_starts_with(raw, "#CLUSTER_DB_ENC v1 ") == 1: 1 else: 0

fn sql_cdb_load_all_sec(db_path: string, pass: string, &names: vector[string], &tables: vector[TableData], &err: string):
    if file_exists(db_path) == 0:
        return
    raw := file_read(db_path)
    if str_starts_with(raw, "#CLUSTER_DB_ENC v1 ") == 1:
        if pass == "":
            err = "Database is encrypted. Run: UNLOCK DATABASE '<password>'; or pass --password"
            return
        // Format: #CLUSTER_DB_ENC v1 <salt_hex_32> <nonce_hex_24> <ct_tag_b64>
        mut pos := 19
        while pos < len(raw) and byte_at(raw, pos) == 32: pos = pos + 1
        s0 := pos
        while pos < len(raw) and byte_at(raw, pos) != 32: pos = pos + 1
        salt_hex := substring(raw, s0, pos - s0)
        while pos < len(raw) and byte_at(raw, pos) == 32: pos = pos + 1
        n0 := pos
        while pos < len(raw) and byte_at(raw, pos) != 32: pos = pos + 1
        nonce_hex := substring(raw, n0, pos - n0)
        while pos < len(raw) and byte_at(raw, pos) == 32: pos = pos + 1
        ct_b64 := str_trim(substring(raw, pos, len(raw) - pos))
        salt16 := hex_to_bytes(salt_hex)
        nonce12 := hex_to_bytes(nonce_hex)
        if list_size(salt16) != 16 or list_size(nonce12) != 12:
            err = "Corrupted encrypted database header"
            return
        out_len_buf := mem_alloc(8)
        ct_ptr := base64_decode_ptr(ct_b64, out_len_buf)
        ct_len := ptr_read(out_len_buf)
        mem_free(out_len_buf)
        if ct_ptr == null or ct_len < 16:
            if ct_ptr != null: mem_free(ct_ptr)
            err = "Corrupted encrypted database payload"
            return
        ct_vec := vector[int]()
        mut k := 0
        while k < ct_len:
            list_push(ct_vec, ptr_read_u8(ptr_add(ct_ptr, k)) & 255)
            k = k + 1
        mem_free(ct_ptr)
        key32 := sql_derive_key32(pass, salt16)
        aad := str_to_bytes("#CLUSTER_DB_ENC v1")
        mut ok := 0
        pt_vec := chacha20_poly1305_open(key32, nonce12, aad, ct_vec, ok)
        if ok == 0:
            err = "Authentication failed: wrong password or tampered database"
            return
        plain := bytes_to_str(pt_vec)
        sql_cdb_parse_text(plain, names, tables)
        return
    sql_cdb_parse_text(raw, names, tables)

fn sql_cdb_load_all(db_path: string, &names: vector[string], &tables: vector[TableData]):
    mut err := ""
    sql_cdb_load_all_sec(db_path, "", names, tables, err)

fn sql_cdb_serialize(names: vector[string], tables: vector[TableData]) -> string:
    sb := strbuf_new(1024)
    strbuf_push(sb, "#CLUSTER_DB v1\n")
    mut ti := 0
    while ti < list_size(names):
        strbuf_push(sb, "@TABLE " + names[(ti)] + "\n")
        tbl := tables[(ti)]
        strbuf_push(sb, "@COLS ")
        mut ci := 0
        while ci < list_size(tbl.cols):
            if ci > 0: strbuf_push_char(sb, 9)
            strbuf_push(sb, sql_escape_cell(tbl.cols[(ci)]))
            ci = ci + 1
        strbuf_push_char(sb, 10)
        if tbl.pk_col != "":
            strbuf_push(sb, "@PK " + tbl.pk_col + "\n")
        if tbl.auto_inc == 1:
            strbuf_push(sb, "@AI " + to_text(tbl.next_ai) + "\n")
        mut ri := 0
        while ri < list_size(tbl.rows):
            strbuf_push(sb, "@ROW ")
            r := tbl.rows[(ri)]
            ci = 0
            while ci < list_size(r):
                if ci > 0: strbuf_push_char(sb, 9)
                strbuf_push(sb, sql_escape_cell(r[(ci)]))
                ci = ci + 1
            strbuf_push_char(sb, 10)
            ri = ri + 1
        ti = ti + 1
    return strbuf_take(sb)

fn sql_cdb_save_all_sec(db_path: string, pass: string, names: vector[string], tables: vector[TableData]) -> int:
    plain := sql_cdb_serialize(names, tables)
    if pass == "":
        return file_write(db_path, plain)
    salt16 := sql_random_bytes(16)
    nonce12 := sql_random_bytes(12)
    key32 := sql_derive_key32(pass, salt16)
    aad := str_to_bytes("#CLUSTER_DB_ENC v1")
    pt := str_to_bytes(plain)
    ct_tag := chacha20_poly1305_seal(key32, nonce12, aad, pt)
    n_ct := list_size(ct_tag)
    cbuf := mem_alloc(n_ct + 4)
    mut i := 0
    while i < n_ct:
        ptr_write_u8(ptr_add(cbuf, i), ct_tag[(i)] & 255)
        i = i + 1
    b64 := base64_encode_ptr(cbuf, n_ct)
    mem_free(cbuf)
    enc_line := "#CLUSTER_DB_ENC v1 " + bytes_to_hex(salt16) + " " + bytes_to_hex(nonce12) + " " + b64 + "\n"
    return file_write(db_path, enc_line)

fn sql_cdb_save_all(db_path: string, names: vector[string], tables: vector[TableData]) -> int:
    return sql_cdb_save_all_sec(db_path, "", names, tables)

fn sql_cdb_read_table_sec(db_path: string, pass: string, table_name: string, &err: string) -> TableData:
    names := vector[string]()
    tables := vector[TableData]()
    sql_cdb_load_all_sec(db_path, pass, names, tables, err)
    if err != "":
        return TableData(cols=vector[string](), rows=vector[vector[string]]())
    target := sql_str_lower(table_name)
    mut i := 0
    while i < list_size(names):
        if sql_str_lower(names[(i)]) == target:
            return tables[(i)]
        i = i + 1
    err = "Table not found in database: " + table_name
    return TableData(cols=vector[string](), rows=vector[vector[string]]())

fn sql_cdb_read_table(db_path: string, table_name: string, &err: string) -> TableData:
    return sql_cdb_read_table_sec(db_path, "", table_name, err)

// --- AI / Vector / JSON Helpers ---
fn sql_isqrt(n: int) -> int:
    if n <= 0:
        return 0
    mut x := n
    mut y := (x + 1) / 2
    while y < x:
        x = y
        y = (x + n / x) / 2
    return x

fn sql_parse_vec_x10k(s: string) -> vector[int]:
    out := vector[int]()
    n := len(s)
    mut i := 0
    while i < n:
        c := byte_at(s, i)
        if c == 91 or c == 93 or c == 44 or c <= 32:
            i = i + 1
            continue
        s0 := i
        while i < n and byte_at(s, i) != 44 and byte_at(s, i) != 93 and byte_at(s, i) > 32:
            i = i + 1
        tok := substring(s, s0, i - s0)
        if sql_is_numeric(tok) == 1:
            list_push(out, sql_parse_x10k(tok))
    return out

fn sql_dot_prod(a_s: string, b_s: string) -> string:
    a := sql_parse_vec_x10k(a_s)
    b := sql_parse_vec_x10k(b_s)
    n := if list_size(a) < list_size(b): list_size(a) else: list_size(b)
    if n == 0:
        return "0"
    mut sum := 0
    mut i := 0
    while i < n:
        sum = sum + (a[(i)] * b[(i)]) / 10000
        i = i + 1
    return sql_fmt_x10k(sum)

fn sql_l2_dist(a_s: string, b_s: string) -> string:
    a := sql_parse_vec_x10k(a_s)
    b := sql_parse_vec_x10k(b_s)
    n := if list_size(a) < list_size(b): list_size(a) else: list_size(b)
    if n == 0:
        return "0"
    mut sum_sq := 0
    mut i := 0
    while i < n:
        d := (a[(i)] - b[(i)]) / 100
        sum_sq = sum_sq + d * d
        i = i + 1
    // sum_sq is scaled by 100^2 = 10000; isqrt(sum_sq * 10000) is scaled by 10000
    return sql_fmt_x10k(sql_isqrt(sum_sq * 10000))

fn sql_cosine_sim(a_s: string, b_s: string) -> string:
    a := sql_parse_vec_x10k(a_s)
    b := sql_parse_vec_x10k(b_s)
    n := if list_size(a) < list_size(b): list_size(a) else: list_size(b)
    if n == 0:
        return "0"
    mut dot := 0
    mut na := 0
    mut nb := 0
    mut i := 0
    while i < n:
        va := a[(i)] / 10
        vb := b[(i)] / 10
        dot = dot + va * vb
        na = na + va * va
        nb = nb + vb * vb
        i = i + 1
    denom := sql_isqrt(na) * sql_isqrt(nb)
    if denom <= 0:
        return "0"
    return sql_fmt_x10k((dot * 10000) / denom)

fn sql_token_count(s: string) -> int:
    n := len(s)
    if n == 0:
        return 0
    mut words := 0
    mut in_w := 0
    mut i := 0
    while i < n:
        c := byte_at(s, i)
        if c <= 32:
            in_w = 0
        else:
            if in_w == 0:
                words = words + 1
                in_w = 1
        i = i + 1
    by_char := (n + 3) / 4
    by_word := (words * 13 + 9) / 10
    return if by_word > by_char: by_word else: by_char

fn sql_json_extract(json_str: string, path: string) -> string:
    mut p := str_trim(path)
    if str_starts_with(p, "$.") == 1:
        p = substring(p, 2, len(p) - 2)
    elif str_starts_with(p, "$") == 1:
        p = substring(p, 1, len(p) - 1)
    if p == "":
        return json_str
    // Traverse dot-separated keys (e.g. user.city)
    mut cur := json_str
    mut start := 0
    mut i := 0
    while i <= len(p):
        if i == len(p) or byte_at(p, i) == 46:
            key := substring(p, start, i - start)
            start = i + 1
            if key != "":
                ks := vector[string]()
                vs := vector[string]()
                sql_parse_json_obj(cur, ks, vs)
                mut found := ""
                mut k := 0
                while k < list_size(ks):
                    if ks[(k)] == key:
                        found = vs[(k)]
                        break
                    k = k + 1
                if found == "":
                    return ""
                cur = found
        i = i + 1
    return cur

// --- JSON array-of-arrays parsing (used by PUT /table/<name> row upserts) ---
// Unquote/unescape one JSON scalar cell: "text" -> text, null -> "", numbers stay textual
fn sql_json_cell_val(s: string) -> string:
    t := str_trim(s)
    if len(t) > 0 and byte_at(t, 0) == 34:
        mut p := 0
        return sql_read_json_str(t, p)
    if t == "null":
        return ""
    return t

// Parse one JSON row element ([a, b, ...]) into cells; scalars become 1-cell rows
fn sql_parse_json_row(elem: string) -> vector[string]:
    out := vector[string]()
    n := len(elem)
    mut i := 0
    while i < n and byte_at(elem, i) != 91:
        i = i + 1
    if i >= n:
        list_push(out, sql_json_cell_val(elem))
        return out
    i = i + 1
    mut depth := 0
    mut in_s := 0
    mut cell_start := i
    while i < n:
        c := byte_at(elem, i)
        if in_s == 1:
            if c == 92:
                i = i + 2
                continue
            if c == 34:
                in_s = 0
        else:
            if c == 34:
                in_s = 1
            elif c == 91 or c == 123:
                depth = depth + 1
            elif c == 93 or c == 125:
                if depth == 0:
                    cell := str_trim(substring(elem, cell_start, i - cell_start))
                    list_push(out, sql_json_cell_val(cell))
                    return out
                depth = depth - 1
            elif c == 44 and depth == 0:
                cell := str_trim(substring(elem, cell_start, i - cell_start))
                list_push(out, sql_json_cell_val(cell))
                cell_start = i + 1
        i = i + 1
    return out

// Parse a JSON array of arrays: [[v1, v2], [v3, v4]] -> vector[vector[string]]
fn sql_parse_json_rows(s: string) -> vector[vector[string]]:
    out := vector[vector[string]]()
    n := len(s)
    mut i := 0
    while i < n and byte_at(s, i) != 91:
        i = i + 1
    if i >= n:
        return out
    i = i + 1
    mut depth := 0
    mut in_s := 0
    mut elem_start := i
    while i < n:
        c := byte_at(s, i)
        if in_s == 1:
            if c == 92:
                i = i + 2
                continue
            if c == 34:
                in_s = 0
        else:
            if c == 34:
                in_s = 1
            elif c == 91 or c == 123:
                depth = depth + 1
            elif c == 93 or c == 125:
                if depth == 0:
                    elem := str_trim(substring(s, elem_start, i - elem_start))
                    if elem != "":
                        list_push(out, sql_parse_json_row(elem))
                    return out
                depth = depth - 1
            elif c == 44 and depth == 0:
                elem := str_trim(substring(s, elem_start, i - elem_start))
                if elem != "":
                    list_push(out, sql_parse_json_row(elem))
                elem_start = i + 1
        i = i + 1
    return out

// Parse a flat JSON array of scalars: ["a", "b", 3] -> ["a", "b", "3"]
fn sql_parse_json_scalars(s: string) -> vector[string]:
    out := vector[string]()
    n := len(s)
    mut i := 0
    while i < n and byte_at(s, i) != 91:
        i = i + 1
    if i >= n:
        return out
    i = i + 1
    mut depth := 0
    mut in_s := 0
    mut elem_start := i
    while i < n:
        c := byte_at(s, i)
        if in_s == 1:
            if c == 92:
                i = i + 2
                continue
            if c == 34:
                in_s = 0
        else:
            if c == 34:
                in_s = 1
            elif c == 91 or c == 123:
                depth = depth + 1
            elif c == 93 or c == 125:
                if depth == 0:
                    cell := str_trim(substring(s, elem_start, i - elem_start))
                    if cell != "":
                        list_push(out, sql_json_cell_val(cell))
                    return out
                depth = depth - 1
            elif c == 44 and depth == 0:
                cell := str_trim(substring(s, elem_start, i - elem_start))
                if cell != "":
                    list_push(out, sql_json_cell_val(cell))
                elem_start = i + 1
        i = i + 1
    return out
