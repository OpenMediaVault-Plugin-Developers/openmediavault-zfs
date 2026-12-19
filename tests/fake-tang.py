#!/usr/bin/env python3
# fake-tang.py — Minimal Tang server for tests, built on the 'jose' CLI.
#
# Usage: fake-tang.py KEYDIR PORT
#
# Implements the two endpoints Clevis uses:
#   GET  /adv[/<thp>]   signed advertisement of the signing + exchange keys
#   POST /rec/<kid>     McCallum-Relyea key exchange with the exchange key
# Keys are generated in KEYDIR on first start and reused afterwards, so a
# JWE stays decryptable across restarts of this server.  Prints the signing
# key thumbprint (S256) on stdout once listening, then serves until killed.
# Not for production: no key rotation, single-threaded, no logging.

import http.server
import json
import os
import subprocess
import sys


def jose(*args, stdin=None):
    result = subprocess.run(['jose', *args], input=stdin, capture_output=True, check=True)
    return result.stdout


def load_or_gen(path, alg):
    if not os.path.exists(path):
        with open(path, 'wb') as f:
            f.write(jose('jwk', 'gen', '-i', json.dumps({'alg': alg})))
    with open(path, 'rb') as f:
        return f.read()


def main():
    keydir, port = sys.argv[1], int(sys.argv[2])
    os.makedirs(keydir, exist_ok=True)
    sig = load_or_gen(os.path.join(keydir, 'sig.jwk'), 'ES512')
    exc = load_or_gen(os.path.join(keydir, 'exc.jwk'), 'ECMR')
    exc_path = os.path.join(keydir, 'exc.jwk')
    pub_sig = json.loads(jose('jwk', 'pub', '-i-', stdin=sig))
    pub_exc = json.loads(jose('jwk', 'pub', '-i-', stdin=exc))
    payload = json.dumps({'keys': [pub_sig, pub_exc]}).encode()
    adv = jose('jws', 'sig', '-I-', '-k', os.path.join(keydir, 'sig.jwk'),
               '-s', json.dumps({'protected': {'cty': 'jwk-set+json'}}), '-o-',
               stdin=payload)
    exc_kids = {jose('jwk', 'thp', '-i-', '-a', a, stdin=json.dumps(pub_exc).encode())
                .decode().strip() for a in ('S256', 'S1')}

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def reply(self, code, body=b'', ctype='application/octet-stream'):
            self.send_response(code)
            self.send_header('Content-Type', ctype)
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            if self.path.rstrip('/') == '/adv' or self.path.startswith('/adv/'):
                self.reply(200, adv, 'application/jose+json')
            else:
                self.reply(404)

        def do_POST(self):
            kid = self.path[len('/rec/'):] if self.path.startswith('/rec/') else ''
            if kid not in exc_kids:
                self.reply(404)
                return
            body = self.rfile.read(int(self.headers.get('Content-Length', 0)))
            try:
                rep = jose('jwk', 'exc', '-i', '{"alg":"ECMR"}', '-l', exc_path, '-r-',
                           stdin=body)
            except subprocess.CalledProcessError:
                self.reply(400)
                return
            self.reply(200, rep, 'application/jwk+json')

    server = http.server.HTTPServer(('127.0.0.1', port), Handler)
    print(jose('jwk', 'thp', '-i-', '-a', 'S256', stdin=json.dumps(pub_sig).encode())
          .decode().strip(), flush=True)
    server.serve_forever()


if __name__ == '__main__':
    main()
