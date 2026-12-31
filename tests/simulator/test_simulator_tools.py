"""The Mac's side of the simulator link, without a Mac: python3 -m unittest discover -s tests/simulator"""
import contextlib
import io
import json
import os
import socket
import struct
import sys
import tempfile
import threading
import time
import types
import unittest
import zlib
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "tools" / "simulator"))
import capture
import comma
import seal
import spad

LOG = ROOT / "tests" / "Fixtures" / "invented-road.spadlog"
GOOD = {"event": "ready", "screen": "drive-map", "hasToken": True, "styleLoaded": True, "mapIdle": True, "live": True, "packets": 9, "overlay": 1.0, "age": .1,
        "needsPairing": False, "map": [0, 0, 60, 36], "hasLocation": True, "routes": 2, "navigating": True}


def png(path, colour, size=(60, 130)):
  rows = b"".join(b"\0" + b"".join(bytes(colour(x, y)) for x in range(size[0])) for y in range(size[1]))
  chunk = lambda name, data: struct.pack(">I", len(data)) + name + data + struct.pack(">I", zlib.crc32(name + data))
  Path(path).write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", *size, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


class App:
  """What the app does on its end, as far as the Mac can see."""

  def __init__(self, port, state=GOOD):
    self.messages, self.state = [], state
    self.link = socket.create_connection(("127.0.0.1", port))
    self.say({"event": "hello"})
    threading.Thread(target=self.listen, daemon=True).start()

  def say(self, values):
    self.link.sendall(json.dumps(values).encode() + b"\n")

  def listen(self):
    stream = self.link.makefile("rb")
    try:
      while head := stream.read(3):
        kind, size = struct.unpack("<BH", head)
        data = stream.read(size)
        self.messages.append((time.monotonic(), kind, data if kind == 1 else json.loads(data)))
        if kind == 2 and self.messages[-1][2]["do"] == "settle":
          self.say(self.state)
        if kind == 2 and self.messages[-1][2]["do"] == "destination":
          self.say({"event": "route", "points": [[1, 1], [1.001, 1], [1.001, 1.001]]})
    except (OSError, ValueError):
      pass

  def packets(self):
    return [(at, data) for at, kind, data in self.messages if kind == 1 and len(data) == 180]

  def commands(self):
    return [data for _, kind, data in self.messages if kind == 2]


def counter(packet):
  return struct.unpack_from("<I", packet, 10)[0]


class Sealing(unittest.TestCase):
  def test_same_bytes_as_the_plugin(self):
    h = bytes.fromhex                                              # the plan's example, also in ADASTests.swift
    session = seal.Session(h("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"), h("a0a1a2a3a4a5a6a7a8a9aaabacadaeaf"),
                           h("202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f"), 7)
    self.assertEqual(session.key_packet.hex(), "535041450102a0a1a2a3a4a5a6a7a8a9aaabacadaeaf14b5771115325c27aea501ff55230033df3bfcbc4d81577710678ec0b494ac0cde5362e90c58ac92388e9d5ed8a79fcb")
    spad_packet = h("5350414401f1020140e20100d00715cd5b074f9721c5393000000200060012002800500096001801e5ccb400b600be00cd00f00036014cff4eff56ff65ff88ffceff022100de0d14006afff9003d02c90498fe2800ff004c1dfa00aa056400787878780028507878780104009600")
    self.assertEqual(session.seal(spad_packet).hex(), "535041450101a0a1a2a307000000fc3166eb99a38926510692e6abb7b9a663725580d94fbee4dacf352d0ae0f55731c222a5668ee2ad45aa16ebbf2f49e2b12a532d8c667f2b928abf01f923a9f853957165bcd86dda819741d0aa767a25ddebf345f45ccc43f86b5b7f028acc777613627020b891101242fafe48173044f346af54113919f78232200e6cb98fc991896fbb48f3c6524023d544416e2530f4cf5cb747b812a64cddfbaf6d5e51e80684659230ba")
    self.assertEqual(session.counter, 8)

  def test_the_app_has_the_same_key(self):
    self.assertEqual(len(seal.LINK_KEY), 32)
    self.assertIn(f'Data("{seal.LINK_KEY.decode()}".utf8)', (ROOT / "GalaxyBluetooth" / "Navigation" / "ADASLink.swift").read_text())


