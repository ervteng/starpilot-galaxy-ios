#!/usr/bin/env python3
"""Builds the app, runs it in an iOS Simulator, drives it from this Mac and takes the pictures.

  python3 tools/simulator/capture.py check                                   what this Mac has, and what is missing
  python3 tools/simulator/capture.py build --ios 27                          build and install only
  python3 tools/simulator/capture.py drive ~/drives/mine.spadlog             the overlay at the log's four best moments
  python3 tools/simulator/capture.py guided ~/drives/mine.spadlog            the same drive with turn-by-turn directions running
  python3 tools/simulator/capture.py navigation --from LAT,LON --to LAT,LON  saved places, route preview and guidance
  python3 tools/simulator/capture.py watch ~/drives/mine.spadlog             live, until you type quit
  python3 tools/simulator/capture.py timing ~/drives/mine.spadlog --whole    how smoothly it runs and where the time goes, then the whole drive quickly. No pictures

drive and guided take a few pictures in a few minutes. --full takes every moment, on both screens, in light and dark, and is slow.
Pictures go to captures/, which git ignores. Each one is checked, and captures.json says GOOD or BAD and why.
See docs/simulator.md.
"""
import argparse
import datetime
import json
import os
import re
import statistics
import struct
import subprocess
import sys
import time
import zlib
from pathlib import Path

import comma as link
import guide
import spad

ROOT = Path(__file__).resolve().parents[2]
TOKEN = Path.home() / ".config" / "starpilot" / "mapbox-token"
BUILD = ROOT / "build" / "simulator"
# Swift code without optimisation is many times slower, Mapbox's Swift packages included, and that shows as lag. This keeps DEBUG and with it the link to the Mac.
FAST = ["SWIFT_OPTIMIZATION_LEVEL=-O", "SWIFT_COMPILATION_MODE=wholemodule"]
HELD = "Held for the picture, so the app stands still on purpose. `watch` plays without stopping"
SHOWS_PLACES = "real map: roads, place names and buildings around the route"


def run(*command, check=True, quiet=False, env=None):
  if not quiet:
    print("$", " ".join(map(str, command)), flush=True)
  done = subprocess.run(list(map(str, command)), text=True, capture_output=quiet, env=env)
  if check and done.returncode:
    raise SystemExit(f"This step failed ({done.returncode}): {' '.join(map(str, command[:4]))}\n{(done.stderr or '')[-2000:]}")
  return done


def simctl(*command, **options):
  return run("xcrun", "simctl", *command, **{"quiet": True, **options})


def token():
  """The Mapbox public token, which its owner put in a file. Never print it."""
  text = TOKEN.read_text().strip() if TOKEN.is_file() else ""
  return text if re.fullmatch(r"pk\.[A-Za-z0-9._-]{10,}", text) else None


def runtimes():
  """{26: [(version, udid, name, state)]}: the iPhones of each installed iOS."""
  found = {}
  for runtime, devices in json.loads(simctl("list", "devices", "available", "-j").stdout)["devices"].items():
    match = re.search(r"\.iOS-(\d+)-(\d+)", runtime)
    if match:
      for device in devices:
        if device["name"].startswith("iPhone"):
          found.setdefault(int(match[1]), []).append(((int(match[1]), int(match[2])), device["udid"], device["name"], device["state"]))
  return found


def pick(args):
  phones = runtimes()
  if args.udid:
    return next((phone for group in phones.values() for phone in group if phone[1] == args.udid), None) or sys.exit("No available iPhone simulator has this UDID")
  if args.ios not in phones:
    sys.exit(f"There is no iPhone simulator with iOS {args.ios}. Installed: {sorted(phones) or 'none'}. In Xcode: Settings > Components")
  group = phones[args.ios]
  # A plain Pro has a common size. Else whatever is there.
  return max(group, key=lambda phone: (phone[3] == "Booted", bool(re.fullmatch(r"iPhone \d+ Pro", phone[2])), phone[0], phone[2]))


