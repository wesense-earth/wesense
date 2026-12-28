#!/usr/bin/env python3
"""Owner logins: who owns which board, answered to the MQTT broker over HTTP.

A person has one secret owner key. Its fingerprint, the owner ID, names two kinds of login.

The owner ID is the first 16 hex digits of HMAC-SHA256(owner key, "owner-id").

  own-<owner id>-<mac>   a board; its password is HMAC-SHA256(owner key, "board:<mac>")
  owner-<owner id>       the person; the password is the owner key itself

An owner releases a board by publishing to wesense/own/<owner id>/<mac>/release; the next login to
connect with it then claims it.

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
    # A fast hash on purpose: these passwords are at least 32 characters and made by software, so
    # there is nothing to guess, and every board signs in again after a broker restart.
    return salt.hex() + ":" + hashlib.sha256(salt + password.encode()).hexdigest()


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
        self.db.execute("CREATE TABLE IF NOT EXISTS webhooks (owner TEXT PRIMARY KEY, password TEXT)")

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
            if claim[0] != owner:
                return "deny"
            if claim[1]:
                return "allow" if matches(password, claim[1]) else "deny"
            # Claimed through the owner's webhook: the first login over MQTT sets the board's password.
            self.db.execute("UPDATE claims SET password = ? WHERE mac = ?", (salted(password, os.urandom(16)), mac))
            return "allow"
        return "allow" if self._take(mac, owner, salted(password, os.urandom(16))) else "deny"

    def _take(self, mac: str, owner: str, password: str) -> bool:
        """Claims an unclaimed board, if it is new here or the operator approved it."""
        approved = self.db.execute("DELETE FROM approved WHERE mac = ?", (mac,)).rowcount
        if not approved and self.on_map(mac):
            log.warning("Refused to claim %s: it is already on the map. To allow it: claims.py approve %s", mac, mac)
            return False
        self.db.execute("INSERT INTO claims VALUES (?, ?, ?)", (mac, owner, password))
        log.info("Board %s claimed by owner %s", mac, owner)
        return True

    def webhook(self, owner: str, password: str, mac: str) -> bool:
        """Whether an owner's TTN webhook may send readings for this board. The first password used is kept."""
        if not re.fullmatch("[0-9a-f]{16}", owner) or not re.fullmatch("[0-9a-f]{12}", mac) or len(password) < 32:
            return False
        kept = self.db.execute("SELECT password FROM webhooks WHERE owner = ?", (owner,)).fetchone()
        if kept and not matches(password, kept[0]):
            return False
        claim = self._claim(mac)
        if not (claim[0] == owner if claim else self._take(mac, owner, "")):
            return False
        if not kept:
            self.db.execute("INSERT INTO webhooks VALUES (?, ?)", (owner, salted(password, os.urandom(16))))
        return True

    def authorise(self, username: str, action: str, topic: str) -> str:
        parts = topic.split("/")
        in_wifi = len(parts) >= 6 and parts[:3] == ["wesense", "v2", "wifi"]
        mac = topic_mac(parts[5]) if in_wifi else None
        claim = self._claim(mac) if mac else None
        if username == "public-sensor":
            # Decided here, not in acl.conf: with this service down, nobody can speak for an owned board.
            return "allow" if action == "publish" and in_wifi and len(parts) == 6 and not claim else "deny"
        board, person = BOARD_USER.fullmatch(username), OWNER_USER.fullmatch(username)
        if not board and not person:
            return "deny" if username.startswith(("own-", "owner-")) else "ignore"
        owner = (board or person)[1]
        if parts[:2] == ["wesense", "own"]:   # where a board tells its owner where it is
            if board:
                allowed = action == "publish" and parts[2:] == [owner, board[2]] and self._owns(owner, board[2])
            elif parts[2:3] != [owner]:
                allowed = False
            elif action == "subscribe":
                allowed = len(parts) == 4
            elif len(parts) == 4:   # to clear the announcement of a board that has been released
                allowed = True
            else:   # publishing here is how an owner releases a board
                allowed = len(parts) == 5 and parts[4] == "release" and self._owns(owner, parts[3])
                if allowed:
                    self.release(parts[3])
                    self.approve(parts[3])   # or the next owner would have to ask the operator
                    log.info("Board %s released by owner %s", parts[3], owner)
            return "allow" if allowed else "deny"
        branch, rest = (parts[6] if len(parts) > 6 else None), parts[6:]
        if not claim or claim[0] != owner or (board and board[2] != mac):
            return "deny"
        if board:
            allowed = (action == "publish" and (not rest or branch in ("status", "diagnostic"))
                       or action == "subscribe" and branch == "command")
        else:
            allowed = (action == "publish" and branch == "command"
                       or action == "subscribe" and branch in ("status", "diagnostic"))
        return "allow" if allowed else "deny"

    def _owns(self, owner: str, mac: str) -> bool:
        claim = self._claim(mac)
        return bool(claim) and claim[0] == owner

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
        protocol_version = "HTTP/1.1"   # the broker reuses its connections; each reply needs a length

        def log_message(self, *args):
            pass   # requests carry passwords; nothing about them is logged here

        def do_GET(self):
            self.send_response(200 if self.path == "/health" else 404)
            self.send_header("Content-Length", "0")
            self.end_headers()

        def do_POST(self):
            try:
                length = int(self.headers["Content-Length"])
                if not 0 <= length <= 4096:
                    raise ValueError(f"question of {length} bytes")
                body = json.loads(self.rfile.read(length))
                if self.path == "/auth":
                    ask, fields = claims.authenticate, ("username", "password")
                elif self.path == "/webhook":
                    ask, fields = claims.webhook, ("owner", "password", "mac")
                elif self.path == "/acl":
                    ask, fields = claims.authorise, ("username", "action", "topic")
                else:
                    return self.send_error(404)
                with lock:
                    result = ask(*(str(body[f]) for f in fields))
                if isinstance(result, bool):
                    result = "allow" if result else "deny"
            except Exception:
                log.exception("Could not answer %s; refusing", self.path)
                result = "deny"
                self.close_connection = True   # whatever was left unread must not be taken for the next question
            reply = json.dumps({"result": result, "is_superuser": False}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(reply)))
            if self.close_connection:
                self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(reply)

    class Server(ThreadingHTTPServer):
        request_queue_size = 128   # the default of 5 drops connections when many boards arrive at once

    # A thread per connection: the broker keeps several open and idle.
    Server(("0.0.0.0", port), Handler).serve_forever()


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
