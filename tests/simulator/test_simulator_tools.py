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
import guide
import seal
import spad

LOG = ROOT / "tests" / "Fixtures" / "invented-road.spadlog"
GOOD = {"event": "ready", "screen": "drive-map", "hasToken": True, "styleLoaded": True, "mapIdle": True, "live": True, "packets": 9, "overlay": 1.0, "age": .1,
        "needsPairing": False, "map": [0, 0, 60, 36], "hasLocation": True, "routes": 2, "navigating": True, "road": "painted", "ownCarWhole": True, "ownCarOnRoad": True}


TIMING = {"event": "timing", "seconds": 1.0, "optimised": True, "frames": 60, "fps": 59.8, "mapFps": 41.0, "gapMiddle": 16.7, "gapWorst": 640.0, "gapsOver25": 3, "gapsOver50": 1, "own": 1.2, "ownWorst": 5.0,
          "parts": {"shapes": [.2, .4], "sending": [.7, 2.0]}, "packets": 20, "lateMiddle": .4, "lateWorst": 610.0, "sources": 3.0, "shapesLate": 21.0, "shapesLateWorst": 60.0, "uneven": .3, "unevenWorst": 3.0, "viewUpdates": 2, "laneReads": 1, "laneParts": 6, "laneShapes": 240, "laneShapesMost": 260, "laneReadWorst": 90.0,
          "map": {"render": 21.5, "renderWorst": 600.0, "drawCalls": 900, "upload": 1.0, "shadows": 4.0, "groups": [{"name": "3D", "ms": 9.0}], "layers": [{"name": "building", "ms": 4.0}]}}


def png(path, colour, size=(60, 130)):
  rows = b"".join(b"\0" + b"".join(bytes(colour(x, y)) for x in range(size[0])) for y in range(size[1]))
  chunk = lambda name, data: struct.pack(">I", len(data)) + name + data + struct.pack(">I", zlib.crc32(name + data))
  Path(path).write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", *size, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


class App:
  """What the app does on its end, as far as the Mac can see."""
  sent = None                                                      # the last packet before it was sealed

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
          self.say({**self.state, **self.guidance()})
        if kind == 2 and self.messages[-1][2]["do"] == "timing" and not self.messages[-1][2].get("start"):
          self.say(TIMING)
        if kind == 2 and self.messages[-1][2]["do"] == "go":
          self.say({"event": "note", "text": "Guidance has started"})
        if kind == 2 and self.messages[-1][2]["do"] in ("destination", "via"):
          self.route = self.answer(self.messages[-1][2])
          self.say(self.route)
    except (OSError, ValueError):
      pass

  def answer(self, asked):
    if "document" not in asked:
      return {"event": "route", "points": [[1, 1], [1.001, 1], [1.001, 1.001]], "steps": []}
    route = json.loads(asked["document"])["routes"][0]
    steps = route["legs"][0]["steps"]
    return {"event": "route", "points": [[lat, lon] for lon, lat in route["geometry"]["coordinates"]],
            "steps": [{"type": after["maneuver"]["type"], "modifier": "", "text": after["maneuver"]["instruction"], "distance": step["distance"]} for step, after in zip(steps, steps[1:])]}

  def guidance(self):
    """The next maneuver, worked out as the app does: on to the one after it within 35 m of its place."""
    if not App.sent or not (getattr(self, "route", None) or {}).get("steps"):
      return {}
    route, here = guide.Route(self.route), spad.Packet(App.sent)
    along = route.place((here.latitude, here.longitude))[0]
    return {"instruction": next((text for end, _, text in route.steps if end > along + 35), ""), "routeDrawn": True, "reroutes": 0}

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

  def test_the_next_moment_plays_on_from_this_one(self):
    app = self.app()
    with mock.patch.multiple(comma, RUN_IN=3, STEADY=.2):
      self.comma.seek(self.log, 30, now=29)
      time.sleep(.1)
      self.assertEqual((len(app.packets()), [c["do"] for c in app.commands()]), (20, ["pace", "pace"]))
      self.comma.seek(self.log, 29, now=30)
    self.assertEqual(app.commands()[2]["do"], "restart", "back in time, or far ahead, starts again")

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


