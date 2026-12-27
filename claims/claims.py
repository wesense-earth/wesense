#!/usr/bin/env python3
"""Owner logins: who owns which board, answered to the MQTT broker over HTTP.

A person has one secret owner key. Its fingerprint, the owner ID, names two kinds of login.

The owner ID is the first 16 hex digits of HMAC-SHA256(owner key, "owner-id").

  own-<owner id>-<mac>   a board; its password is HMAC-SHA256(owner key, "board:<mac>")
  owner-<owner id>       the person; the password is the owner key itself

The first password a board connects with claims it. A board already on the map needs the
operator's approval, or anyone who saw it there could claim it. The key is never stored.

Operator commands:  claims.py list | approve <mac> | release <mac>
"""
import base64
import hashlib
import hmac
import json
import logging
import os
import re
import sqlite3
import ssl
import sys
import threading
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BOARD_USER = re.compile(r"own-([0-9a-f]{16})-([0-9a-f]{12})")
OWNER_USER = re.compile(r"owner-([0-9a-f]{16})")
DEVICE_ID = re.compile(r"[^/]*_([0-9a-f]{12}|[0-9a-f]{16})")   # as the ingester reads it
log = logging.getLogger("claims")


def owner_id(key: str) -> str:
    return hmac.new(key.encode(), b"owner-id", hashlib.sha256).hexdigest()[:16]


def salted(password: str, salt: bytes) -> str:
    return salt.hex() + ":" + hashlib.scrypt(password.encode(), salt=salt, n=2**14, r=8, p=1).hex()


def matches(password: str, kept: str) -> bool:
    return hmac.compare_digest(salted(password, bytes.fromhex(kept.split(":")[0])), kept)


def topic_mac(device: str):
    """The MAC a board reports inside its messages, from its name in topics (the same bytes, reversed)."""
    found = DEVICE_ID.fullmatch(device)
    if not found:
        return None
    mac = bytes.fromhex(found[1])[::-1]
    if len(mac) == 8 and mac[3:5] == b"\xff\xfe":   # C6 reports the 6-byte address inside its 8-byte one
        mac = mac[:3] + mac[5:]
    return mac.hex() if len(mac) == 6 else None


class Claims:
    def __init__(self, database: str, on_map):
        """on_map(mac) says whether readings from this board have been stored before."""
        self.on_map = on_map
        self.db = sqlite3.connect(database, check_same_thread=False, isolation_level=None)
        self.db.execute("CREATE TABLE IF NOT EXISTS claims (mac TEXT PRIMARY KEY, owner TEXT, password TEXT)")
        self.db.execute("CREATE TABLE IF NOT EXISTS approved (mac TEXT PRIMARY KEY)")

    def _claim(self, mac: str):
        return self.db.execute("SELECT owner, password FROM claims WHERE mac = ?", (mac,)).fetchone()

    def authenticate(self, username: str, password: str) -> str:
        if found := OWNER_USER.fullmatch(username):
            strong = len(password) >= 32
            return "allow" if strong and hmac.compare_digest(owner_id(password), found[1]) else "deny"
        if not (found := BOARD_USER.fullmatch(username)):
            return "ignore" if not username.startswith(("own-", "owner-")) else "deny"
        owner, mac = found.groups()
        if len(password) < 32:
            return "deny"
        if claim := self._claim(mac):
            return "allow" if claim[0] == owner and matches(password, claim[1]) else "deny"
        approved = self.db.execute("DELETE FROM approved WHERE mac = ?", (mac,)).rowcount
        if not approved and self.on_map(mac):
            log.warning("Refused to claim %s: it is already on the map. To allow it: claims.py approve %s", mac, mac)
            return "deny"
        self.db.execute("INSERT OR IGNORE INTO claims VALUES (?, ?, ?)", (mac, owner, salted(password, os.urandom(16))))
        log.info("Board %s claimed by owner %s", mac, owner)
        return self.authenticate(username, password)

    def authorise(self, username: str, action: str, topic: str) -> str:
        parts = topic.split("/")
        in_wifi = len(parts) >= 6 and parts[:3] == ["wesense", "v2", "wifi"]
        mac = topic_mac(parts[5]) if in_wifi else None
        claim = self._claim(mac) if mac else None
        if username == "public-sensor":
            return "deny" if claim else "ignore"
        board, person = BOARD_USER.fullmatch(username), OWNER_USER.fullmatch(username)
        if not board and not person:
            return "deny" if username.startswith(("own-", "owner-")) else "ignore"
        branch, rest = (parts[6] if len(parts) > 6 else None), parts[6:]
        if not claim or claim[0] != (board or person)[1] or (board and board[2] != mac):
            return "deny"
        if board:
            allowed = (action == "publish" and (not rest or branch in ("status", "diagnostic"))
                       or action == "subscribe" and branch == "command")
        else:
            allowed = (action == "publish" and branch == "command"
                       or action == "subscribe" and branch in ("status", "diagnostic"))
        return "allow" if allowed else "deny"

    def boards(self, key: str) -> list:
        return [r[0] for r in self.db.execute("SELECT mac FROM claims WHERE owner = ? ORDER BY mac", (owner_id(key),))]

    def approve(self, mac: str):
        self.db.execute("INSERT OR IGNORE INTO approved VALUES (?)", (mac,))

    def release(self, mac: str):
        self.db.execute("DELETE FROM claims WHERE mac = ?", (mac,))


