"""Who owns which board, and what each login may do. Run: python3 -m unittest discover claims"""
import hashlib
import hmac
import http.client
import socket
import threading
import time
import unittest

import claims

KEY, OTHER = "k" * 32, "x" * 32
MAC, MAC2 = "b8f862d9201c", "48ca43daedf0"
DEV = "office_1c20d962f8b8"          # the same board, as it appears in topics
TOPIC = f"wesense/v2/wifi/nz/auk/{DEV}"


def board(key, mac):
    return f"own-{claims.owner_id(key)}-{mac}", hmac.new(key.encode(), f"board:{mac}".encode(), hashlib.sha256).hexdigest()


def stored(c):
    return c.db.execute("SELECT password FROM claims").fetchall()


def owner(key):
    return f"owner-{claims.owner_id(key)}", key


class Ids(unittest.TestCase):
    def test_topic_names_give_the_mac_the_board_reports(self):
        self.assertEqual(claims.topic_mac(DEV), MAC)
        self.assertEqual(claims.topic_mac("Bedroom2_f0edda43ca48"), MAC2)
        self.assertEqual(claims.topic_mac("Office_105b2cfeff72da90"), "90da722c5b10")   # C6: an 8-byte address
        for bad in ("office", "office_+", "#", "office_123"):
            self.assertIsNone(claims.topic_mac(bad))
        # The ingester takes a reading only if these two read the name the same way.
        self.assertIsNone(claims.topic_mac("x_1c20d962f8b80000"))   # zeros padding it into a real board
        self.assertEqual(claims.topic_mac("a\nb_1c20d962f8b8"), MAC)


class Rules(unittest.TestCase):
    def setUp(self):
        self.on_map = set()
        self.c = claims.Claims(":memory:", on_map=lambda mac: mac in self.on_map)
        self.user, self.password = board(KEY, MAC)

    def test_others_are_left_to_the_broker(self):
        self.assertEqual(self.c.authenticate("mqttuser", "anything"), "ignore")
        self.assertEqual(self.c.authorise("mqttuser", "publish", TOPIC), "ignore")

    def test_the_first_password_claims_a_board_and_no_other_is_accepted(self):
        self.assertEqual(self.c.authenticate(self.user, self.password), "allow")
        self.assertEqual(self.c.authorise(self.user, "subscribe", TOPIC + "/command/+/+/+"), "allow")
        self.assertEqual(self.c.authenticate(self.user, self.password), "allow")
        self.assertEqual(self.c.authenticate(self.user, "y" * 64), "deny")
        self.assertEqual(self.c.authenticate(board(OTHER, MAC)[0], board(OTHER, MAC)[1]), "deny")

    def test_passwords_are_stored_salted(self):
        self.c.authenticate(self.user, self.password)
        other = claims.Claims(":memory:", on_map=lambda mac: False)
        other.authenticate(self.user, self.password)
        self.assertNotEqual(stored(self.c), stored(other))
        self.assertNotIn(self.password, stored(self.c)[0][0])

    def test_weak_keys_and_passwords_are_refused(self):
        self.assertEqual(self.c.authenticate(*owner("abc")), "deny")
        self.assertEqual(self.c.authenticate(self.user, "abc"), "deny")
        self.assertEqual(self.c.authenticate(self.user, self.password), "allow")   # the weak try claimed nothing

    def test_a_board_publishes_and_listens_only_as_itself(self):
        self.c.authenticate(self.user, self.password)
        for action, topic in (("publish", TOPIC), ("publish", TOPIC + "/status/command"),
                              ("publish", TOPIC + "/diagnostic/scd4x/co2"), ("subscribe", TOPIC + "/command/system/+")):
            self.assertEqual(self.c.authorise(self.user, action, topic), "allow", topic)
        other = "wesense/v2/wifi/nz/auk/bed_f0edda43ca48"
        for action, topic in (("publish", other), ("publish", TOPIC + "/command/system/restart"),
                              ("publish", "homeassistant/sensor/x/config"), ("subscribe", "wesense/#"),
                              ("subscribe", "wesense/v2/wifi/+/+/+/command/+/+"), ("subscribe", TOPIC)):
            self.assertEqual(self.c.authorise(self.user, action, topic), "deny", topic)

    def test_the_owner_commands_their_boards_and_no_others(self):
        self.c.authenticate(self.user, self.password)
        self.c.authorise(self.user, "publish", TOPIC)
        name, key = owner(KEY)
        self.assertEqual(self.c.authenticate(name, key), "allow")
        self.assertEqual(self.c.authenticate(name, OTHER), "deny")
        self.assertEqual(self.c.authorise(name, "publish", TOPIC + "/command/system/restart"), "allow")
        self.assertEqual(self.c.authorise(name, "subscribe", f"wesense/v2/wifi/+/+/{DEV}/status/#"), "allow")
        self.assertEqual(self.c.authorise(name, "publish", TOPIC), "deny")   # readings come from boards
        self.assertEqual(self.c.authorise(owner(OTHER)[0], "publish", TOPIC + "/command/system/restart"), "deny")
        self.assertEqual(self.c.boards(key), [MAC])
        self.assertEqual(self.c.boards(OTHER), [])

    def test_a_board_announces_itself_where_only_its_owner_can_read(self):
        self.c.authenticate(self.user, self.password)
        oid = claims.owner_id(KEY)
        mine = f"wesense/own/{oid}/{MAC}"
        self.assertEqual(self.c.authorise(self.user, "publish", mine), "allow")
        self.assertEqual(self.c.authorise(self.user, "publish", f"wesense/own/{oid}/{MAC2}"), "deny")
        self.assertEqual(self.c.authorise(self.user, "publish", f"wesense/own/{claims.owner_id(OTHER)}/{MAC}"), "deny")
        self.assertEqual(self.c.authorise(owner(KEY)[0], "subscribe", f"wesense/own/{oid}/+"), "allow")
        for name, action, topic in ((owner(OTHER)[0], "subscribe", f"wesense/own/{oid}/+"),
                                    (owner(KEY)[0], "subscribe", "wesense/own/+/+"),
                                    (owner(OTHER)[0], "publish", mine), (self.user, "subscribe", mine)):
            self.assertEqual(self.c.authorise(name, action, topic), "deny", topic)

    def test_the_public_login_sends_readings_and_nothing_else(self):
        self.assertEqual(self.c.authorise("public-sensor", "publish", TOPIC), "allow")
        for action, topic in (("publish", TOPIC + "/command/system/restart"), ("publish", "wesense/own/x/y"),
                              ("publish", "other/topic"), ("subscribe", TOPIC)):
            self.assertEqual(self.c.authorise("public-sensor", action, topic), "deny", topic)

    def test_an_owner_webhook_takes_readings_from_their_boards_only(self):
        oid, hook, other = claims.owner_id(KEY), "h" * 64, "i" * 64
        self.assertFalse(self.c.webhook(oid, "short", MAC))
        self.assertTrue(self.c.webhook(oid, hook, MAC))       # first use sets the password and claims
        self.assertTrue(self.c.webhook(oid, hook, MAC))
        self.assertFalse(self.c.webhook(oid, other, MAC))     # the password is now set
        self.assertFalse(self.c.webhook(claims.owner_id(OTHER), other, MAC))   # someone else's board
        self.assertEqual(self.c.authenticate(self.user, self.password), "allow")   # same owner, over WiFi too
        self.assertEqual(self.c.authenticate(self.user, "y" * 64), "deny")
        self.on_map.add(MAC2)
        self.assertFalse(self.c.webhook(oid, hook, MAC2))     # on the map: needs approval
        self.c.approve(MAC2)
        self.assertTrue(self.c.webhook(oid, hook, MAC2))

    def test_the_public_login_cannot_speak_for_a_claimed_board(self):
        self.c.authenticate(self.user, self.password)
        self.c.authorise(self.user, "publish", TOPIC)
        self.assertEqual(self.c.authorise("public-sensor", "publish", TOPIC), "deny")

    def test_a_board_already_on_the_map_needs_approval(self):
        self.on_map.add(MAC)
        self.assertEqual(self.c.authenticate(self.user, self.password), "deny")
        self.c.approve(MAC)
        self.assertEqual(self.c.authenticate(self.user, self.password), "allow")

    def test_an_owner_releases_their_own_board_for_the_next_one(self):
        self.c.authenticate(self.user, self.password)
        self.on_map.add(MAC)
        release = f"wesense/own/{claims.owner_id(KEY)}/{MAC}/release"
        for name in (owner(OTHER)[0], self.user):   # not a stranger, not the board itself
            self.assertEqual(self.c.authorise(name, "publish", release), "deny", name)
        self.assertEqual(self.c.boards(KEY), [MAC])
        self.assertEqual(self.c.authorise(owner(KEY)[0], "publish", release), "allow")
        self.assertEqual(self.c.boards(KEY), [])
        self.assertEqual(self.c.authorise(owner(KEY)[0], "publish", release), "deny")   # no longer theirs
        self.assertEqual(self.c.authenticate(*board(OTHER, MAC)), "allow")   # no operator needed
        self.assertEqual(self.c.boards(OTHER), [MAC])

    def test_releasing_a_claim_lets_the_board_be_set_up_again(self):
        self.c.authenticate(self.user, self.password)
        self.on_map.add(MAC)
        self.c.release(MAC)
        self.assertEqual(self.c.authenticate(*board(OTHER, MAC)), "deny")   # it is on the map by now
        self.c.approve(MAC)
        self.assertEqual(self.c.authenticate(*board(OTHER, MAC)), "allow")


