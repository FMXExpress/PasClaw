#!/usr/bin/env python3
"""The TLS backends of a Linux FPC build (PasClaw.Net.TLS), end to end.

Usage: tls_chain_tests.py <tls_chain_client> <build dir>

A CA made for the run (openssl), a certificate for localhost it signed,
and an HTTPS server on 127.0.0.1 with it. tls_chain_client (one process
per case: the backend is chosen once per process) asks it through
PasClaw.Providers.HTTP with PASCLAW_TLS set to each backend:

  - openssl3 (TaurusTLS) and curl: a GET, a POST whose SSE reply arrives
    in pieces as the server writes them, a redirect followed past the
    caller's guard -- with the CA trusted (PASCLAW_CA_FILE); refused
    without it, and with PASCLAW_TLS_INSECURE=1 accepted again;
  - openssl10 (Indy's handler on the 1.0.2 pair `make openssl-1.0` puts
    in the build directory; skipped without it): a GET, unchecked as
    before;
  - the default order picks openssl3 here, also with the 1.0.2 pair's
    unversioned libssl.so / libcrypto.so first on the library path (as
    next to a release binary);
  - a first backend that cannot load (an unknown name, openssl10 with
    nothing in PASCLAW_OPENSSL_DIR) falls through to the next;
  - Indy's own connections (relay, agent --attach, email) through
    NewTLSClientIOHandler -- a TIdHTTP with it, and agent --attach's
    client (TPasClawClient): TaurusTLS; and the help message when only
    libcurl loads;
  - memory provision's downloads (PasClaw.Net.Download and LocalVector's
    TModelDownloader), on openssl3 and curl: a whole file is saved; a 200
    whose body is cut off fails and leaves no file.
"""

import ctypes
import http.server
import os
import shutil
import socket
import socketserver
import ssl
import subprocess
import sys
import tempfile
import threading
import time

FILE_BODY = bytes((i * 7 + 3) % 256 for i in range(200000))
VOCAB = b'[PAD]\n[UNK]\n[CLS]\n[SEP]\nhello\n'


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *a):
        pass

    def send_body(self, code, body, ctype='text/plain'):
        self.send_response(code)
        self.send_header('Content-Type', ctype)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def cut(self):
        # A 200 promising more than it sends: the connection closes early.
        self.send_response(200)
        self.send_header('Content-Type', 'application/octet-stream')
        self.send_header('Content-Length', '100000')
        self.end_headers()
        self.wfile.write(b'x' * 1000)
        self.wfile.flush()
        self.close_connection = True

    def do_GET(self):
        p = self.path
        if p == '/hello':
            self.send_body(200, b'hello over ' + self.connection.version().encode())
        elif p == '/v1/health':
            self.send_body(200, b'{"status":"ok","version":"' +
                           self.connection.version().encode() + b'"}', 'application/json')
        elif p == '/redirect':
            self.send_response(302)
            self.send_header('Location', '/hello')
            self.send_header('Content-Length', '0')
            self.end_headers()
        elif p == '/file':
            self.send_body(200, FILE_BODY, 'application/octet-stream')
        elif p == '/cut':
            self.cut()
        elif p.endswith('/vocab.txt'):
            self.send_body(200, VOCAB)
        elif p.endswith('/model.onnx'):
            self.cut()
        else:
            self.send_body(404, b'no such thing')

    def do_POST(self):
        n = int(self.headers.get('Content-Length') or 0)
        self.rfile.read(n)
        if self.path != '/stream':
            self.send_body(404, b'no such thing')
            return
        # An SSE reply in two pieces with a pause between: a client that
        # streams sees the first before the second exists.
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.send_header('Connection', 'close')
        self.end_headers()
        self.wfile.write(b'data: one\n\n')
        self.wfile.flush()
        time.sleep(0.8)
        self.wfile.write(b'data: two\n\n')
        self.wfile.flush()
        self.close_connection = True


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


def openssl(cwd, *argv):
    r = subprocess.run(['openssl'] + list(argv), cwd=cwd, capture_output=True, text=True)
    if r.returncode != 0:
        print(r.stderr)
        print('FAIL: openssl ' + ' '.join(argv))
        sys.exit(1)