def clickhouse_has(mac: str) -> bool:
    """Whether the database holds readings from this board. Raises if it cannot be asked."""
    env = os.environ
    tls = env.get("TLS_ENABLED") == "true"
    url = f"{'https' if tls else 'http'}://{env['CLICKHOUSE_HOST']}:{8443 if tls else 8123}/"
    query = f"SELECT count() FROM {env['CLICKHOUSE_DATABASE']}.sensor_readings WHERE device_id = 'wesense_0000{mac}'"
    login = base64.b64encode(f"{env['CLICKHOUSE_USER']}:{env['CLICKHOUSE_PASSWORD']}".encode()).decode()
    request = urllib.request.Request(url, data=query.encode(), headers={"Authorization": f"Basic {login}"})
    context = ssl.create_default_context(cafile=env.get("TLS_CA_CERTFILE") or None) if tls else None
    with urllib.request.urlopen(request, timeout=5, context=context) as reply:
        return reply.read().strip() != b"0"


def serve(claims: Claims, port: int):
    lock = threading.Lock()   # one question at a time reaches the database

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass   # requests carry passwords; nothing about them is logged here

        def do_GET(self):
            self.send_response(200 if self.path == "/health" else 404)
            self.end_headers()

        def do_POST(self):
            try:
                body = json.loads(self.rfile.read(min(int(self.headers["Content-Length"]), 4096)))
                if self.path == "/auth":
                    ask, fields = claims.authenticate, ("username", "password")
                elif self.path == "/acl":
                    ask, fields = claims.authorise, ("username", "action", "topic")
                else:
                    return self.send_error(404)
                with lock:
                    result = ask(*(str(body[f]) for f in fields))
            except Exception:
                log.exception("Could not answer %s; refusing", self.path)
                result = "deny"
            reply = json.dumps({"result": result, "is_superuser": False}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(reply)))
            self.end_headers()
            self.wfile.write(reply)

    # A thread per connection: the broker keeps several open and idle.
    ThreadingHTTPServer(("0.0.0.0", port), Handler).serve_forever()


def main():
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    claims = Claims(os.environ.get("CLAIMS_DB", "/data/claims.db"), on_map=clickhouse_has)
    match sys.argv[1:]:
        case []:
            serve(claims, 8080)
        case ["list"]:
            for row in claims.db.execute("SELECT mac, owner FROM claims ORDER BY owner, mac"):
                print(*row)
        case ["approve", mac]:
            claims.approve(mac.replace(":", "").lower())
        case ["release", mac]:
            claims.release(mac.replace(":", "").lower())
        case _:
            sys.exit(__doc__)


if __name__ == "__main__":
    main()
