// Embedded HTTP+JSON SQL Server (--serve <port>) for AI models, Python, Node & curl.

import std.net
import std.strings
import std.sysutil
import src.sql_util
import src.sql_parser
import src.sql_exec
import src.sql_format

fn sql_http_reply(fd: int, status: int, status_txt: string, body: string):
    resp := "HTTP/1.1 " + to_text(status) + " " + status_txt + "\r\nContent-Type: application/json\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: " + to_text(len(body)) + "\r\nConnection: close\r\n\r\n" + body
    tcp_write(fd, resp)

fn sql_http_extract_body(req: string) -> string:
    mut i := 0
    n := len(req)
    while i + 3 < n:
        if byte_at(req, i) == 13 and byte_at(req, i + 1) == 10 and byte_at(req, i + 2) == 13 and byte_at(req, i + 3) == 10:
            return str_trim(substring(req, i + 4, n - i - 4))
        i = i + 1
    return ""

fn sql_http_extract_sql(body: string) -> string:
    t := str_trim(body)
    if len(t) > 0 and byte_at(t, 0) == 123:
        ks := vector[string]()
        vs := vector[string]()
        sql_parse_json_obj(t, ks, vs)
        mut i := 0
        while i < list_size(ks):
            if ks[(i)] == "sql" or ks[(i)] == "query":
                return vs[(i)]
            i = i + 1
        return ""
    return t

fn sql_run_http_server(port: int, initial_db: string, initial_pass: string, quiet: int) -> int:
    lfd := tcp_listen(port)
    if lfd < 0:
        put "Error: failed to bind HTTP server on port " + to_text(port)
        return 1
    mut db_path := initial_db
    mut db_pass := initial_pass
    if quiet == 0:
        put "cluster-sql HTTP+JSON server listening on http://127.0.0.1:" + to_text(port) + " (POST /query, GET /tables, GET /health)"

    while 1 == 1:
        cfd := tcp_accept(lfd)
        if cfd < 0:
            continue
        req := tcp_read(cfd, 65536)
        if len(req) == 0:
            tcp_close(cfd)
            continue

        mut sp1 := -1
        mut sp2 := -1
        mut k := 0
        while k < len(req) and byte_at(req, k) != 10 and byte_at(req, k) != 13:
            if byte_at(req, k) == 32:
                if sp1 < 0:
                    sp1 = k
                elif sp2 < 0:
                    sp2 = k
                    break
            k = k + 1
        method := if sp1 > 0: substring(req, 0, sp1) else: "GET"
        path := if sp1 >= 0 and sp2 > sp1: substring(req, sp1 + 1, sp2 - sp1 - 1) else: "/"

        if method == "OPTIONS":
            tcp_write(cfd, "HTTP/1.1 204 No Content\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\nAccess-Control-Allow-Headers: Content-Type\r\nConnection: close\r\n\r\n")
            tcp_close(cfd)
            continue

        if path == "/health":
            sql_http_reply(cfd, 200, "OK", "{\"ok\":true,\"service\":\"cluster-sql\"}\n")
            tcp_close(cfd)
            continue

        if path == "/tables":
            q := sql_parse("SHOW TABLES")
            res := sql_execute_sec(q, db_path, db_pass)
            if res.ok == 0:
                sql_http_reply(cfd, 400, "Bad Request", "{\"ok\":false,\"error\":\"" + fmt_json_escape(res.error) + "\"}\n")
            else:
                sql_http_reply(cfd, 200, "OK", "{\"ok\":true,\"rows\":" + fmt_render_table(res.table, "json") + "}\n")
            tcp_close(cfd)
            continue

        if path == "/query" and method == "POST":
            mut body := sql_http_extract_body(req)
            if body == "":
                body = str_trim(tcp_read(cfd, 65536))
            sql_txt := sql_http_extract_sql(body)
            if sql_txt == "":
                sql_http_reply(cfd, 400, "Bad Request", "{\"ok\":false,\"error\":\"Empty SQL query\"}\n")
                tcp_close(cfd)
                continue
            t0 := sys_mono_ms()
            stmts := sql_split_statements(sql_txt)
            mut last_json := "{\"ok\":true}"
            mut ok_all := 1
            mut err_msg := ""
            mut si := 0
            while si < list_size(stmts):
                q := sql_parse(stmts[(si)])
                res := sql_execute_sec(q, db_path, db_pass)
                if res.ok == 0:
                    ok_all = 0
                    err_msg = res.error
                    break
                if q.stmt == "CREATE_DB" or q.stmt == "USE_DB": db_path = sql_norm_db_path(q.table_name)
                elif q.stmt == "ENCRYPT_DB" or q.stmt == "UNLOCK_DB": db_pass = q.table_name
                elif q.stmt == "DECRYPT_DB": db_pass = ""
                if res.message != "":
                    last_json = "{\"ok\":true,\"message\":\"" + fmt_json_escape(res.message) + "\",\"affected\":" + to_text(res.affected) + "}"
                else:
                    last_json = "{\"ok\":true,\"affected\":" + to_text(list_size(res.table.rows)) + ",\"rows\":" + fmt_render_table(res.table, "json") + "}"
                si = si + 1
            dt := sys_mono_ms() - t0
            if ok_all == 0:
                sql_http_reply(cfd, 400, "Bad Request", "{\"ok\":false,\"error\":\"" + fmt_json_escape(err_msg) + "\",\"elapsed_ms\":" + to_text(dt) + "}\n")
            else:
                sql_http_reply(cfd, 200, "OK", last_json + "\n")
            tcp_close(cfd)
            continue

        sql_http_reply(cfd, 404, "Not Found", "{\"ok\":false,\"error\":\"Unknown endpoint (use POST /query, GET /tables, GET /health)\"}\n")
        tcp_close(cfd)
    return 0