def start_connect_proxy(target_port=None):
    """An HTTP proxy that accepts every CONNECT with "200 Connection
    established". With target_port it tunnels to that port on this machine
    whatever host was asked for; without, it answers with bytes that are not
    TLS, so the handshake with the origin behind it fails. Returns its port."""
    def pump(a, b):
        try:
            while True:
                chunk = a.recv(65536)
                if not chunk:
                    break
                b.sendall(chunk)
        except OSError:
            pass
        finally:
            try:
                b.shutdown(socket.SHUT_WR)
            except OSError:
                pass

    class Tunnel(socketserver.BaseRequestHandler):
        def handle(self):
            data = b''
            while b'\r\n\r\n' not in data:
                chunk = self.request.recv(4096)
                if not chunk:
                    return
                data += chunk
            self.request.sendall(b'HTTP/1.1 200 Connection established\r\n\r\n')
            if target_port is None:
                self.request.sendall(b'this is not TLS\r\n' * 8)
                return
            upstream = socket.create_connection(('127.0.0.1', target_port))
            back = threading.Thread(target=pump, args=(upstream, self.request), daemon=True)
            back.start()
            pump(self.request, upstream)
            back.join(30)
            upstream.close()
    proxy = socketserver.ThreadingTCPServer(('127.0.0.1', 0), Tunnel)
    proxy.daemon_threads = True
    threading.Thread(target=proxy.serve_forever, daemon=True).start()
    return proxy.server_address[1]


def make_ca_and_server(work):
    with open(os.path.join(work, 'server.ext'), 'w') as f:
        f.write('subjectAltName=DNS:localhost,IP:127.0.0.1\n'
                'basicConstraints=CA:FALSE\n'
                'keyUsage=digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\n')
    openssl(work, 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '2',
            '-subj', '/CN=PasClaw TLS chain test CA',
            '-addext', 'basicConstraints=critical,CA:TRUE',
            '-addext', 'keyUsage=critical,keyCertSign,cRLSign',
            '-keyout', 'ca.key', '-out', 'ca.pem')
    openssl(work, 'req', '-newkey', 'rsa:2048', '-nodes', '-subj', '/CN=localhost',
            '-keyout', 'server.key', '-out', 'server.csr')
    openssl(work, 'x509', '-req', '-in', 'server.csr', '-CA', 'ca.pem', '-CAkey', 'ca.key',
            '-CAcreateserial', '-days', '2', '-extfile', 'server.ext', '-out', 'server.pem')
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(os.path.join(work, 'server.pem'), os.path.join(work, 'server.key'))
    server = Server(('127.0.0.1', 0), Handler)
    server.socket = context.wrap_socket(server.socket, server_side=True)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return os.path.join(work, 'ca.pem'), server


failures = []


def system_has(*names):
    """Whether this machine's dynamic loader finds one of the libraries --
    asked without PasClaw, so a backend PasClaw fails to load while the
    library is there is a failure, not a skip."""
    for n in names:
        try:
            ctypes.CDLL(n)
            return True
        except OSError:
            pass
    return False


def check(name, ok, detail=''):
    if ok:
        print('  ok   ' + name)
    else:
        print('  FAIL ' + name + (('\n         ' + detail) if detail else ''))
        failures.append(name)