def build(phone, args):
  common = ["-project", ROOT / "GalaxyBluetooth.xcodeproj", "-scheme", "GalaxyBluetooth", "-derivedDataPath", BUILD]
  app = BUILD / "Build" / "Products" / "Debug-iphonesimulator" / "GalaxyBluetooth.app"
  if not args.no_build:
    BUILD.mkdir(parents=True, exist_ok=True)
    log = BUILD / "xcodebuild.log"
    run("xcodebuild", "-resolvePackageDependencies", "-onlyUsePackageVersionsFromResolvedFile", *common)
    print(f"Building. The whole log goes to {log.relative_to(ROOT)}", flush=True)
    with log.open("w") as out:
      done = subprocess.run(list(map(str, ["xcodebuild", *common, "-configuration", "Debug", "-destination", f"platform=iOS Simulator,id={phone[1]}", *([] if args.unoptimised else FAST), "build"])), stdout=out, stderr=subprocess.STDOUT)
    if done.returncode:
      lines = list(dict.fromkeys(line for line in log.read_text(errors="replace").splitlines() if re.search(r"\berror:", line)))
      print("\n".join(lines[:40]))
      raise SystemExit(f"The build failed with {len(lines)} errors. docs/simulator.md says how to fix them")
  if not app.is_dir():
    raise SystemExit("The app isn't built yet. Run this without --no-build")
  simctl("bootstatus", phone[1], "-b", quiet=False)
  simctl("install", phone[1], app)
  bundle = run("/usr/libexec/PlistBuddy", "-c", "Print CFBundleIdentifier", app / "Info.plist", quiet=True).stdout.strip()
  simctl("privacy", phone[1], "grant", "location-always", bundle)
  simctl("status_bar", phone[1], "override", "--time", "9:41", "--batteryState", "charged", "--batteryLevel", "100", "--cellularBars", "4", "--wifiBars", "3", check=False)
  return bundle


def launch(phone, bundle, comma, screen, look, road="auto", blocks=False):
  simctl("ui", phone[1], "appearance", look)
  settings = {"adas-port": comma.port, "adas-screen": screen, "galaxy.app.appearance": look, "galaxy.app.navigationEnabled": "YES", "galaxy.app.language": "en",
              "navigation.mapboxEnabled": "YES", "navigation.mapboxSetupSeen": "YES", "navigation.usePhoneOnlyDirections": "YES", "navigation.phoneRouter": "Automatic",
              "navigation.calendar.promptHidden": "YES", "adas.enabled": "YES", **({"adas-raise": "blocks"} if blocks else {}), **({"adas-road": road} if road != "auto" else {})}
  while not comma.events.empty():
    comma.events.get()
  # The token travels in the environment, which this command doesn't print.
  simctl("launch", "--terminate-running-process", phone[1], bundle, *(part for key, value in settings.items() for part in (f"-{key}", value)),
         env={**os.environ, **({"SIMCTL_CHILD_ADAS_MAPBOX_TOKEN": token()} if token() else {})})
  if comma.wait("hello", 40) is None:
    raise SystemExit("The app started but never connected. Look for a crash: xcrun simctl spawn booted log show --last 2m --predicate 'process == \"GalaxyBluetooth\"'")


# Checking a picture

def pixels(path):
  """Rows of (r, g, b) from a small PNG, 8 or 16 bits deep."""
  data = Path(path).read_bytes()
  width, height, depth, kind, _, _, interlaced = struct.unpack(">IIBBBBB", data[16:29])
  channels = {0: 1, 2: 3, 4: 2, 6: 4}.get(kind)
  if data[:8] != b"\x89PNG\r\n\x1a\n" or channels is None or depth not in (8, 16) or interlaced:
    raise ValueError("a PNG of another kind")
  at, packed = 8, b""
  while at < len(data):
    size, name = struct.unpack(">I4s", data[at:at + 8])
    if name == b"IDAT":
      packed += data[at + 8:at + 8 + size]
    at += 12 + size
  raw, step = zlib.decompress(packed), channels * depth // 8
  length, last, rows = width * step, bytearray(width * step), []
  for y in range(height):
    way, line = raw[y * (length + 1)], bytearray(raw[y * (length + 1) + 1:(y + 1) * (length + 1)])
    for i in range(length):
      left, up, corner = line[i - step] if i >= step else 0, last[i], last[i - step] if i >= step else 0
      if way == 1:
        line[i] = line[i] + left & 255
      elif way == 2:
        line[i] = line[i] + up & 255
      elif way == 3:
        line[i] = line[i] + (left + up) // 2 & 255
      elif way == 4:
        guess = left + up - corner
        a, b, c = abs(guess - left), abs(guess - up), abs(guess - corner)
        line[i] = line[i] + (left if a <= b and a <= c else up if b <= c else corner) & 255
    last = line
    size = depth // 8
    rows.append([tuple(line[x * step + (k if channels > 2 else 0) * size] for k in range(3)) for x in range(width)])
  return rows


