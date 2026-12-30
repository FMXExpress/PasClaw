#!/usr/bin/env python3
"""PasClaw's own HTTP client speaks HTTP/1.1 (PasClaw.Providers.HTTP).

Indy's TIdHTTP sends a POST or a PUT as HTTP/1.0 unless told to keep the
protocol, and a server that requires 1.1 refuses that: api.anthropic.com
answers 426 Upgrade Required. A local server records what the client sends
and answers the way real APIs do:

  - POST, PUT and GET each go out as HTTP/1.1 with a Host header, and a
    body goes with a Content-Length that matches it;
  - a chunked answer (what a streamed reply comes as) is read whole, both
    into a string and into a stream;
  - a server that insists on 1.1 (answers 426 to anything else) is
    answered: the request is 1.1, so it gets its 200.

usage: http11_tests.py <http11_client binary>
"""
import socket
import subprocess
import sys
import threading

CLIENT = sys.argv[1]
SEEN = []


def fail(msg):
    print("FAIL: " + msg)
    sys.exit(1)


def ok(msg):
    print("  ok: " + msg)


def read_request(conn):
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = conn.recv(65536)
        if not chunk:
            return None
        data += chunk
    head, rest = data.split(b"\r\n\r\n", 1)
    lines = head.decode("latin-1").split("\r\n")
    headers = {}
    for line in lines[1:]:
        k, _, v = line.partition(":")
        headers[k.strip().lower()] = v.strip()
    n = int(headers.get("content-length", "0") or 0)
    while len(rest) < n:
        chunk = conn.recv(65536)
        if not chunk:
            break
        rest += chunk
    return lines[0], headers, rest


def chunked(parts):
    out = b""
    for p in parts:
        out += b"%x\r\n" % len(p) + p + b"\r\n"
    return out + b"0\r\n\r\n"


def serve(sock):
    while True:
        try:
            conn, _ = sock.accept()
        except OSError:
            return
        with conn:
            req = read_request(conn)
            if req is None:
                continue
            line, headers, body = req
            SEEN.append((line, headers, body))
            if not line.endswith("HTTP/1.1"):
                msg = b'{"error":"upgrade required"}'
                conn.sendall(b"HTTP/1.1 426 Upgrade Required\r\nContent-Type: application/json\r\n"
                             b"Upgrade: HTTP/1.1\r\nConnection: close\r\nContent-Length: %d\r\n\r\n"
                             % len(msg) + msg)
                continue
            if "/sse" in line:
                payload = chunked([b"event: a\ndata: {\"n\":1}\n\n", b"event: b\ndata: {\"n\":2}\n\n"])
                ctype = b"text/event-stream"
            else:
                payload = chunked([b'{"ok":', b'true,"echo":', body or b'null', b"}"])
                ctype = b"application/json"
            conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: " + ctype +
                         b"\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" + payload)


def run(*args):
    p = subprocess.run([CLIENT] + list(args), capture_output=True, text=True, timeout=60)
    out = {}
    for line in p.stdout.splitlines():
        k, _, v = line.partition("=")
        out[k] = v
    return out


def main():
    sock = socket.socket()
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind(("127.0.0.1", 0))
    sock.listen(8)
    port = sock.getsockname()[1]
    threading.Thread(target=serve, args=(sock,), daemon=True).start()
    base = "http://127.0.0.1:%d" % port
    body = '{"model":"m","messages":[{"role":"user","content":"h\u00e9"}]}'

    for mode, path in (("post", "/v1/messages"), ("put", "/v1/thing"), ("get", "/v1/models")):
        del SEEN[:]
        args = [mode, base + path] + ([body] if mode != "get" else [])
        out = run(*args)
        if not SEEN:
            fail("%s: the server saw no request: %r" % (mode, out))
        line, headers, got = SEEN[-1]
        want = "%s %s HTTP/1.1" % (mode.upper(), path)
        if line != want:
            fail("%s goes as HTTP/1.1: got request line %r, want %r" % (mode, line, want))
        if headers.get("host") != "127.0.0.1:%d" % port:
            fail("%s carries Host: %r" % (mode, headers.get("host")))
        if mode != "get":
            if int(headers.get("content-length", "-1")) != len(got) or got.decode("utf-8") != body:
                fail("%s body framed by its Content-Length: %r %r" % (mode, headers.get("content-length"), got))
        if out.get("status") != "200":
            fail("%s answered 200 (a 1.1-only server would say 426): %r" % (mode, out))
        if mode != "get" and '"ok":true' not in out.get("body", ""):
            fail("%s: the chunked answer is read whole: %r" % (mode, out.get("body")))
        ok("%s: %s, Host, Content-Length; the chunked 200 read whole" % (mode.upper(), want))

    del SEEN[:]
    out = run("stream", base + "/v1/sse", body)
    line = SEEN[-1][0] if SEEN else ""
    if line != "POST /v1/sse HTTP/1.1":
        fail("a streamed POST goes as HTTP/1.1: %r" % line)
    if out.get("status") != "200" or 'data: {"n":2}' not in out.get("body", ""):
        fail("a chunked event stream is read whole into the stream: %r" % out)
    ok("streamed POST: HTTP/1.1, the chunked event stream read whole")
    sock.close()
    print("http11_tests: OK")


main()