def main():
    if len(sys.argv) != 3:
        print(__doc__)
        sys.exit(2)
    client, build = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
    if not shutil.which('openssl'):
        print('  skip: test-tls-chain needs the openssl command')
        return
    work = tempfile.mkdtemp(prefix='pasclaw-tls-chain-')
    try:
        ca, server = make_ca_and_server(work)
        proxy_port = start_connect_proxy()
        tunnel_port = start_connect_proxy(server.server_address[1])
        base = 'https://localhost:%d' % server.server_address[1]
        empty = os.path.join(work, 'empty')
        os.makedirs(empty)

        # Nothing of this machine's own TLS setup may decide a case.
        clean = {k: v for k, v in os.environ.items()
                 if k not in ('SSL_CERT_FILE', 'SSL_CERT_DIR', 'PASCLAW_CA_FILE', 'PASCLAW_TLS',
                              'PASCLAW_TLS_INSECURE', 'PASCLAW_OPENSSL_DIR', 'LD_LIBRARY_PATH',
                              'HTTPS_PROXY', 'https_proxy', 'HTTP_PROXY', 'http_proxy',
                              'NO_PROXY', 'no_proxy', 'ALL_PROXY', 'all_proxy')}
        # Nor the 1.0.2 pair `make openssl-1.0` may have put next to the
        # client (the openssl10 cases name it): a case that asks for
        # openssl3 or curl must not pass on 1.0.2.
        clean['PASCLAW_OPENSSL_DIR'] = empty

        def run(env, *cmds):
            e = dict(clean)
            e.update(env)
            r = subprocess.run([client] + list(cmds), env=e, capture_output=True, text=True,
                               timeout=120)
            return r.stdout + r.stderr

        def line(out, tag):
            for l in out.splitlines():
                if l.startswith(tag + ' ') or l == tag:
                    return l
            return ''

        trusted = {'PASCLAW_CA_FILE': ca}
        full = ['backend', 'get', base + '/hello', 'stream', base + '/stream',
                'redirect', base + '/redirect']

        have = {'openssl3': system_has('libcrypto.so.3', 'libcrypto.so.4'),
                'curl': system_has('libcurl.so.4', 'libcurl-gnutls.so.4')}
        for backend in ('openssl3', 'curl'):
            print(backend + ':')
            if not have[backend]:
                print('  skip: this machine has no ' +
                      {'openssl3': 'OpenSSL 3 or 4', 'curl': 'libcurl'}[backend])
                continue
            out = run(dict(trusted, PASCLAW_TLS=backend), *full)
            check(backend + ': chosen', line(out, 'BACKEND').startswith('BACKEND ' + backend), out)
            check(backend + ': GET with the CA trusted (TLS 1.3)',
                  line(out, 'GET') == 'GET 200 hello over TLSv1.3', out)
            st = line(out, 'STREAM').split()
            streamed = (len(st) >= 4 and st[1] == '200' and int(st[2][7:]) >= 2
                        and int(st[3][4:]) >= 400 and 'data: two' in out)
            check(backend + ': a streamed POST arrives as it is written', streamed, out)
            check(backend + ': a redirect is followed past the guard',
                  line(out, 'REDIRECT').startswith('REDIRECT 200 hops=1 hello over'), out)

            out = run({'PASCLAW_TLS': backend}, 'get', base + '/hello')
            check(backend + ': refused without the CA', line(out, 'GET-ERR') != '', out)
            out = run({'PASCLAW_TLS': backend, 'SSL_CERT_FILE': ca}, 'get', base + '/hello')
            check(backend + ': SSL_CERT_FILE trusts the CA too',
                  line(out, 'GET').startswith('GET 200'), out)
            out = run({'PASCLAW_TLS': backend, 'PASCLAW_TLS_INSECURE': '1'}, 'get', base + '/hello')
            check(backend + ': PASCLAW_TLS_INSECURE=1 skips the check',
                  line(out, 'GET').startswith('GET 200'), out)
            # Through a proxy whose CONNECT succeeds and whose tunnel then
            # fails the handshake: the proxy's 200 is not the origin's.
            out = run(dict(trusted, PASCLAW_TLS=backend,
                           HTTPS_PROXY='http://127.0.0.1:%d' % proxy_port),
                      'get', 'https://origin.test/hello')
            err = line(out, 'GET-ERR').split()
            check(backend + ': a failed handshake behind a proxy\'s CONNECT reports no status',
                  len(err) >= 2 and err[1].lstrip('-').isdigit() and int(err[1]) <= 0, out)
            # ... and through one that tunnels to the server, the origin's own
            # answer (the name is not on the certificate, hence INSECURE).
            out = run({'PASCLAW_TLS': backend, 'PASCLAW_TLS_INSECURE': '1',
                       'HTTPS_PROXY': 'http://127.0.0.1:%d' % tunnel_port},
                      'get', 'https://origin.test/hello')
            check(backend + ': through a tunnelling proxy, the origin\'s 200 and body',
                  line(out, 'GET').startswith('GET 200 hello over'), out)

            dl = os.path.join(work, backend + '-file.bin')
            cut = os.path.join(work, backend + '-cut.bin')
            models = os.path.join(work, backend + '-models')
            out = run(dict(trusted, PASCLAW_TLS=backend),
                      'download', base + '/file', dl, 'download', base + '/cut', cut,
                      'model', base + '/m/', models)
            whole = os.path.isfile(dl) and open(dl, 'rb').read() == FILE_BODY
            check(backend + ': a download saves the whole file',
                  line(out, 'DOWNLOAD-OK') == 'DOWNLOAD-OK %d' % len(FILE_BODY) and whole, out)
            check(backend + ': a 200 cut off fails the download and leaves no file',
                  'did not arrive whole' in line(out, 'DOWNLOAD-ERR')
                  and line(out, 'DOWNLOAD-ERR').endswith('left=no') and not os.path.exists(cut), out)
            check(backend + ': TModelDownloader keeps the whole vocab.txt and no part of model.onnx',
                  'did not arrive whole' in line(out, 'MODEL-ERR')
                  and line(out, 'MODEL-FILES') == 'MODEL-FILES vocab=%d model=none' % len(VOCAB), out)

        print('openssl10:')
        if os.path.isfile(os.path.join(build, 'libssl.so.1.0.2')):
            out = run({'PASCLAW_TLS': 'openssl10', 'PASCLAW_OPENSSL_DIR': build},
                      'backend', 'get', base + '/hello', 'indy', base + '/hello')
            check('openssl10: chosen', line(out, 'BACKEND').startswith('BACKEND openssl10'), out)
            check('openssl10: GET (TLS 1.2; the certificate is not checked, as before)',
                  line(out, 'GET') == 'GET 200 hello over TLSv1.2', out)
            check('openssl10: Indy\'s own connection', line(out, 'INDY').startswith('INDY 200'), out)
        else:
            print('  skip: no OpenSSL 1.0.2 pair in ' + build + ' (make openssl-1.0)')

        print('order:')
        if have['openssl3']:
            out = run(trusted, 'backend', 'get', base + '/hello')
            check('the default order picks openssl3 here',
                  line(out, 'BACKEND').startswith('BACKEND openssl3')
                  and line(out, 'GET').startswith('GET 200'), out)
            if os.path.isfile(os.path.join(build, 'libssl.so.1.0.2')):
                out = run(dict(trusted, LD_LIBRARY_PATH=build), 'backend', 'get', base + '/hello')
                check('... also with a bundled 1.0.2 libcrypto.so first on the library path',
                      line(out, 'BACKEND').startswith('BACKEND openssl3')
                      and line(out, 'GET').startswith('GET 200'), out)
            out = run(dict(trusted, PASCLAW_TLS='openssl10,openssl3', PASCLAW_OPENSSL_DIR=empty),
                      'backend', 'get', base + '/hello')
            check('a first backend that cannot load falls through to the next',
                  line(out, 'BACKEND').startswith('BACKEND openssl3')
                  and line(out, 'GET').startswith('GET 200'), out)
        if have['curl']:
            out = run(dict(trusted, PASCLAW_TLS='bogus-first,curl'), 'backend', 'get', base + '/hello')
            check('an unknown first name falls through to the next',
                  line(out, 'BACKEND').startswith('BACKEND curl')
                  and line(out, 'GET').startswith('GET 200'), out)
        out = run(dict(trusted, PASCLAW_TLS='bogus'), 'backend', 'get', base + '/hello')
        check('none loads: the help message names what was tried',
              line(out, 'BACKEND').startswith('BACKEND none')
              and 'HTTPS needs a TLS library' in out and 'bogus: not a TLS backend' in out, out)

        print('Indy\'s own connections:')
        if have['openssl3']:
            out = run(dict(trusted), 'indy', base + '/hello', 'attach', base)
            check('TaurusTLS by default', line(out, 'INDY') == 'INDY 200 hello over TLSv1.3', out)
            check('agent --attach\'s client over https', line(out, 'ATTACH') == 'ATTACH ok TLSv1.3',
                  out)
            out = run({}, 'indy', base + '/hello')
            check('... refused without the CA', line(out, 'INDY-ERR') != '', out)
        if have['openssl3'] and have['curl']:
            out = run(dict(trusted, PASCLAW_TLS='curl,openssl3'), 'backend', 'indy', base + '/hello')
            check('libcurl chosen: they take the next OpenSSL in the order',
                  line(out, 'BACKEND').startswith('BACKEND curl')
                  and line(out, 'INDY').startswith('INDY 200'), out)
        if have['curl']:
            out = run(dict(trusted, PASCLAW_TLS='curl'), 'indy', base + '/hello', 'attach', base)
            check('only libcurl loads: they fail with the help message',
                  'cannot go through libcurl' in line(out, 'INDY-ERR')
                  and 'cannot go through libcurl' in line(out, 'ATTACH-ERR'), out)

        server.shutdown()
    finally:
        shutil.rmtree(work, ignore_errors=True)
    if failures:
        print('FAIL: test-tls-chain: %d check(s) failed' % len(failures))
        sys.exit(1)
    print('tls_chain_tests: OK')


if __name__ == '__main__':
    main()
