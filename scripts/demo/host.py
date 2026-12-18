"""Local-only synthetic library transport. New process, new credentials."""
from http.server import HTTPServer, BaseHTTPRequestHandler
import fcntl
import hashlib
import re
import ipaddress
import json
import selectors
import ssl
import subprocess
import sys
import os
from pathlib import Path
import secrets
import tempfile

from catalog import Catalog, Conflict


class Handler(BaseHTTPRequestHandler):
    def setup(self):
        super().setup()
        self.connection.settimeout(5)

    def log_message(self, *args):
        pass

    def do_POST(self):
        status = 200
        try:
            token = self.headers.get("Authorization", "").removeprefix("Bearer ")
            roles = {**self.server.keys, "agent": self.server.library.token}
            if isinstance(self.server, PhoneServer):
                roles = {"phone": self.server.keys["phone"]}
            else:
                roles.pop("phone")
            role = next((k for k, v in roles.items() if v and secrets.compare_digest(v, token)), None)
            if not role:
                raise PermissionError
            size = int(self.headers["Content-Length"])
            if not 0 < size <= 2_000_000:
                raise ValueError
            request = json.loads(self.rfile.read(size))
            if not isinstance(request, dict):
                raise ValueError
            data = self.server.library.handle(role, self.path[1:], request)
        except PermissionError:
            status, data = 403, {"error": "未授权或授权已撤销"}
        except Conflict:
            status, data = 409, {"error": "素材版本已变化，请复核"}
        except (KeyError, ValueError, TypeError, AttributeError, FileNotFoundError):
            status, data = 400, {"error": "请求无效或素材不可用"}
        raw = json.dumps(data, ensure_ascii=False, allow_nan=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)


def start(root):
    server = HTTPServer(("127.0.0.1", 0), Handler)
    server.keys = {name: secrets.token_hex(24) for name in ("mac", "phone")}
    server.library = Catalog(root)
    return server


class PhoneServer(HTTPServer):
    def get_request(self):
        conn, address = super().get_request()
        conn.settimeout(4)
        return self.context.wrap_socket(conn, server_side=True), address


def serve(root, address):
    ip = ipaddress.IPv4Address(address)
    if not any(ip in ipaddress.ip_network(net) for net in
               ("127.0.0.1/32", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")):
        raise ValueError("仅允许回环或局域网地址")
    local = start(root)
    phone = PhoneServer((address, 0), Handler)
    phone.library = local.library
    phone.keys = {"phone": local.keys["phone"]}
    key, cert = root / "key.pem", root / "cert.pem"
    subprocess.run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
                    "-nodes", "-keyout", str(key), "-out", str(cert), "-days", "1",
                    "-subj", "/CN=ImageAll Demo", "-addext", "subjectAltName=IP:"+address], check=True)
    phone.context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    phone.context.load_cert_chain(cert, key)
    key.unlink()
    pin = hashlib.sha256(ssl.PEM_cert_to_DER_cert(cert.read_text())).hexdigest()
    (root / "session.json").write_text(json.dumps(dict(port=local.server_port, phonePort=phone.server_port,
                                                      address=address, pin=pin, **local.keys)))
    print(root, flush=True)
    with selectors.DefaultSelector() as selector:
        for server in (phone, local):
            selector.register(server, selectors.EVENT_READ)
        while True:
            for event, _ in selector.select():
                event.fileobj.handle_request()


if __name__ == "__main__":
    os.umask(0o077)
    base = Path(__file__).resolve().parents[2] / ".build" / "demo"
    resume = sys.argv[2] if len(sys.argv) > 2 else ""
    if resume:
        if not re.fullmatch("journey-[a-z0-9_]{8}", resume):
            sys.exit("无效演示目录")
        root = base / resume
        if root.is_symlink() or not (root / "state.db").is_file():
            sys.exit("找不到演示目录")
        if any(path.is_symlink() for path in root.rglob("*")):
            sys.exit("演示目录不能含符号链接")
    else:
        root = Path(tempfile.mkdtemp(prefix="journey-", dir=base))
    with (root / "session.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        serve(root, sys.argv[1] if len(sys.argv) >= 2 else "127.0.0.1")
