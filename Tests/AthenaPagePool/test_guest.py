"""Run the production Swift pipe loop with the isolated bridge substitute."""

import base64
import json
import select
import subprocess
import sys
import unittest
import uuid


GUEST = sys.argv.pop(1)
DOCUMENT_HOST = "--document-host" in sys.argv
if DOCUMENT_HOST:
    sys.argv.remove("--document-host")
URL = "chrome-untrusted://athena-chat/"
READER = "chrome-untrusted://athena-reader/"
PLAYER = "chrome-untrusted://athena-player/"
EMBED = "https://www.youtube-nocookie.com/embed/abc_1234-XY?autoplay=1&playsinline=1&start=1"


def opening(**kwargs):
    packet = dict(op="open", id=str(uuid.uuid4()),
                  width=1, height=4096, reader=False, url=URL)
    return dict(packet, **kwargs)


def development(**kwargs):
    packet = opening(url="http://localhost:18941/?transport=native",
                     kind="developmentChat", bootstrap="export {};")
    return dict(packet, **kwargs)


def frame(packet):
    return json.dumps(packet).encode() + b"\n"


class PagePoolTests(unittest.TestCase):
    def start(self, *flags):
        self.guest = subprocess.Popen([GUEST, *flags], bufsize=0, stdin=subprocess.PIPE,
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.addCleanup(self.cleanup)

    def cleanup(self):
        if self.guest.poll() is None:
            self.guest.kill()
        self.guest.communicate(timeout=3)

    def send(self, *packets):
        data = b"".join(frame(p) for p in packets)
        self.assertEqual(self.guest.stdin.write(data), len(data))

    def read(self, pipe):
        self.assertTrue(select.select([pipe], [], [], 3)[0], "timed out waiting for guest")
        return pipe.readline()

    def expect(self, page, state):
        raw = self.read(self.guest.stdout)
        self.assertLessEqual(len(raw), 256)
        self.assertEqual(json.loads(raw), dict(id=page["id"], state=state))

    def finish(self):
        out, err = self.guest.communicate(timeout=3)
        self.assertEqual(self.guest.returncode, 0, err)
        self.assertEqual(out, b"")
        return err.decode().splitlines()

    def test_pending_close_resize_and_eof(self):
        self.start()
        first, second = opening(), opening(reader=True, url=READER+"?a=b%20c")
        self.send(first, second, dict(op="close", id=first["id"]),
                  dict(op="resize", id=second["id"], width=200, height=300))
        self.expect(first, "closed")
        self.expect(second, "attached")
        self.assertEqual(self.finish(), [
            "connected", f"open {second['id']} true 200 300",
            f"detach {second['id']}", "released"
        ])

    def test_failed_pages_leave_other_page_usable(self):
        self.start()
        peer = opening()
        self.send(peer)
        self.expect(peer, "attached")
        for reason in ["reject", "lost"]:
            bad = opening(url=URL+"?"+reason)
            self.send(bad)
            self.expect(bad, "failed")
        for width in [17, 18]:
            bad = opening()
            self.send(bad)
            self.expect(bad, "attached")
            resize = dict(op="resize", id=bad["id"], width=width, height=200)
            self.send(resize)
            self.expect(bad, "failed")
            self.send(resize, dict(op="close", id=bad["id"]))
        self.send(dict(op="resize", id=peer["id"], width=240, height=200),
                  dict(op="close", id=peer["id"]))
        self.expect(peer, "closed")
        log = self.finish()
        self.assertEqual(log.count("connected"), 1)
        self.assertEqual(len([s for s in log if s.startswith("detach ")]), 4)
        self.assertEqual(log[-3:], [f"resize {peer['id']} 240 200", f"detach {peer['id']}", "released"])

    def test_development_requires_host_permission(self):
        self.start()
        page = development()
        self.send(page)
        self.expect(page, "failed")
        peer = opening()
        self.send(peer)
        self.expect(peer, "attached")
        self.assertFalse(any(s.startswith("development ") for s in self.finish()))

    def test_development_opens_and_releases(self):
        self.start("--verified-debug-host")
        for url in ("http://localhost:18941/?transport=native",
                    "https://127.0.0.1:65535/chat/?view=settings&lang=en",
                    "http://[::1]:3000/chat/index.html?import"):
            with self.subTest(url=url):
                bootstrap = "x" * (1024 * 1024)
                page = development(url=url, bootstrap=bootstrap)
                self.send(page)
                self.expect(page, "attached")
                self.send(dict(op="close", id=page["id"]))
                self.expect(page, "closed")
        log = self.finish()
        self.assertEqual(log.count("development 1048576"), 3)
        self.assertEqual(log.count("connected"), 1)
        self.assertEqual(log[-1], "released")

    def test_invalid_development_fails_only_one_page(self):
        self.start("--verified-debug-host")
        peer = opening(reader=True, url=READER)
        self.send(peer)
        self.expect(peer, "attached")
        invalid = [dict(reader=True), dict(reader=0), dict(playerURL=EMBED), dict(extra=1),
                   dict(bootstrap=None), dict(bootstrap=""), dict(bootstrap="a\x00b"),
                   dict(bootstrap="z" * (1024 * 1024 + 1)), dict(width=False)]
        invalid.extend(dict(url=u) for u in [
            "http://localhost/", "http://localhost:0/", "http://localhost:65536/",
            "http://localhost:80/", "https://localhost:443/", "https://localhost:01234/",
            "http://user@localhost:1234/", "http://localhost.evil.invalid:1234/",
            "http://localhost:1234/#x", "http://localhost:1234@localhost:7777/",
            "http://127.0.0.2:1234/", "http://127.1:1234/", "http://0.0.0.0:1234/",
            "http://%6cocalhost:1234/", "http://localhost:1234/a b", "file:///a", URL])
        for index, fields in enumerate(invalid):
            with self.subTest(case=index):
                page = development(**fields)
                self.send(page)
                self.expect(page, "failed")
        self.send(dict(op="close", id=peer["id"]))
        self.expect(peer, "closed")
        self.assertFalse(any(s.startswith("development ") for s in self.finish()))

    def test_command_limit_and_framing(self):
        self.start()
        pages = [opening() for _ in range(32)]
        first = pages[0]
        data = frame(first)
        self.guest.stdin.write(data[:4])
        self.guest.stdin.write(data[4:-1] + b" "*(8192-len(data)) + b"\n")
        self.expect(first, "attached")
        for page in pages[1:]:
            self.send(page)
            self.expect(page, "attached")
        self.send(opening())
        out, err = self.guest.communicate(timeout=3)
        self.assertEqual(self.guest.returncode, 54)
        self.assertEqual(out, b"")
        self.assertEqual(err.count(b"detach "), 32)
        self.assertTrue(err.endswith(b"released\n"))

    def test_webui_requests_are_scoped_and_cancelled(self):
        self.start()
        first, second = opening(url=URL+"?send"), opening(url=READER+"?send", reader=True)
        ids = []
        for page in (first, second):
            self.send(page)
            request = json.loads(self.read(self.guest.stdout))
            ids.append(request["requestID"])
            self.assertEqual(request, dict(op="send", id=page["id"], requestID=ids[-1],
                                            method="resource", data=base64.b64encode(b"index.html").decode()))
            self.expect(page, "attached")
        payload = base64.b64encode(b"." * 65537).decode()
        reply = dict(op="reply", id=first["id"], requestID=ids[0], data=payload)
        self.send(dict(reply, id=second["id"]), reply, reply,
                  dict(op="event", id=second["id"], data="e30="),
                  dict(op="close", id=second["id"]),
                  dict(reply, id=second["id"], requestID=ids[1]))
        self.expect(second, "closed")
        log = self.finish()
        self.assertEqual([line for line in log if line.startswith(("reply ", "event "))],
                         [f"reply {first['id']} 65537", f"event {second['id']} {{}}", f"reply {second['id']} -1"])

    def test_late_reply_cannot_reach_a_reopened_document(self):
        self.start()
        page = opening(url=URL+"?send")
        requests = []
        for attempt in range(2):
            self.send(page)
            requests.append(json.loads(self.read(self.guest.stdout))["requestID"])
            self.expect(page, "attached")
            if attempt == 0:
                self.send(dict(op="close", id=page["id"]))
                self.expect(page, "closed")
        self.assertNotEqual(*requests)
        self.send(dict(op="reply", id=page["id"], requestID=requests[0], data="eA=="),
                  dict(op="reply", id=page["id"], requestID=requests[1], data="e30="))
        log = self.finish()
        self.assertEqual([line for line in log if line.startswith("reply ")],
                         [f"reply {page['id']} -1", f"reply {page['id']} 2"])

    def test_rejected_event_fails_only_its_page(self):
        self.start()
        peer, target = opening(), opening()
        for page in (peer, target):
            self.send(page)
            self.expect(page, "attached")
        self.send(dict(op="event", id=target["id"], data=base64.b64encode(b"reject").decode()))
        self.expect(target, "failed")
        self.send(dict(op="close", id=peer["id"]))
        self.expect(peer, "closed")
        self.finish()

    def test_player_and_settings(self):
        self.start()
        for page in (opening(url=PLAYER, reader=True, playerURL=EMBED),
                     opening(url="chrome-untrusted://athena-settings/")):
            self.send(page)
            self.expect(page, "attached")
        self.finish()

    def lose_window(self, width):
        self.start()
        page = opening()
        self.send(page)
        self.expect(page, "attached")
        self.send(dict(op="resize", id=page["id"], width=width, height=400))
        for _ in range(4):
            if self.read(self.guest.stderr) == b"shell gone\n":
                return
        self.fail("fixture did not remove the shell")

    def test_quit_before_pool_start_skips_attachment(self):
        self.start("--quit-before-start")
        self.send(opening())
        self.assertFalse(select.select([self.guest.stdout], [], [], 0.5)[0])
        self.assertEqual(self.finish(), [])

    @unittest.skipIf(DOCUMENT_HOST, "The independent helper has no browser window")
    def test_quit_suspends_window_checks(self):
        self.lose_window(20)
        # Keep stdin open past multiple window polls during quit.
        with self.assertRaises(subprocess.TimeoutExpired):
            self.guest.wait(timeout=0.4)
        self.finish()

    @unittest.skipIf(DOCUMENT_HOST, "The independent helper has no browser window")
    def test_unexpected_window_loss_is_fatal(self):
        self.lose_window(19)
        self.assertEqual(self.guest.wait(timeout=3), 37)

    @unittest.skipIf(DOCUMENT_HOST, "The independent helper has no browser window")
    def test_cancelled_quit_restores_window_checks(self):
        self.lose_window(21)
        self.assertEqual(self.guest.wait(timeout=3), 37)

    def test_invalid_commands(self):
        valid = opening()
        malformed = [dict(op="unknown"), dict(reader=1), dict(reader=None), dict(unexpected=True),
                     dict(id=str(uuid.uuid4()).upper()), dict(width=True), dict(height=2.5),
                     dict(width=0), dict(height=4097), dict(token="AA"*32), dict(token="ab")]
        malformed.extend([dict(reader=True), dict(url=READER), dict(url=PLAYER, reader=True),
                          dict(playerURL=EMBED), dict(url=PLAYER, reader=True, playerURL=EMBED+"&extra=1"),
                          dict(url=PLAYER, reader=True, playerURL=EMBED.replace(".com/", ".com.example/"))])
        for url in ["http://127.0.0.1:8080/", URL+"#fragment", URL+"/", URL.upper(),
                    URL+"../", URL.replace("athena-chat", "other"), URL+"?a#fragment"]:
            malformed.append(dict(url=url))
        frames = [frame(opening(**fields)) for fields in malformed]
        frames.extend([frame(valid).decode().strip().encode("utf-16-le")+b"\n", frame(valid)*2, b" "*8192+b"\n", frame(valid)[:-1], b"\xff\n", b"\n"])
        for index, data in enumerate(frames):
            with self.subTest(case=index):
                result = subprocess.run([GUEST], input=data, capture_output=True, timeout=3)
                self.assertEqual(result.returncode, 54, result.stderr)
                self.assertEqual(result.stdout, b"")


if __name__ == "__main__":
    unittest.main()
