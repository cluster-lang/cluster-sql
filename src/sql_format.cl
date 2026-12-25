// Output Formatters for cluster-sql (table, csv, tsv, json, jsonl, md).

import std.strings
import std.strbuf
import src.sql_util

fn fmt_json_escape(s: string) -> string:
    n := len(s)
    sb := strbuf_new(n + 8)
    mut i := 0
    while i < n:
        c := byte_at(s, i)
        if c == 34: strbuf_push(sb, "\\\"")
        elif c == 92: strbuf_push(sb, "\\\\")
        elif c == 10: strbuf_push(sb, "\\n")
        elif c == 13: strbuf_push(sb, "\\r")
        elif c == 9: strbuf_push(sb, "\\t")
        else: strbuf_push_char(sb, c)
        i = i + 1
    return strbuf_take(sb)

fn fmt_csv_cell(s: string, delim: int) -> string:
    mut need_q := 0
    mut i := 0
    while i < len(s):
        c := byte_at(s, i)
        if c == delim or c == 34 or c == 10 or c == 13:
            need_q = 1
            break
        i = i + 1
    if need_q == 0:
        return s
    sb := strbuf_new(len(s) + 4)
    strbuf_push_char(sb, 34)
    i = 0
    while i < len(s):
        c := byte_at(s, i)
        if c == 34:
            strbuf_push(sb, "\"\"")
        else:
            strbuf_push_char(sb, c)
        i = i + 1
    strbuf_push_char(sb, 34)
    return strbuf_take(sb)

fn fmt_pad_right(s: string, width: int) -> string:
    mut out := s
    while len(out) < width:
        out = out + " "
    return out

fn fmt_render_table(t: TableData, format: string, json_pretty: int) -> string:
    ncols := list_size(t.cols)
    nrows := list_size(t.rows)
    if ncols == 0:
        return ""

    sb := strbuf_new(512)
    if format == "csv" or format == "tsv":
        delim := if format == "tsv": 9 else: 44
        mut c := 0
        while c < ncols:
            if c > 0: strbuf_push_char(sb, delim)
            strbuf_push(sb, fmt_csv_cell(t.cols[(c)], delim))
            c = c + 1
        strbuf_push_char(sb, 10)
        mut r := 0
        while r < nrows:
            row := t.rows[(r)]
            c = 0
            while c < ncols:
                if c > 0: strbuf_push_char(sb, delim)
                strbuf_push(sb, fmt_csv_cell(row[(c)], delim))
                c = c + 1
            strbuf_push_char(sb, 10)
            r = r + 1
    elif format == "json" or format == "jsonl":
        if format == "json":
            strbuf_push(sb, "[\n")
        mut r := 0
        while r < nrows:
            row := t.rows[(r)]
            if format == "json" and json_pretty == 1:
                // Indented: one key per line, 4-space key indent
                strbuf_push(sb, "  {\n")
                mut c := 0
                while c < ncols:
                    strbuf_push(sb, "    \"" + fmt_json_escape(t.cols[(c)]) + "\": ")
                    v := row[(c)]
                    if sql_is_numeric(v) == 1:
                        strbuf_push(sb, str_trim(v))
                    else:
                        strbuf_push(sb, "\"" + fmt_json_escape(v) + "\"")
                    if c + 1 < ncols:
                        strbuf_push_char(sb, 44)
                    strbuf_push_char(sb, 10)
                    c = c + 1
                strbuf_push(sb, "  }")
            else:
                if format == "json": strbuf_push(sb, "  ")
                strbuf_push_char(sb, 123)
                mut c := 0
                while c < ncols:
                    if c > 0: strbuf_push_char(sb, 44)
                    strbuf_push(sb, "\"" + fmt_json_escape(t.cols[(c)]) + "\":")
                    v := row[(c)]
                    if sql_is_numeric(v) == 1:
                        strbuf_push(sb, str_trim(v))
                    else:
                        strbuf_push(sb, "\"" + fmt_json_escape(v) + "\"")
                    c = c + 1
                strbuf_push_char(sb, 125)
            if format == "json" and r + 1 < nrows:
                strbuf_push_char(sb, 44)
            strbuf_push_char(sb, 10)
            r = r + 1
        if format == "json":
            strbuf_push(sb, "]\n")
    elif format == "md":
        strbuf_push(sb, "| ")
        mut c := 0
        while c < ncols:
            if c > 0: strbuf_push(sb, " | ")
            strbuf_push(sb, t.cols[(c)])
            c = c + 1
        strbuf_push(sb, " |\n| ")
        c = 0
        while c < ncols:
            if c > 0: strbuf_push(sb, " | ")
            strbuf_push(sb, "---")
            c = c + 1
        strbuf_push(sb, " |\n")
        mut r := 0
        while r < nrows:
            row := t.rows[(r)]
            strbuf_push(sb, "| ")
            c = 0
            while c < ncols:
                if c > 0: strbuf_push(sb, " | ")
                strbuf_push(sb, row[(c)])
                c = c + 1
            strbuf_push(sb, " |\n")
            r = r + 1
    else:
        // Aligned ASCII table
        widths := vector[int]()
        mut c := 0
        while c < ncols:
            list_push(widths, len(t.cols[(c)]))
            c = c + 1
        mut r := 0
        while r < nrows:
            row := t.rows[(r)]
            c = 0
            while c < ncols:
                if len(row[(c)]) > widths[(c)]:
                    widths[(c)] = len(row[(c)])
                c = c + 1
            r = r + 1

        mut border := "+"
        c = 0
        while c < ncols:
            mut k := 0
            border = border + "-"
            while k < widths[(c)]:
                border = border + "-"
                k = k + 1
            border = border + "-+"
            c = c + 1

        strbuf_push(sb, border + "\n|")
        c = 0
        while c < ncols:
            strbuf_push(sb, " " + fmt_pad_right(t.cols[(c)], widths[(c)]) + " |")
            c = c + 1
        strbuf_push(sb, "\n" + border + "\n")
        r = 0
        while r < nrows:
            row := t.rows[(r)]
            strbuf_push(sb, "|")
            c = 0
            while c < ncols:
                strbuf_push(sb, " " + fmt_pad_right(row[(c)], widths[(c)]) + " |")
                c = c + 1
            strbuf_push_char(sb, 10)
            r = r + 1
        strbuf_push(sb, border + "\n")

    return strbuf_take(sb)