class Load(unittest.TestCase):
    def test_a_login_is_checked_quickly(self):   # every board signs in again after a broker restart
        c = claims.Claims(":memory:", on_map=lambda mac: False)
        c.authenticate(*board(KEY, MAC))
        start = time.monotonic()
        for _ in range(2000):
            self.assertEqual(c.authenticate(*board(KEY, MAC)), "allow")
        self.assertLess(time.monotonic() - start, 1)

    def test_an_oversized_question_is_refused_and_its_connection_closed(self):
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            port = s.getsockname()[1]
        service = claims.Claims(":memory:", on_map=lambda mac: False)
        threading.Thread(target=claims.serve, args=(service, port), daemon=True).start()
        time.sleep(0.3)
        link = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
        link.request("POST", "/auth", '{"username":"mqttuser","password":"%s"}' % ("p" * 5000))
        reply = link.getresponse()
        self.assertEqual((reply.getheader("Connection"), b'"deny"' in reply.read()), ("close", True))

    def test_the_broker_can_reuse_its_connection(self):
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            port = s.getsockname()[1]
        service = claims.Claims(":memory:", on_map=lambda mac: False)
        threading.Thread(target=claims.serve, args=(service, port), daemon=True).start()
        time.sleep(0.3)
        link = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
        for method, path, body in (("GET", "/health", None), ("POST", "/auth", '{"username":"a","password":"b"}'),
                                   ("GET", "/nothing", None)):
            link.request(method, path, body)
            reply = link.getresponse()
            reply.read()
            self.assertEqual((reply.version, reply.getheader("Content-Length") is not None), (11, True), path)


if __name__ == "__main__":
    unittest.main()