class Logs(unittest.TestCase):
  def test_reading(self):
    log = spad.read(LOG)
    self.assertEqual(len(log), 1200)
    self.assertAlmostEqual(log[-1][0], 59.95, places=2)
    packets = [spad.Packet(data) for _, data in log]
    self.assertTrue(packets[0].brakes and packets[0].speed == 0 and packets[0].has_position)
    self.assertTrue(all(abs(p.latitude - 1) < .02 and abs(p.longitude - 1) < .02 for p in packets), "the invented road is at sea")
    with tempfile.TemporaryDirectory() as folder:
      other = Path(folder) / "other.spadlog"
      other.write_bytes(bytes(400))
      self.assertRaises(ValueError, spad.read, other)

  def test_moments(self):
    found = spad.moments(spad.read(LOG))
    self.assertLessEqual({"brake-lights", "lane-change", "bend"}, {moment.name for moment in found})
    self.assertEqual(found, sorted(found))
    log = dict(spad.read(LOG))
    self.assertTrue(spad.Packet(log[next(m.time for m in found if m.name == "brake-lights")]).brakes)

  def test_the_same_moment_again(self):
    data = spad.read(LOG)[300][1]
    first, later = spad.Packet(data), spad.Packet(spad.again(data, 2.5, 40))
    self.assertEqual((later.sequence - first.sequence, round(later.stamp - first.stamp, 3)), (40, 2.5))
    self.assertEqual(spad.again(data, 0, 0), data)


class Playing(unittest.TestCase):
  def setUp(self):
    self.comma = comma.Comma(0)
    self.log = spad.read(LOG)

  def tearDown(self):
    self.comma.close()

  def app(self, **options):
    app = App(self.comma.port, **options)
    self.assertIsNotNone(self.comma.wait("hello", 5))
    self.addCleanup(app.link.close)
    return app

  def test_only_this_mac(self):
    self.assertEqual(self.comma.listener.getsockname()[0], "127.0.0.1")

  def test_at_the_logs_own_times(self):
    app = self.app()
    self.comma.play(self.log, 10, 11)
    time.sleep(.1)
    packets = app.packets()
    self.assertEqual(len(packets), 20)
    self.assertAlmostEqual(packets[-1][0] - packets[0][0], .95, delta=.08)
    self.assertEqual([counter(data) for _, data in packets], list(range(20)))
    app.messages.clear()
    self.comma.play(self.log, 10, 12, rate=4)
    time.sleep(.1)
    self.assertAlmostEqual(app.packets()[-1][0] - app.packets()[0][0], .49, delta=.08)
    self.assertIn({"do": "pace", "rate": 4}, app.commands())

  def test_a_held_moment_stays_live(self):
    app, sent = self.app(), []
    self.comma.play(self.log, 20, 20.3)
    seal_one = self.comma.session.seal
    self.comma.session.seal = lambda data: sent.append(data) or seal_one(data)
    self.comma.hold()
    time.sleep(1.2)
    self.assertEqual(app.commands()[-1], {"do": "pace", "rate": 0})
    self.assertGreater(len(sent), 12)
    held = [spad.Packet(data) for data in sent]
    self.assertEqual({(p.latitude, p.longitude, p.speed) for p in held}, {(held[0].latitude, held[0].longitude, held[0].speed)})
    self.assertTrue(all(b.sequence == a.sequence + 1 and b.stamp > a.stamp for a, b in zip(held, held[1:])), "fresh numbers and times")
    counters = [counter(data) for _, data in app.packets()]
    self.assertEqual(counters, sorted(set(counters)))
    self.assertGreater(sum(kind == 1 and len(data) == 70 for _, kind, data in app.messages), 1, "the key comes again every second")

  def test_seeking_plays_the_past_first(self):
    app = self.app()
    with mock.patch.multiple(comma, RUN_IN=3, STEADY=.5):
      self.comma.seek(self.log, 30)
    time.sleep(.1)
    self.assertEqual(len(app.packets()), 60)
    self.assertEqual([c["do"] for c in app.commands()], ["restart", "pace", "pace"])

  def test_the_app_comes_back(self):
    self.app().link.close()
    self.comma.play(self.log, 0, .2)
    app = self.app()
    self.comma.play(self.log, 1, 1.2)
    time.sleep(.1)
    self.assertEqual(len(app.packets()), 4)

  def test_what_is_wrong(self):
    app = self.app()
    self.assertEqual(comma.problems(self.comma.ready(2), "drive-map"), [])
    for change, word in (({"hasToken": False}, "token"), ({"mapIdle": False}, "loading"), ({"live": False}, "live"), ({"overlay": .2}, "faded"), ({"needsPairing": True}, "open"), ({"styleLoaded": False}, "style")):
      self.assertIn(word, "; ".join(comma.problems({**GOOD, **change}, "drive-map")))
    self.assertEqual(comma.problems({**GOOD, "live": False, "packets": 0}, "navigation"), [], "the navigation page needs no packets")
    self.assertTrue(comma.problems(None, "drive-map"))


class Pictures(unittest.TestCase):
  def test_blank(self):
    with tempfile.TemporaryDirectory() as folder:
      path = Path(folder) / "a.png"
      for colour, blank in ((lambda x, y: (0, 0, 0), True), (lambda x, y: (240, 240, 238), True), (lambda x, y: (90 + x * 2, y, 200 - y), False)):
        png(path, colour)
        rows = capture.pixels(path)
        self.assertEqual((len(rows), len(rows[0]), rows[5][7]), (130, 60, tuple(colour(7, 5))))
        self.assertEqual(capture.is_blank(rows), blank)


