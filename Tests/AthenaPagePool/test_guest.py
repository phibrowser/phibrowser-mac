"""Run the production Swift pipe loop with the isolated bridge substitute."""

import json
import select
import subprocess
import sys
import unittest
import uuid


GUEST = sys.argv.pop(1)
URL = f"http://127.0.0.1:8080/{str(uuid.uuid4()).upper()}/index.html"


def opening(**kwargs):
    packet = dict(op="open", id=str(uuid.uuid4()), token="af"*32,
                  width=1, height=4096, reader=False, url=URL)
    return dict(packet, **kwargs)


def frame(packet):
    return json.dumps(packet).encode() + b"\n"


class PagePoolTests(unittest.TestCase):
    def start(self):
        self.guest = subprocess.Popen([GUEST], bufsize=0, stdin=subprocess.PIPE,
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
        first, second = opening(), opening(reader=True, url=URL+"?a=b%20c")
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

    def test_invalid_commands(self):
        valid = opening()
        malformed = [dict(op="unknown"), dict(reader=1), dict(reader=None), dict(unexpected=True),
                     dict(id=str(uuid.uuid4()).upper()), dict(width=True), dict(height=2.5),
                     dict(width=0), dict(height=4097), dict(token="AA"*32), dict(token="ab")]
        for url in [URL.replace("127.0.0.1", host) for host in ("localhost", "user@127.0.0.1")]+[
                URL+"#fragment", URL+"/", URL.lower(), URL.replace("8080", "0"),
                URL.replace("8080", "65536"), URL.replace("/index", "/../index")]:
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
