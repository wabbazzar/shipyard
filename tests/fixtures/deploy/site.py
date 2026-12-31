#!/usr/bin/env python3
"""The web server of the deploy tests: files as they are on disk, the app shell for
page addresses, 404 for everything else. It can be told to misbehave.

site.py ROOT CONTROL PORTFILE [CERTIFICATE]

With a certificate (its key in the same file) it speaks HTTPS and answers only when it is asked for
localhost, in the handshake and in the Host header.
CONTROL is read on every request. Empty means behave. Otherwise it is JSON:
  {"path": "/sw.js", "mode": "stale" | "404" | "401" | "hang" | "no slash" | "fallback" | "shell" |
   "crumbs", "while": "<commit>"}
A path that ends in * matches a prefix. With "while" the server misbehaves only
when ROOT/version.json names that commit, so one release fails and another passes.
"no slash" sends those who ask for a folder with a slash at the end to the address without it, "fallback" has a page
for every address that it does not know, "shell" gives the first page although there is a file, and "crumbs" sends a
file in small pieces, as they come over https. Requests that do not say what sends them are refused, as some servers do.
"""
import json
import mimetypes
import ssl
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import unquote, urlsplit

root, control, portfile = (Path(arg) for arg in sys.argv[1:4])
secure = sys.argv[4:]


def trouble(path):
    text = control.read_text().strip()
    if not text:
        return ""
    order = json.loads(text)
    wanted = order["path"]
    if path != wanted and not (wanted.endswith("*") and path.startswith(wanted[:-1])):
        return ""
    if "while" in order:
        try:
            live = json.loads((root / "version.json").read_text())["commit"]
        except (OSError, ValueError):
            live = ""
        if live != order["while"]:
            return ""
    return order["mode"]


class Site(BaseHTTPRequestHandler):
    crumbs = 0

    def do_GET(self):
        path = unquote(urlsplit(self.path).path)
        mode = trouble(path)
        if not self.headers["User-Agent"]:
            return self.answer(403, b"who are you?")
        if secure and self.headers["Host"] != f"localhost:{server.server_port}":
            return self.answer(421, b"no such site here")
        if mode == "hang":
            time.sleep(120)
            return
        if mode == "404":
            return self.answer(404, b"not here")
        if mode == "401":
            return self.answer(401, b"who are you?")
        if mode == "stale":
            return self.answer(200, b"bytes of an older release")
        name = "index.html" if mode == "shell" else path.strip("/") or "index.html"
        self.crumbs = 2048 if mode == "crumbs" else 0
        if mode == "no slash" and path != "/" and path.endswith("/"):
            return self.answer(301, b"")
        if (root / name).is_dir() and not path.endswith("/") and mode != "no slash":
            return self.answer(308, b"")  # to the same address with a slash, as Caddy and nginx do
        for file in (root / name, root / (name + ".html"), root / name / "index.html"):
            if file.is_file():
                return self.answer(200, file.read_bytes(), mimetypes.guess_type(file)[0])
        if mode == "fallback":
            return self.answer(200, b"the page for whatever is not here", "text/html")
        shell = root / "index.html"
        if "." in name.rsplit("/", 1)[-1] or not shell.is_file():
            return self.answer(404, b"not here")
        self.answer(200, shell.read_bytes(), "text/html")

    def answer(self, status, body, kind=None):
        self.send_response(status)
        self.send_header("Content-Type", kind or "application/octet-stream")
        if self.crumbs:
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            for start in range(0, len(body), self.crumbs):
                piece = body[start:start + self.crumbs]
                self.wfile.write(b"%x\r\n%s\r\n" % (len(piece), piece))
            return self.wfile.write(b"0\r\n\r\n")
        self.send_header("Content-Length", str(len(body)))
        if status == 401:
            self.send_header("WWW-Authenticate", "Basic")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


server = ThreadingHTTPServer(("127.0.0.1", 0), Site)
server.daemon_threads = True
if secure:
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(secure[0])
    context.sni_callback = lambda _, name, __: None if name == "localhost" else ssl.ALERT_DESCRIPTION_UNRECOGNIZED_NAME
    server.socket = context.wrap_socket(server.socket, server_side=True)
portfile.write_text(str(server.server_port))
server.serve_forever()