class Mac:
  """Stands in for Xcode's tools: launching starts an App, and a screenshot is a drawn picture."""

  def __init__(self, folder, state=GOOD, picture=lambda x, y: (90 + x * 2, y, 200 - y)):
    self.folder, self.state, self.picture, self.apps, self.calls = Path(folder), state, picture, [], []

  def run(self, *command, check=True, quiet=False, env=None):
    self.calls.append(([str(part) for part in command], env))
    out, words = "", self.calls[-1][0]
    if "launch" in words:
      self.apps.append(App(int(words[words.index("-adas-port") + 1]), self.state))
    elif "screenshot" in words:
      png(words[-1], self.picture)
    elif words[0] == "sips" and "--out" in words:
      Path(words[-1]).write_bytes(Path(words[3]).read_bytes())
    elif "list" in words:
      out = json.dumps({"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-27-0": [{"name": "iPhone 18 Pro", "udid": "ONE", "state": "Shutdown"}, {"name": "iPhone 18", "udid": "TWO", "state": "Shutdown"}],
                                    "com.apple.CoreSimulator.SimRuntime.iOS-26-4": [{"name": "iPhone 17 Pro", "udid": "OLD", "state": "Shutdown"}]}})
    elif words[0].endswith("PlistBuddy"):
      out = "example.app\n"
    return types.SimpleNamespace(returncode=0, stdout=out, stderr="")


class Whole(unittest.TestCase):
  def capture(self, *words, **options):
    with tempfile.TemporaryDirectory() as folder:
      mac, build = Mac(folder, **options), Path(folder) / "build"
      (build / "Build/Products/Debug-iphonesimulator/GalaxyBluetooth.app").mkdir(parents=True)
      secret = Path(folder) / "token"
      secret.write_text("pk." + "invented0token\n")
      printed, moved = io.StringIO(), []
      with mock.patch.multiple(capture, run=mac.run, BUILD=build, TOKEN=secret), mock.patch.multiple(comma, RUN_IN=.4, STEADY=.2), mock.patch.object(comma.Phone, "move", lambda phone, *place: moved.append(place)), \
           mock.patch.object(capture.time, "sleep", lambda seconds: time.monotonic()), mock.patch.object(sys, "argv", ["capture.py", *words, "--no-build", "--port", "0", "--out", folder + "/out"]), \
           contextlib.redirect_stdout(printed):
        code = capture.main()
      return code, json.loads((Path(folder) / "out/captures.json").read_text()), printed.getvalue(), mac, moved, sorted(os.listdir(folder + "/out"))

  def test_a_drive(self):
    code, shots, printed, mac, moved, files = self.capture("drive", str(LOG), "--ios", "26", "--at", "20", "--at", "44", "--look", "dark")
    self.assertEqual((code, len(shots), {shot["verdict"] for shot in shots}), (0, 4, {"GOOD"}))
    self.assertEqual(files, sorted([shot["file"] for shot in shots] + ["captures.json"]))
    launches = [(words, env) for words, env in mac.calls if "launch" in words]
    self.assertEqual([words[words.index("-adas-screen") + 1] for words, _ in launches], ["drive-map", "car-map"])
    self.assertIn("OLD", launches[0][0])
    self.assertTrue(launches[0][1]["SIMCTL_CHILD_ADAS_MAPBOX_TOKEN"])
    self.assertNotIn("pk.", printed + json.dumps(shots) + json.dumps([words for words, _ in mac.calls]), "the token shows nowhere")
    self.assertEqual({shot["shows"] for shot in shots}, {"invented road, nothing real"})
    self.assertTrue(moved)

  def test_a_bad_picture_is_called_bad(self):
    code, shots, *_ = self.capture("drive", str(LOG), "--at", "20", "--look", "light", "--screen", "drive-map", picture=lambda x, y: (0, 0, 0))
    self.assertEqual((code, shots[0]["verdict"], shots[0]["why"]), (1, "BAD", ["the picture is one flat colour"]))

  def test_navigation(self):
    code, shots, printed, mac, moved, _ = self.capture("navigation", "--from=1,1", "--to=1.001,1.001", "--look", "light")
    self.assertEqual((code, len(shots)), (0, 5))
    self.assertEqual([c["do"] for c in mac.apps[0].commands() if c["do"] != "settle"], ["places", "destination", "go", "end"])
    self.assertNotIn("1.001", printed)
    self.assertGreater(len(moved), 5)

  def test_along(self):
    points = [(1, 1), (1.001, 1), (1.001, 1.001)]
    self.assertEqual(capture.along(points, 0), (1, 1))
    self.assertAlmostEqual(capture.along(points, 55.566)[0], 1.0005, places=6)
    self.assertEqual(capture.along(points, 9999), (1.001, 1.001))


if __name__ == "__main__":
  unittest.main()
