#!/usr/bin/env python3
"""Synthetic loopback service for Traffic Playground."""
import argparse
import base64
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import secrets
import ssl
import subprocess
import time
from urllib.parse import parse_qs, urlsplit

ROOT_CONFIG = """[req]
distinguished_name=dn
[dn]
[v3_ca]
basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
"""
LEAF_EXTENSIONS = """subjectAltName=DNS:localhost
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
"""
PNG = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jf5sAAAAASUVORK5CYII=")


def certificates(directory, label, password=None):
    directory.mkdir(mode=0o700)
    (directory / "root.cnf").write_text(ROOT_CONFIG)
    (directory / "leaf.ext").write_text(LEAF_EXTENSIONS)

    def openssl(*args, environment=None):
        subprocess.run(["/usr/bin/openssl", *args], cwd=directory, env=environment,
                       stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=15, check=True)

    openssl("req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
            "-subj", f"/CN=Traffic Playground {label}", "-keyout", "ca.key", "-out", "ca.pem",
            "-config", "root.cnf", "-extensions", "v3_ca")
    openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=localhost",
            "-keyout", "leaf.key", "-out", "leaf.csr", "-config", "root.cnf")
    openssl("x509", "-req", "-in", "leaf.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
            "-CAcreateserial", "-out", "leaf.pem", "-days", "1", "-extfile", "leaf.ext")
    openssl("x509", "-in", "ca.pem", "-outform", "DER", "-out", "ca.der")
    if password is not None:
        env = dict(os.environ, PLAYGROUND_IDENTITY_PASSWORD=password)
        openssl("pkcs12", "-export", "-inkey", "leaf.key", "-in", "leaf.pem", "-out", "leaf.p12",
                "-passout", "env:PLAYGROUND_IDENTITY_PASSWORD", environment=env)


class PlaygroundHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def reply(self, status, body=b"", content_type="application/json", headers=None):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        if self.command != "HEAD" and status not in (204, 304):
            self.wfile.write(body)
        self.close_connection = True

    def json(self, status, obj, headers=None):
        self.reply(status, json.dumps(obj).encode(), headers=headers)

    def handle_case(self):
        target = urlsplit(self.path)
        size = int(self.headers.get("Content-Length", "0"))
        if not 0 <= size <= 1_048_576:
            self.reply(413)
            return
        data = self.rfile.read(size)
        path = target.path
        if self.command == "OPTIONS":
            self.reply(204, headers={"Allow": "GET, HEAD, OPTIONS, POST, PUT, PATCH, DELETE"})
        elif self.command == "DELETE":
            self.reply(204)
        elif path == "/redirect":
            self.reply(302, headers={"Location": "/echo?redirected=true"})
        elif path == "/slow":
            time.sleep(0.65)
            self.json(200, {"delay_ms": 650})
        elif path == "/cache" and self.headers.get("If-None-Match") == '"playground-v1"':
            self.reply(304, headers={"ETag": '"playground-v1"'})
        elif path.startswith("/status/") and path.rsplit("/", 1)[1] in {"401", "404", "429", "500"}:
            status = int(path.rsplit("/", 1)[1])
            self.json(status, {"synthetic_status": status},
                      headers={"Retry-After": "1"} if status == 429 else None)
        elif path == "/binary":
            self.reply(200, bytes(range(256)) * 256, "application/octet-stream")
        elif path == "/image":
            self.reply(200, PNG, "image/png")
        elif path == "/xml":
            self.reply(200, b'<playground><status>ok</status></playground>', "application/xml")
        elif path == "/html":
            self.reply(200, b"<!doctype html><title>Traffic Playground</title><p>Synthetic response</p>", "text/html")
        elif path == "/graphql":
            self.json(200, {"data": {"item": {"id": "42", "name": "Synthetic item"}}})
        elif path == "/upload":
            self.json(200, {"bytes": len(data), "sha256": hashlib.sha256(data).hexdigest(),
                            "content_type": self.headers.get("Content-Type")})
        elif path in {"/echo", "/items", "/items/42", "/form", "/cache"}:
            self.json(201 if self.command == "POST" and path == "/items" else 200,
                      {"method": self.command, "path": path, "query": parse_qs(target.query),
                       "body": data.decode("utf-8", errors="replace"),
                       "authorization_received": "Authorization" in self.headers,
                       "cookie_received": "Cookie" in self.headers},
                      headers={"Set-Cookie": "playground=synthetic; HttpOnly; SameSite=Strict"})
        else:
            self.json(404, {"error": "Unknown test route"})

    do_GET = do_HEAD = do_OPTIONS = do_POST = do_PUT = do_PATCH = do_DELETE = handle_case

    def log_message(self, *_):
        pass


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int)
    parser.add_argument("--session-dir", type=Path, help="private session directory for TLS mode")
    args = parser.parse_args()
    port = args.port if args.port is not None else (0 if args.session_dir else 8765)
    with ThreadingHTTPServer(("127.0.0.1", port), PlaygroundHandler) as server:
        if args.session_dir:
            os.umask(0o077)
            session = args.session_dir
            upstream = session / "upstream"
            proxy = session / "proxy"
            password = secrets.token_hex(16)
            certificates(upstream, "origin")
            certificates(proxy, "proxy", password)
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.minimum_version = ssl.TLSVersion.TLSv1_2
            context.load_cert_chain(upstream / "leaf.pem", upstream / "leaf.key")
            server.socket = context.wrap_socket(server.socket, server_side=True)
            origin = f"https://localhost:{server.server_port}"
            ready = session / "ready.tmp"
            ready.write_text(json.dumps({"origin": origin, "password": password}))
            ready.rename(session / "ready.json")
        else:
            origin = f"http://localhost:{server.server_port}"
        print(origin, flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()