def is_blank(rows):
  """One flat colour nearly everywhere: no map, or a black screen."""
  points = [point for row in rows for point in row]
  light = [sum(point) / 3 for point in points]
  steps = [tuple(value // 12 for value in point) for point in points]
  return statistics.pstdev(light) < 5 or max(steps.count(colour) for colour in set(steps)) / len(steps) > .96


ROAD, NEAR = (185, 191, 212), 48
NO_PATH = "the path doesn't show in the picture"


def looks(rows, state, look):
  """What the picture itself shows, by day and on a wide screen: road on both sides of our car, and the path ahead of it."""
  height, width = len(rows), len(rows[0])
  if not state or width < height or look != "light":
    return []
  bad, at = [], lambda x, y: rows[min(height - 1, int(y * height))][min(width - 1, int(x * width))]
  beside = [any(max(abs(a - b) for a, b in zip(at(.5 + side * dx, .77), ROAD)) < NEAR for dx in (.032, .038, .044)) for side in (-1, 1)]
  if not all(beside):
    bad.append("the ground beside our car isn't road in the picture")
  # A road above can hide the path, and the app says how much of it is left. What it says must show, does have to show.
  if state.get("pathReach", 0) > 15 and state.get("pathShown", 40) > link.HIDDEN and state.get("pathTone") == "clear":
    ahead = [at(.5 + dx / 100, y / 100) for y in range(45, 73) for dx in range(-25, 26)]
    if sum(b > r + 45 and g > r + 45 and g > b - 45 for r, g, b in ahead) < 4:
      bad.append(NO_PATH)
  return bad


def picture(phone, path, state, screen, look="", guided=False):
  bad = link.problems(state, screen, guided)
  shot = simctl("io", phone[1], "screenshot", "--type=png", path, check=False)
  if shot.returncode or not path.is_file():
    return bad + ["the screenshot failed"]
  if screen == "car-map" and state and state["map"][2] > 0:         # the map is in the middle, so a centred cut is enough
    run("sips", "--cropToHeightWidth", state["map"][3], state["map"][2], path, quiet=True, check=False)
  small = path.with_suffix(".small.png")
  run("sips", "-Z", "120", path, "--out", small, quiet=True, check=False)
  try:
    rows = pixels(small)
    if is_blank(rows):
      bad.append("the picture is one flat colour")
    elif screen in ("drive-map", "car-map"):
      bad += looks(rows, state, look)
  except (OSError, ValueError, zlib.error) as error:
    bad.append(f"the picture could not be checked ({error}): look at it")
  small.unlink(missing_ok=True)
  return bad


class Album:
  def __init__(self, args, phone, invented=False):
    self.folder = args.out or ROOT / "captures" / datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    self.folder.mkdir(parents=True, exist_ok=True)
    self.ios, self.name, self.places, self.shots = ".".join(map(str, phone[0])), phone[2], "invented road, nothing real" if invented else SHOWS_PLACES, []

  def add(self, path, about, bad, state):
    self.shots.append({"file": path.name, "about": about, "verdict": "BAD" if bad else "GOOD", "why": bad, "look": link.remarks(state), "shows": self.places, "ios": self.ios, "simulator": self.name, "app": state})
    print(f"{'BAD ' if bad else 'GOOD'} {path.name}: {'; '.join([*(bad or [about]), *link.remarks(state)])}", flush=True)

  def close(self):
    path = self.folder / "captures.json"
    old = json.loads(path.read_text()) if path.is_file() else []
    path.write_text(json.dumps(old + self.shots, indent=1))
    bad = sum(shot["verdict"] == "BAD" for shot in self.shots)
    print(f"\n{len(self.shots) - bad} good, {bad} bad, in {self.folder}\nThey show: {self.places}. The app's owner decides which of them leave this Mac.")
    return 1 if bad or not self.shots else 0


def drive(args):
  phone, log = pick(args), spad.load(args.log, args.plugin, args.starpilot, args.lamp)
  moments = [spad.Moment(at, "chosen", "Chosen moment") for at in args.at] or (spad.moments(log) if args.full else spad.few(log))
  if not token():
    print(f"There is no Mapbox token in {TOKEN}, so the map will be empty. docs/simulator.md says how its owner adds one.")
  bundle, comma, album = build(phone, args), link.Comma(args.port, phone[1]), Album(args, phone, "invented" in Path(args.log[0]).name)
  rounds = [(look, screen, args.road, moments, False) for look in args.look.split(",") for screen in args.screen.split(",")]
  if args.compare:
    rounds.append((*rounds[0][:2], "own", moments[:1], False))
  for look, screen, road, wanted, blocks in rounds:
    launch(phone, bundle, comma, screen, look, road, blocks)
    now = None
    for moment in wanted:
      path, bad, state = album.folder / f"ios{phone[0][0]}-{screen}-{look}-{moment.time:05.1f}s-{moment.name}{'' if road == 'auto' else '-' + road}{'-blocks' if blocks else ''}.png", ["not taken"], None
      print(f"\nOn to {moment.time:.1f} s: {link.QUICK} times as fast, and the last {link.STEADY} s in real time", flush=True)
      for again in range(3):
        comma.seek(log, moment.time, now=now)
        now = moment.time
        comma.hold()
        print(HELD, flush=True)
        for attempt in range(2):                                  # map tiles are often there the second time
          state = comma.ready()
          bad = picture(phone, path, state, screen, look)
          if not bad or state is None or state.get("lateLaneTiles"):
            break
        # A held app doesn't look at the road again, so lanes that came late need the last seconds once more.
        if not (bad and state and state.get("lateLaneTiles")):
          break
        if again < 2:
          print("Part of Mapbox's lanes came late. The last seconds once more", flush=True)
      album.add(path, moment.why, bad, state)
      if NO_PATH in bad and not blocks and state.get("roadHeight", 0) > .3:
        print("The path is missing on a raised road. Once more, with the app's other way to lift it", flush=True)
        rounds.append((look, screen, road, [moment], True))
  comma.close()
  return album.close()


def along(points, metres):
  """The place this far along a line."""
  for a, b in zip(points, points[1:]):
    step = spad.metres(a, b)
    if step >= metres and step > 0:
      return tuple(p + (q - p) * metres / step for p, q in zip(a, b))
    metres -= step
  return tuple(points[-1])


def guided(args):
  """One pass through the whole log with directions running: the position from the log, the directions from the app's own router."""
  phone, log = pick(args), spad.load(args.log, args.plugin, args.starpilot, args.lamp)
  invented = "invented" in Path(args.log[0]).name
  packets = [(at, spad.Packet(data)) for at, data in log]
  fixes = guide.track(packets)
  end, source = guide.beyond(fixes), args.route or ("log" if invented else "router")
  if not token():
    print(f"There is no Mapbox token in {TOKEN}, so there is no map, and no route from the router either")
  bundle, comma, album = build(phone, args), link.Comma(args.port, phone[1]), Album(args, phone, invented)

  def fail(name, about, why):
    album.add(album.folder / name, about, [why], None)

  for look in args.look.split(","):
    for screen in args.screen.split(","):
      start = f"ios{phone[0][0]}-guided-{screen}-{look}"
      comma.phone.move(fixes[0].place)
      launch(phone, bundle, comma, screen, look, args.road)
      for _ in range(8):                                            # the first location
        if (comma.ready(3) or {}).get("hasLocation"):
          break
      goal = {"name": args.name, "address": "Destination", "latitude": end[0], "longitude": end[1]}
      comma.command("destination", place=goal, **({"document": json.dumps(guide.document(packets, fixes, end))} if source == "log" else {}))
      event = comma.wait("route", 40)
      route = guide.Route(event or {})
      if source == "router" and route.strays(fixes):
        print("The router would take another road. Asking again, through places on the drive", flush=True)
        comma.command("via", via=guide.through(fixes, end))
        event = comma.wait("route", 40)
        route = guide.Route(event or {})
      if not route.points:
        fail(start, "Directions", "no route was found")
        continue
      strays = route.strays(fixes)
      if strays:
        fail(start, "Directions", f"the route leaves the road that was driven {strays[0]:.0f} s into the log. Try --route log, which needs no router")
        continue
      comma.command("keep")
      comma.command("go")
      while (note := comma.wait("note", 10)) and not note.get("text", "").startswith("Guidance"):
        pass
      moments = [spad.Moment(at, "chosen", "Chosen moment") for at in sorted(args.at)] or guide.moments(packets, fixes, route, 12 if args.full else 5)
      slow = guide.slowly(fixes, route)
      followed, now, reroutes = route.follow(fixes), log[0][0], 0
      for moment in moments:
        print(f"\nOn to {moment.time:.1f} s", flush=True)
        for a, b, rate in guide.runs(now, moment.time, slow):
          print(f"  {a:.0f} to {b:.0f} s " + ("in real time" if rate == 1 else f"{rate} times as fast"), flush=True)
          comma.play(log, a, b, rate)
        now = moment.time
        comma.hold()
        print(HELD, flush=True)
        state = comma.ready()
        path = album.folder / f"{start}-{moment.time:05.1f}s-{moment.name}.png"
        bad = picture(phone, path, state, screen, look, guided=True)
        if state:
          said, along = state.pop("instruction", ""), max((along for fix, along, _ in followed if fix.time <= moment.time), default=0)
          state["maneuver"] = "right" if said in route.says(along) else "wrong"
          if not state.get("navigating"):
            bad.append("guidance is not running")
          elif state["maneuver"] == "wrong":
            bad.append("the banner doesn't show the next maneuver of the route")
          if not state.get("routeDrawn"):
            bad.append("the route isn't drawn under the path")
          if state.get("reroutes", 0) > reroutes:
            reroutes = state["reroutes"]
            bad.append("the app left the route and asked for a new one since the last picture")
        album.add(path, moment.why, bad, state)
      comma.command("end")
  comma.close()
  return album.close()


def navigation(args):
  phone, start, end = pick(args), args.start, args.end
  if args.log:
    drives = [(at, spad.Packet(data)) for at, data in spad.load(args.log, args.plugin, args.starpilot, args.lamp)]
    placed = [(p.latitude, p.longitude) for _, p in drives if p.has_position]
    start, end = start or placed[0], end or placed[-1]
  if not (start and end):
    sys.exit("Give --from and --to, or a log whose first and last places to use")
  bundle, comma, album = build(phone, args), link.Comma(args.port, phone[1]), Album(args, phone)
  near = lambda north, east: {"latitude": start[0] + north / 111132, "longitude": start[1] + east / 90000}
  places = [{"name": "Coffee shop", "address": "Saved place", **near(900, 700)}, {"name": "Climbing gym", "address": "Saved place", **near(-1300, 1100)}, {"name": "Library", "address": "Saved place", **near(1500, -1200)}]
  for look in args.look.split(","):
    comma.phone.move(start)
    launch(phone, bundle, comma, "navigation", look)

    def shoot(name, about, needs=lambda state: []):
      comma.phone.move(here[0])
      state = comma.ready()
      path = album.folder / f"ios{phone[0][0]}-navigation-{look}-{name}.png"
      bad = picture(phone, path, state, "navigation")
      album.add(path, about, bad + (needs(state) if state else []), state)

    here = [start]
    comma.command("places", places=places)
    time.sleep(4)                                                   # the first location and the map
    shoot("1-saved-places", "Saved places, with invented names", lambda state: [] if state["hasLocation"] else ["the simulated location did not arrive"])
    comma.command("destination", place={"name": args.name, "address": "Destination", "latitude": end[0], "longitude": end[1]})
    route = comma.wait("route", 40)
    time.sleep(2)
    shoot("2-route-preview", "Route preview with time and distance", lambda state: [] if state["routes"] else ["no route was found"])
    if not route:
      continue
    comma.command("go")
    time.sleep(3)
    points, speed, done = [tuple(point) for point in route["points"]], args.speed, 0
    length = sum(spad.metres(a, b) for a, b in zip(points, points[1:]))
    for number, share in enumerate((.12, .3, .5), 3):
      target = min(length * share, done + 700)                       # not longer than a minute between two pictures
      while done < target:                                          # a second at a time, like a phone's GPS
        step = min(speed, target - done)
        comma.phone.move(along(points, done), along(points, done + step), step)
        time.sleep(1)
        done += step
      here[0] = along(points, done)
      shoot(f"{number}-guidance", "Turn-by-turn guidance", lambda state: [] if state["navigating"] else ["guidance is not running"])
    comma.command("end")
  comma.close()
  return album.close()


def watch(args):
  phone = pick(args)
  bundle = build(phone, args)
  comma = [sys.executable, str(Path(link.__file__)), *args.log, "--port", str(args.port), "--udid", phone[1], "--from", str(args.at[0] if args.at else 0)]
  for name in ("plugin", "starpilot", "lamp"):
    if getattr(args, name):
      comma += [f"--{name}", str(getattr(args, name))]
  # The sender runs on its own, so that what you type reaches it. The app looks for it until it is there.
  waiting = type("Waiting", (), {"port": args.port, "events": link.queue.Queue(), "wait": lambda *_: {}})()
  launch(phone, bundle, waiting, args.screen.split(",")[0], args.look.split(",")[0], args.road)
  return subprocess.run(comma).returncode


PARTS = {"packets": "taking in packets", "position": "position and smoothing", "lanes": "asking for Mapbox's lanes", "tiles": "sorting in new lanes", "height": "road height", "camera": "moving the camera",
         "road": "painted road", "route": "route band", "shapes": "shapes of the path and cars", "sending": "handing them to Mapbox"}

EVENTS = {"ownWork": "our own part took over 5 ms", "mapFrame": "Mapbox's drawing took over 10 ms", "lanesCame": "Mapbox handed over its lanes", "lanesSorted": "new lanes were sorted in",
          "tilesCame": "tiles of the map came in", "viewUpdate": "the map's view was updated", "latePacket": "a packet came over 10 ms late"}


def why_late(answer, moves, now):
  """What happened during the late frames. `moves`: (start, seconds) of each call that moved the simulated phone. `now`: this Mac's clock when the answer came."""
  late = answer.get("late", [])
  if not late:
    return ["Late frames, over 25 ms: none"]
  names, others, moved = [], max(1, answer["frames"] - 1 - len(late)), 0
  for frame in late:
    began = now - frame["ago"]
    during = [EVENTS.get(name, name) for name in frame["with"]]
    if any(start < began + frame["ms"] / 1000 and start + took > began for start, took in moves):
      moved += 1
      during.append("the simulated phone was being moved")
    names.append(during)
  lines = [f"Late frames, over 25 ms: {len(late)}. What happened in them, and in the {others} others:"]
  for name, (count, other) in sorted(answer.get("lateWith", {}).items(), key=lambda item: -item[1][0]):
    lines.append(f"  {EVENTS.get(name, name)}: {count} of {len(late)}, and {other / others:.0%} of the others")
  lines.append(f"  the simulated phone was being moved: {moved} of {len(late)}, and {sum(took for _, took in moves) / max(.001, answer['seconds']):.0%} of the time")
  lines.append(f"  nothing that the app or this Mac noticed: {sum(not during for during in names)}")
  lines.append("The worst of them:")
  for frame, during in sorted(zip(late, names), key=lambda pair: -pair[0]["ms"])[:6]:
    lines.append(f"  {frame['ms']} ms: {', '.join(during) or 'nothing noticed'}")
  return lines


def told(answer, late, moves, now=None):
  """The app's figures and this Mac's own as lines to read. No places in them."""
  middle = lambda values: sorted(values)[len(values) // 2] * 1000 if values else 0
  moved = [took for _, took in moves]
  lines = [f"Build: {'optimised' if answer['optimised'] else 'NOT optimised, so these figures say little. Build it again without --unoptimised and --no-build'}",
           f"Frames: the overlay {answer['fps']} a second, Mapbox {answer['mapFps']}, of 60 at most",
           f"Between frames: {answer['gapMiddle']} ms usually, {answer['gapWorst']} ms at worst, over 25 ms {answer['gapsOver25']} times, over 50 ms {answer['gapsOver50']} times",
           f"Our own part of a frame: {answer['own']} ms, {answer['ownWorst']} ms at worst, with {answer['sources']} sources sent"]
  for name, (mean, worst) in sorted(answer["parts"].items(), key=lambda part: -part[1][0]):
    lines.append(f"  {PARTS.get(name, name)}: {mean} ms, {worst} ms at worst")
  drawn = answer.get("map") or {}
  if drawn:
    lines.append(f"Mapbox's part of a frame: {drawn['render']:.1f} ms, {drawn['renderWorst']:.1f} ms at worst" + (f", {drawn['drawCalls']} draw calls" if "drawCalls" in drawn else "")
                 + (f", shadows {drawn['shadows']:.1f} ms, uploads {drawn['upload']:.1f} ms" if "shadows" in drawn else ""))
    for kind in ("groups", "layers"):
      if drawn.get(kind):
        lines.append(f"  slowest {kind}: " + ", ".join(f"{item['name']} {item['ms']:.2f} ms" for item in drawn[kind]))
  else:
    lines.append("Mapbox's part of a frame: it gave no figures")
  lines.append(f"Our car along the road: it moves within {answer['uneven']} cm of its speed from frame to frame, {answer['unevenWorst']} cm at worst")
  lines.append(f"Path and other cars: Mapbox has read them {answer['shapesLate']} ms after they were sent, {answer['shapesLateWorst']} ms at worst. The camera and our own car don't wait for that")
  lines += [f"Packets: {answer['packets']} arrived, {answer['lateMiddle']} ms late usually, {answer['lateWorst']} ms at worst. They left this Mac {middle(late):.1f} ms late, {max(late, default=0) * 1000:.1f} ms at worst",
            f"Also: {answer['viewUpdates']} updates of the map's view, {answer['laneReads']} readings of Mapbox's lanes in {answer.get('laneParts', 0)} parts, "
            f"with {answer.get('laneShapes', 0)} shapes in a part and {answer.get('laneShapesMost', 0)} at most. A part came after up to {answer['laneReadWorst']} ms, and all of them were ready after {answer.get('laneReadWhole', 0)} ms. Also {len(moved)} moves of the simulated phone of {middle(moved):.0f} ms each"]
  return lines + why_late(answer, moves, time.monotonic() if now is None else now)


def load():
  """How busy this Mac is, as a share of its processors. The simulator and the app are in it, and take well under half."""
  told = subprocess.run(["top", "-l", "2", "-n", "0", "-s", "1"], capture_output=True, text=True).stdout if sys.platform == "darwin" else ""
  idle = re.findall(r"([\d.]+)% idle", told)
  return 1 - float(idle[-1]) / 100 if idle else 0


def timing(args):
  """Plays a stretch in real time and says where the time goes. Then, if asked, the whole drive quickly, to see that nothing crashes."""
  phone, log = pick(args), spad.load(args.log, args.plugin, args.starpilot, args.lamp)
  start = args.at[0] if args.at else spad.few(log)[0].time
  start = max(log[0][0], min(start, log[-1][0] - args.seconds))
  bundle, comma = build(phone, args), link.Comma(args.port, phone[1])
  launch(phone, bundle, comma, args.screen, args.look, args.road)
  comma.seek(log, start)
  busy = load()
  comma.phone.took.clear()
  comma.command("timing", start=True)
  comma.play(log, start, start + args.seconds)
  late, moved = comma.late, list(comma.phone.took)
  comma.command("timing")
  answer, code = comma.wait("timing", 10), 0
  now = time.monotonic()
  if answer is None or "fps" not in answer:
    print("The app did not answer: it may have crashed", flush=True)
    code = 1
  else:
    print(f"\nFrom {start:.0f} s, {args.seconds:.0f} s in real time, on {phone[2]} with iOS {'.'.join(map(str, phone[0]))}")
    print("\n".join(told(answer, late, moved, now)), flush=True)
    busy = max(busy, load())
    if busy > .6:
      print(f"This Mac was busy with other work ({busy:.0%} of its processors), so the figures can be worse than they should. Close other apps, wait for builds to end, and run it once more", flush=True)
    if args.whole:
      print(f"\nNow the whole drive, {link.QUICK} times as fast", flush=True)
      comma.command("restart")
      comma.play(log, log[0][0], log[-1][0] + 1, link.QUICK, lambda: comma.app is None)
      state = comma.ready(10) if comma.app else None
      print(f"The app went through the whole drive: {state['packets']} packets" if state else f"The app stopped about {comma.reached:.0f} s into the log: it may have crashed", flush=True)
      code = 0 if state else 1
  comma.close()
  return code


def check(args):
  ok = True

  def line(good, text):
    nonlocal ok
    ok = ok and good
    print(("ok   " if good else "MISSING ") + text)

  xcode = run("xcodebuild", "-version", quiet=True, check=False)
  line(xcode.returncode == 0, "Xcode: " + (xcode.stdout.replace("\n", " ").strip() or "run `sudo xcode-select -s /Applications/Xcode.app`, which is for this Mac's owner to do"))
  phones = runtimes() if xcode.returncode == 0 else {}
  for ios in (26, 27):
    line(ios in phones, f"iPhone simulators with iOS {ios}: {len(phones.get(ios, []))}")
  line(token() is not None, f"Mapbox token in {TOKEN}" + ("" if token() else ": its owner adds it, see docs/simulator.md"))
  if TOKEN.is_file():
    line(TOKEN.stat().st_mode & 0o077 == 0, "The token file is readable by its owner only (chmod 600)")
  line(run("git", "-C", ROOT, "check-ignore", "-q", "captures/x.png", quiet=True, check=False).returncode == 0, "git ignores captures/")
  return 0 if ok else 1


def place(text):
  lat, lon = map(float, text.split(","))
  if not (-90 <= lat <= 90 and -180 <= lon <= 180):
    raise argparse.ArgumentTypeError("LATITUDE,LONGITUDE")
  return lat, lon


def main():
  parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
  tasks = parser.add_subparsers(dest="task", required=True)
  phone = argparse.ArgumentParser(add_help=False)
  phone.add_argument("--ios", type=int, default=27)
  phone.add_argument("--udid")
  phone.add_argument("--no-build", action="store_true", help="use the app from the last build")
  phone.add_argument("--unoptimised", action="store_true", help="build as Xcode does by default, for a debugger. Much slower to run")
  common = argparse.ArgumentParser(add_help=False, parents=[phone])
  common.add_argument("--look", default="light,dark")
  common.add_argument("--port", type=int, default=link.PORT)
  common.add_argument("--out", type=Path, help="another folder for the pictures")
  tasks.add_parser("check")
  tasks.add_parser("build", parents=[phone])
  for name in ("drive", "guided", "watch", "timing"):
    task = tasks.add_parser(name, parents=[common])
    link.add_log_options(task)
    task.add_argument("--at", type=float, action="append", default=[], metavar="SECONDS", help="a moment of your own, and again for more. Otherwise the best ones are found")
    task.add_argument("--screen", default={"drive": "car-map", "guided": "navigation"}.get(name, "drive-map"))
    task.set_defaults(look="light")
    task.add_argument("--road", choices=("auto", "own", "painted"), default="auto", help="Mapbox's lanes (auto), the same lanes drawn by the app, or always the painted road")
    if name == "timing":
      task.add_argument("--seconds", type=float, default=20, help="how long to measure")
      task.add_argument("--whole", action="store_true", help="then play the whole log five times as fast, to see that the app gets through it")
    if name in ("drive", "guided"):
      task.add_argument("--full", action="store_true", help="every moment, both screens, light and dark. Slow")
    if name == "drive":
      task.add_argument("--compare", action="store_true", help="then the first moment once more, with the app's own drawing of the lanes")
    if name == "guided":
      task.add_argument("--route", choices=("router", "log"), help="directions from the app's router, or made from the log for a road that no router knows")
      task.add_argument("--name", default="Destination")
  task = tasks.add_parser("navigation", parents=[common])
  link.add_log_options(task)
  next(action for action in task._actions if action.dest == "log").nargs = "*"
  task.add_argument("--from", dest="start", type=place)
  task.add_argument("--to", dest="end", type=place)
  task.add_argument("--name", default="Destination")
  task.add_argument("--speed", type=float, default=14, help="metres a second")
  args = parser.parse_args()
  if getattr(args, "full", False):                                  # what was asked for by name still counts
    given = " ".join(sys.argv)
    args.look = args.look if "--look" in given else "light,dark"
    args.screen = args.screen if "--screen" in given else {"drive": "drive-map,car-map", "guided": "navigation,car-map"}[args.task]
  if args.task == "build":
    build(pick(args), args)
    return 0
  return {"check": check, "drive": drive, "guided": guided, "watch": watch, "timing": timing, "navigation": navigation}[args.task](args)


if __name__ == "__main__":
  sys.exit(main())