class Guiding(unittest.TestCase):
  def setUp(self):
    self.drive = [(at, spad.Packet(data)) for at, data in spad.read(LOG)]
    self.fixes = guide.track(self.drive)
    self.end = guide.beyond(self.fixes)

  def test_the_turns(self):
    turn, = guide.turns(self.drive)
    self.assertTrue(18 < turn.start < turn.middle < turn.end < 27)
    self.assertAlmostEqual(turn.angle, 38, delta=3)
    self.assertEqual(guide.turns(self.drive, 45), [])

  def test_the_route_is_the_road_that_was_driven(self):
    route = guide.Route(App.answer(None, {"document": json.dumps(guide.document(self.drive, self.fixes, self.end))}))
    self.assertEqual(route.strays(self.fixes), [])
    self.assertEqual([kind for _, kind, _ in route.steps], ["turn", "arrive"])
    turn = route.steps[0][0]
    self.assertEqual(route.says(turn - 200), {"Turn right onto Invented Road"})
    self.assertEqual(len(route.says(turn - 35)), 2, "either one just where it changes")
    self.assertEqual(route.says(turn), {"You have arrived"})
    along = [along for _, along, _ in route.follow(self.fixes)]
    self.assertEqual(along, sorted(along))
    straight = guide.Route({"points": [self.fixes[0].place, guide.offset(self.fixes[0].place, 2000, self.fixes[0].heading)], "steps": []})
    self.assertGreater(straight.strays(self.fixes)[0], 20, "it goes straight on where the drive turned")
    back = guide.Route({"points": [self.end, *(fix.place for fix in reversed(self.fixes))], "steps": []})
    self.assertTrue(back.strays(self.fixes), "the other way along the same road isn't the same route")

  def test_places_to_pass(self):
    places = guide.through(self.fixes, self.end)
    self.assertEqual(tuple(places[-1][:2]), self.end)
    self.assertTrue(4 < len(places) <= 9)
    self.assertTrue(all(0 <= way < 360 for _, _, way in places))

  def test_fast_except_where_it_matters(self):
    self.assertEqual(guide.runs(0, 60), [(0, 58, 5), (58, 60, 1)])
    self.assertEqual(guide.runs(0, 60, [(20, 28)]), [(0, 20, 5), (20, 28, 1), (28, 58, 5), (58, 60, 1)])
    self.assertEqual(guide.runs(20, 60, [(10, 24), (50, 59)]), [(20, 24, 1), (24, 50, 5), (50, 60, 1)])
    self.assertEqual(guide.runs(59, 60), [(59, 60, 1)])
    route = guide.Route(App.answer(None, {"document": json.dumps(guide.document(self.drive, self.fixes, self.end))}))
    (start, end), = guide.slowly(self.fixes, route)
    turn, = guide.turns(self.drive)
    self.assertTrue(start < turn.start < end < start + 15)

  def test_few_moments_that_show_the_most(self):
    log = spad.read(LOG)
    self.assertLessEqual(len(spad.few(log)), 4)
    self.assertLessEqual({"brake-lights", "bend", "lane-change"}, {moment.name for moment in spad.few(log)})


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
      seal_one = seal.Session.seal

      def sealed(session, data):
        App.sent = data
        return seal_one(session, data)

      with mock.patch.object(seal.Session, "seal", sealed), mock.patch.object(guide, "runs", lambda start, end, slow: [(start, end, 40)]), mock.patch.multiple(capture, run=mac.run, BUILD=build, TOKEN=secret), mock.patch.multiple(comma, RUN_IN=.4, STEADY=.2), mock.patch.object(comma.Phone, "move", lambda phone, *place: moved.append(place)), \
           mock.patch.object(capture.time, "sleep", lambda seconds: time.monotonic()), mock.patch.object(sys, "argv", ["capture.py", *words, "--no-build", "--port", "0", "--out", folder + "/out"]), \
           contextlib.redirect_stdout(printed):
        code = capture.main()
      return code, json.loads((Path(folder) / "out/captures.json").read_text()), printed.getvalue(), mac, moved, sorted(os.listdir(folder + "/out"))

  def test_a_drive(self):
    code, shots, printed, mac, moved, files = self.capture("drive", str(LOG), "--ios", "26", "--at", "20", "--at", "44", "--look", "dark", "--full")
    self.assertEqual((code, len(shots), {shot["verdict"] for shot in shots}), (0, 4, {"GOOD"}))
    self.assertEqual(files, sorted([shot["file"] for shot in shots] + ["captures.json"]))
    launches = [(words, env) for words, env in mac.calls if "launch" in words]
    self.assertEqual([words[words.index("-adas-screen") + 1] for words, _ in launches], ["drive-map", "car-map"])
    self.assertIn("OLD", launches[0][0])
    self.assertTrue(launches[0][1]["SIMCTL_CHILD_ADAS_MAPBOX_TOKEN"])
    self.assertNotIn("pk.", printed + json.dumps(shots) + json.dumps([words for words, _ in mac.calls]), "the token shows nowhere")
    self.assertEqual({shot["shows"] for shot in shots}, {"invented road, nothing real"})
    self.assertTrue(moved)

  def test_a_drive_is_short_unless_asked(self):
    code, shots, _, mac, *_ = self.capture("drive", str(LOG))
    self.assertEqual((code, len(mac.apps)), (0, 1), "one screen in one look, from one start of the app")
    self.assertTrue(2 < len(shots) <= 4)
    self.assertTrue(all("-car-map-light-" in shot["file"] for shot in shots))

  def test_where_the_time_goes(self):
    code, printed, mac = self.timing("--at", "20", "--seconds", "1", "--whole")
    self.assertEqual(code, 0, printed)
    for words in ("Build: optimised", "Mapbox 41.0", "640.0 ms at worst", "handing them to Mapbox: 0.7 ms", "slowest layers: building 4.00 ms", "610.0 ms at worst. They left this Mac", "went through the whole drive"):
      self.assertIn(words, printed)
    asked = [message for _, kind, message in mac.apps[0].messages if kind == 2]
    self.assertEqual([message.get("start") for message in asked if message["do"] == "timing"], [True, None])
    self.assertLess(printed.index("handing them"), printed.index("shapes of the path"), "the largest first")

  def test_why_a_frame_was_late(self):
    answer = {**TIMING, "seconds": 20.0, "frames": 103, "lateWith": {"lanesCame": [1, 10], "mapFrame": [1, 50]},
              "late": [{"ago": 5.0, "ms": 60.3, "with": ["lanesCame"]}, {"ago": 3.0, "ms": 30.0, "with": []}, {"ago": 1.0, "ms": 26.0, "with": ["mapFrame"]}]}
    lines = capture.why_late(answer, [(94.9, .137), (97.5, .1), (98.99, .137)], 100.0)
    self.assertEqual(lines[0], "Late frames, over 25 ms: 3. What happened in them, and in the 99 others:")
    text = "\n".join(lines)
    for words in ("handed over its lanes: 1 of 3, and 10% of the others", "was being moved: 2 of 3, and 2% of the time", "nothing that the app or this Mac noticed: 1",
                  "60.3 ms: Mapbox handed over its lanes, the simulated phone was being moved", "30.0 ms: nothing noticed"):
      self.assertIn(words, text)
    self.assertEqual(capture.why_late(TIMING, [], 1.0), ["Late frames, over 25 ms: none"])

  def test_a_crash_on_the_way_is_noticed(self):
    code, printed, _ = self.timing("--at", "20", "--seconds", "1", "--whole", crash=30)
    self.assertEqual(code, 1)
    self.assertRegex(printed, r"The app stopped about (29|3[0-9]|4[0-9]) s into the log")

  def timing(self, *words, crash=None):
    with tempfile.TemporaryDirectory() as folder:
      mac, build, printed = Mac(folder), Path(folder) / "build", io.StringIO()
      (build / "Build/Products/Debug-iphonesimulator/GalaxyBluetooth.app").mkdir(parents=True)
      send = comma.Comma.packet

      def packet(sender, data):
        if crash and crash <= sender.reached < crash + 10 and any(kind == 2 and message == {"do": "timing"} for _, kind, message in mac.apps[0].messages):
          with contextlib.suppress(OSError):
            mac.apps[0].link.shutdown(socket.SHUT_RDWR)
        return send(sender, data)

      with mock.patch.multiple(capture, run=mac.run, BUILD=build), mock.patch.object(comma, "QUICK", 40), mock.patch.object(comma.Comma, "packet", packet), \
           mock.patch.object(comma.Phone, "move", lambda *_: None), mock.patch.object(sys, "argv", ["capture.py", "timing", str(LOG), "--no-build", "--port", "0", *words]), contextlib.redirect_stdout(printed):
        return capture.main(), printed.getvalue(), mac

  def test_what_the_picture_itself_shows(self):
    grey, bare, cyan = capture.ROAD, (243, 240, 239), (80, 225, 235)
    def scene(road, path):
      return [[cyan if path and 45 <= x <= 54 and 40 <= y <= 72 else grey if road[0] <= x <= road[1] else bare for x in range(100)] for y in range(100)]
    state = {**GOOD, "pathReach": 40, "pathTone": "clear"}
    self.assertEqual(capture.looks([row for row in scene((30, 70), True)][::2], state, "light"), [])
    self.assertIn("isn't road", capture.looks(scene((30, 50), True)[::2], state, "light")[0])
    self.assertIn("path doesn't show", capture.looks(scene((30, 70), False)[::2], state, "light")[0])
    self.assertEqual(capture.looks(scene((30, 50), False)[::2], state, "dark"), [])
    # Under a bridge the path may be hidden, but only where the app says so.
    self.assertEqual(capture.looks(scene((30, 70), False)[::2], {**state, "pathShown": 7.5}, "light"), [])
    self.assertIn("path doesn't show", capture.looks(scene((30, 70), False)[::2], {**state, "pathShown": 25}, "light")[0])
    self.assertIn("hides the path, 8 m of it are left", comma.remarks({**state, "pathShown": 7.6})[1])
    self.assertEqual(comma.remarks({**state, "pathShown": 40}), ["road: painted"])

  def test_standing_cars_and_what_the_lanes_say(self):
    line = comma.remarks({**GOOD, "standing": [{"ahead": 26, "left": 8.1, "drawn": "towards us", "lanes": "nothing"}]})[1]
    self.assertEqual(line, "a car stands 26 m ahead and 8.1 m to the left, drawn facing towards us. The lanes there say: nothing")

  def test_lanes_that_came_late_are_played_again(self):
    late = iter([2, 1, 0])
    with mock.patch.object(comma.Comma, "ready", lambda *_: {**GOOD, "lateLaneTiles": next(late)}):
      code, shots, printed, *_ = self.capture("drive", str(LOG), "--at", "20", "--look", "light", "--screen", "drive-map")
    self.assertEqual((code, len(shots), printed.count("once more")), (0, 1, 2))

  def test_a_missing_path_on_a_raised_road_is_tried_the_other_way(self):
    with mock.patch.object(capture, "looks", lambda rows, state, look: [capture.NO_PATH]), mock.patch.dict(GOOD, roadHeight=1.9):
      code, shots, printed, mac, *_ = self.capture("drive", str(LOG), "--at", "20")
    self.assertEqual((code, len(shots), shots[1]["file"].endswith("-blocks.png")), (1, 2, True))
    self.assertIn("blocks", [words for words, _ in mac.calls if "launch" in words][-1])

  def test_a_comparison_is_one_more_picture(self):
    code, shots, _, mac, *_ = self.capture("drive", str(LOG), "--at", "20", "--at", "44", "--compare")
    self.assertEqual((len(shots), shots[2]["file"].endswith("020.0s-chosen-own.png")), (3, True))
    self.assertEqual([words[-1] for words, _ in mac.calls if "launch" in words][-1], "own")

  def test_a_bad_picture_is_called_bad(self):
    code, shots, *_ = self.capture("drive", str(LOG), "--at", "20", "--look", "light", "--screen", "drive-map", picture=lambda x, y: (0, 0, 0))
    self.assertEqual((code, shots[0]["verdict"], shots[0]["why"]), (1, "BAD", ["the picture is one flat colour"]))

  def test_what_the_app_sees_wrong_is_bad(self):
    for change, word in (({"ownCarWhole": False}, "cut off"), ({"ownCarOnRoad": False}, "isn't on a road"), ({"roadGap": 12.5}, "hole"), ({"lateLaneTiles": 2}, "still loading")):
      self.assertIn(word, "; ".join(comma.problems({**GOOD, **change}, "drive-map")))
      self.assertIn(word, "; ".join(comma.problems({**GOOD, **change}, "navigation", guided=True)))
      self.assertEqual(comma.problems({**GOOD, **change}, "navigation"), [])
    self.assertEqual(comma.remarks({**GOOD, "carsOffRoad": 2})[0], "road: painted")
    self.assertIn("2 other cars", comma.remarks({**GOOD, "carsOffRoad": 2})[1])
    lanes = {**GOOD, "road": "painted", "laneSetting": "on", "zoom": 18.7, "laneDetail": "the lane tiles can't be read", "laneProblem": "no tiles"}
    self.assertEqual(comma.problems(lanes, "car-map"), [])
    line, = comma.remarks(lanes)
    for word in ("Mapbox's drawing on", "18.7", "can't be read", "first problem: no tiles"):
      self.assertIn(word, line)
    raised = comma.remarks({**GOOD, "roadHeight": 1.9, "laneTurn": -1.2, "leadFromLane": [1.6, .7]})
    self.assertEqual(raised[-2:], ["1.9 m above the ground", "turned -1.2 degrees onto the lane, which puts the lead 0.7 m from the middle of its lane instead of 1.6"])
    self.assertIn("neither lanes nor paint", "; ".join(comma.problems({**GOOD, "road": "plain"}, "car-map")))
    self.assertIn("the path isn't drawn", comma.problems({**GOOD, "pathDrawn": False, "pathReach": 40}, "car-map"))

  def test_a_drive_with_directions(self):
    code, shots, printed, mac, *_ = self.capture("guided", str(LOG), "--screen", "navigation", "--road", "own")
    self.assertEqual((code, {shot["verdict"] for shot in shots}, [shot["why"] for shot in shots if shot["why"]]), (0, {"GOOD"}, []))
    self.assertLessEqual({"before-1-turn", "lane-change"}, {shot["file"].split("s-", 1)[1][:-4] for shot in shots})
    self.assertEqual([c["do"] for c in mac.apps[0].commands() if c["do"] not in ("settle", "pace")], ["destination", "keep", "go", "end"])
    self.assertNotIn("Invented Road", json.dumps(shots) + printed, "no street names in what is kept")
    self.assertEqual(next(words for words, _ in mac.calls if "launch" in words)[-1], "own")

  def test_directions_that_go_wrong(self):
    wrong = lambda **change: self.capture("guided", str(LOG), "--screen", "car-map", "--at", "30", state={**GOOD, **change})
    with mock.patch.object(App, "guidance", lambda app: {"instruction": "Turn left", "routeDrawn": False, "reroutes": 1}):
      code, shots, *_ = wrong()
    self.assertEqual((code, len(shots)), (1, 1))
    for word in ("banner", "isn't drawn", "asked for a new one"):
      self.assertIn(word, "; ".join(shots[0]["why"]))
    self.assertIn("guidance is not running", wrong(navigating=False)[1][0]["why"])
    # A router with another road in mind: asked once more through the drive's own places, then given up as bad.
    code, shots, printed, mac, *_ = self.capture("guided", str(LOG), "--screen", "car-map", "--route", "router")
    self.assertEqual([c["do"] for c in mac.apps[0].commands() if c["do"] != "settle"], ["destination", "via"])
    self.assertIn("leaves the road that was driven", shots[0]["why"][0])
    self.assertEqual(code, 1)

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
