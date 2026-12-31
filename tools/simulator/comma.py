#!/usr/bin/env python3
"""Stands in for the comma: plays a log to the app in the iOS Simulator as the encrypted packets it would get over Bluetooth.

  python3 tools/simulator/comma.py drive.spadlog --udid booted --from 40

The log stays on this Mac. Packets go to the app over 127.0.0.1 only, at the log's own times. Start the app with `-adas-port` and the same port
(capture.py does both). While it runs, type: hold, play, seek 75, speed 0.5, ready, quit.
See docs/simulator.md.
"""
import argparse
import json
import queue
import socket
import struct
import subprocess
import sys
import threading
import time
from pathlib import Path

import seal
import spad

PORT = 7714
RUN_IN, STEADY, QUICK = 25, 2, 5                                   # seconds before a moment, how many of them in real time, and the rate for the rest


class Phone:
  """Moves the simulator's own location, about once a second like a real phone's GPS."""

  def __init__(self, udid):
    self.udid, self.wanted, self.failed, self.took = udid, queue.Queue(), False, []
    if udid:
      threading.Thread(target=self._run, daemon=True).start()

  def move(self, here, there=None, speed=0):
    """Set it to one place, or let it travel to the next at this speed."""
    if self.udid:
      self.wanted.put((here, there, speed))

  def _run(self):
    while True:
      here, there, speed = self.wanted.get()
      while not self.wanted.empty():
        here, there, speed = self.wanted.get()
      point = lambda place: f"{place[0]:.7f},{place[1]:.7f}"
      travels = there is not None and speed > 1 and spad.metres(here, there) > 1
      action = ["start", f"--speed={speed:.2f}", "--interval=1", point(here), point(there)] if travels else ["set", point(here)]
      began = time.monotonic()
      done = subprocess.run(["xcrun", "simctl", "location", self.udid, *action], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
      self.took.append((began, time.monotonic() - began))
      if done.returncode and not self.failed:
        self.failed = True
        print("The simulated location can't be set. See: xcrun simctl help location", file=sys.stderr)


class Comma:
  def __init__(self, port=PORT, udid=None):
    self.session, self.phone = seal.Session(), Phone(udid)
    self.events, self.lock, self.app = queue.Queue(), threading.Lock(), None
    self.last, self.count, self.held, self.stop = None, 0, None, threading.Event()
    self.late, self.reached = [], 0                                 # how long after its time each packet of the last play() left, and how far into the log it got
    self.listener = socket.socket()
    self.listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    self.listener.bind(("127.0.0.1", port))                          # this Mac only
    self.listener.listen(1)
    self.port = self.listener.getsockname()[1]
    for work in (self._accept, self._beat):
      threading.Thread(target=work, daemon=True).start()

  # To the app

  def _send(self, kind, data):
    with self.lock:
      if self.app is None:
        return False
      try:
        self.app.sendall(struct.pack("<BH", kind, len(data)) + data)
        return True
      except OSError:
        self.app = None
        return False

  def packet(self, data):
    self.last, self.count = (data, time.monotonic()), 0
    return self._send(1, self.session.seal(data))

  def command(self, do, **more):
    return self._send(2, json.dumps({"do": do, **more}).encode())

  def _beat(self):
    """The key once a second, as the plugin does. While a moment is held, the same packet again and again with new counters and times, so the stream stays live."""
    keyed = 0
    while not self.stop.wait(1 / 15):
      now = time.monotonic()
      if now - keyed >= 1:
        keyed = now
        self._send(1, self.session.key_packet)
      held = self.held                                              # the next play() can clear it at any moment
      if held is not None and self.last:
        data, since = self.last
        self.count += 1
        self._send(1, self.session.seal(spad.again(data, now - since, self.count)))
        if now - held > 5:                                          # the app ignores a location that is over 15 s old
          self.held = now
          self._place(spad.Packet(data))

  # From the app

  def _accept(self):
    while not self.stop.is_set():
      try:
        app, _ = self.listener.accept()
      except OSError:
        return
      app.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
      with self.lock:
        self.app = app
      self._send(1, self.session.key_packet)
      threading.Thread(target=self._read, args=(app,), daemon=True).start()

  def _read(self, app):
    try:
      for line in app.makefile("rb"):
        self.events.put(json.loads(line))
    except (OSError, ValueError):
      pass
    with self.lock:
      if self.app is app:
        self.app = None

  def wait(self, event, timeout):
    """The next event of this kind, or None. Notes are printed on the way."""
    end = time.monotonic() + timeout
    while (left := end - time.monotonic()) > 0:
      try:
        got = self.events.get(timeout=left)
      except queue.Empty:
        return None
      if got.get("event") == "note":
        print("  app:", got.get("text"))
      if got.get("event") == event:
        return got
    return None

  # Playing

  def _place(self, packet, ahead=None):
    if packet.has_position:
      here = packet.latitude, packet.longitude
      there = (ahead.latitude, ahead.longitude) if ahead is not None and ahead.has_position else None
      self.phone.move(here, there, spad.metres(here, there) if there else 0)

  def play(self, log, start, end, rate=1, interrupted=lambda: False):
    """Sends the packets of these seconds at the log's own times, divided by the rate. Returns the log's time at which it stopped."""
    self.held = None
    self.command("pace", rate=rate)
    began, placed, at, self.late = time.monotonic(), None, start, []
    seconds = [(when, data) for when, data in log if start <= when < end]
    for index, (when, data) in enumerate(seconds):
      while (left := began + (when - start) / rate - time.monotonic()) > 0:
        if interrupted():
          return at
        time.sleep(min(left, .02))
      at = self.reached = when
      self.packet(data)
      self.late.append(time.monotonic() - began - (when - start) / rate)
      if placed is None or when - placed >= rate:
        placed = when
        packet = spad.Packet(data)
        self._place(packet, next((spad.Packet(later) for then, later in seconds[index:] if then >= when + 1), None) if rate == 1 else None)
    return end

  def seek(self, log, moment, interrupted=lambda: False, now=None):
    """To a moment by way of the seconds before it, because the lane and the position are worked out from the past.
    `now`: where the app already is in the log. If that is only a little earlier, it plays on from there."""
    first = max(log[0][0], moment - RUN_IN)
    if now is not None and first <= now < moment:
      first = now
    else:
      self.command("restart")
    steady = max(first, moment - STEADY)
    at = self.play(log, first, steady, QUICK, interrupted) if steady > first else first
    return self.play(log, steady, moment, 1, interrupted) if at >= steady else at

  def hold(self):
    """Stops the app's clock at the last packet and keeps the stream alive."""
    self.command("pace", rate=0)
    self.held = time.monotonic()
    if self.last:
      self._place(spad.Packet(self.last[0]))

  def ready(self, timeout=25):
    """Waits until the picture is finished. Returns what the app says about it, or None if it says nothing."""
    while not self.events.empty():
      self.events.get()
    self.command("settle", timeout=timeout)
    return self.wait("ready", timeout + 5)

  def close(self):
    self.stop.set()
    self.listener.close()
    with self.lock:
      if self.app:
        self.app.close()
        self.app = None


def problems(state, screen, guided=False):
  """Why a picture can't be used, in plain words. Empty when it is good. `guided`: turn-by-turn directions with the overlay on them."""
  if state is None:
    return ["the app did not answer: it may have crashed"]
  bad = []
  if not state.get("hasToken"):
    bad.append("no Mapbox token, so there is no Mapbox map")
  elif not state.get("styleLoaded") and screen != "navigation":
    bad.append("the map style did not load: check the internet connection and the token")
  elif not state.get("mapIdle"):
    bad.append("the map was still loading: take it again")
  if screen != "navigation" or guided:
    if state.get("needsPairing") or not state.get("packets"):
      bad.append("the packets did not open")
    elif not state.get("live"):
      bad.append("the stream was not live")
    elif state.get("overlay", 0) < .9 or state.get("age", 9) > .5:
      bad.append("the overlay was faded: the last packet was too old")
    if state.get("ownCarWhole") is False:
      bad.append("our own car is cut off by the edge of the map")
    if state.get("ownCarOnRoad") is False:
      bad.append("our own car isn't on a road")
    if state.get("road") == "plain":
      bad.append("there is no full-width road: neither lanes nor paint")
    if state.get("pathDrawn") is False and state.get("overlay", 0) > .9 and state.get("pathReach", 0) > 10:
      bad.append("the path isn't drawn")
    if "roadGap" in state:
      bad.append(f"the road has a hole under the path, {state['roadGap']:.0f} m ahead")
    if state.get("lateLaneTiles"):
      bad.append("part of Mapbox's lanes was still loading: take it again")
  return bad


HIDDEN = 12                                                          # metres of the path that show, or fewer, where a road above hides it


def remarks(state):
  """What isn't wrong for sure, but worth a look."""
  if not state:
    return []
  found = [f"road: {state['road']}"] if state.get("road") else []
  if "laneSetting" in state:                                        # enough to see from one picture why lanes don't show
    found[-1:] = [", ".join([*found[-1:], f"Mapbox's drawing {state['laneSetting']}", f"zoom {state.get('zoom')}", f"tiles: {state.get('laneDetail')} ({state.get('laneTiles', 0)})",
                             *([f"first problem: {state['laneProblem']}"] if state.get("laneProblem") else [])])]
  if state.get("roadHeight"):
    found.append(f"{state['roadHeight']} m above the ground")
  if state.get("pathReach", 0) > 15 and state.get("pathShown", 40) <= HIDDEN:
    found.append(f"a road above hides the path, {state['pathShown']:.0f} m of it are left, which is right under a bridge")
  for car in state.get("standing", []):
    found.append(f"a car stands {car['ahead']:.0f} m ahead and {abs(car['left'])} m to the {'left' if car['left'] > 0 else 'right'}, drawn facing {car['drawn']}. The lanes there say: {car['lanes']}")
  if state.get("laneTurn"):
    found.append(f"turned {state['laneTurn']} degrees onto the lane" + (f", which puts the lead {state['leadFromLane'][1]} m from the middle of its lane instead of {state['leadFromLane'][0]}" if state.get("leadFromLane") else ""))
  if state.get("carsOffRoad"):
    found.append(f"{state['carsOffRoad']} other cars are beside the painted road, which is right only for cars on another road")
  return found


def show(state, screen="drive-map"):
  bad = problems(state, screen)
  print("NOT READY: " + "; ".join(bad) if bad else "READY " + " ".join(f"{key}={state[key]}" for key in ("screen", "road", "position", "lane", "lanes", "cars", "brakeLights", "overlay", "seconds") if key in state), flush=True)
  return not bad


def add_log_options(parser):
  parser.add_argument("log", nargs="+", help="a .spadlog, or rlog segments in order")
  parser.add_argument("--plugin", type=Path, help="for rlogs: a clone of starpilot-bt-vis")
  parser.add_argument("--starpilot", type=Path, help="for rlogs: a clone of StarPilot's testing branch")
  parser.add_argument("--lamp", help="for older rlogs: see tools/rlog_to_spad.py --help in the plugin")


def main():
  parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
  add_log_options(parser)
  parser.add_argument("--port", type=int, default=PORT)
  parser.add_argument("--udid", help="also move this simulator's location, for example `booted`")
  parser.add_argument("--from", dest="start", type=float, default=0, help="seconds into the log")
  parser.add_argument("--speed", type=float, default=1, help="0.25 to 5")
  parser.add_argument("--loop", type=float, nargs=2, metavar=("FROM", "TO"))
  parser.add_argument("--hold", type=float, metavar="SECONDS", help="go to this moment, stay there and say when it is ready")
  parser.add_argument("--moments", action="store_true", help="list the moments worth a picture, and stop")
  args = parser.parse_args()
  log = spad.load(args.log, args.plugin, args.starpilot, args.lamp)
  if args.moments:
    for moment in spad.moments(log):
      print(f"{moment.time:7.1f} s  {moment.name:<13} {moment.why}")
    return
  comma, typed = Comma(args.port, args.udid), queue.Queue()

  def listen():
    for line in sys.stdin:
      typed.put(line.split())

  threading.Thread(target=listen, daemon=True).start()
  print(f"Waiting for the app on 127.0.0.1:{comma.port}", flush=True)
  while comma.wait("hello", 5) is None:
    pass
  print("The app is connected", flush=True)
  rate, end = min(5, max(.25, args.speed)), log[-1][0]
  busy = lambda: not typed.empty()
  at, holding = (args.loop[0] if args.loop else args.hold if args.hold is not None else args.start), args.hold is not None
  at = comma.seek(log, at) if at > log[0][0] else at
  if holding:
    comma.hold()
    show(comma.ready())
  try:
    while True:
      if holding or busy():
        word, *rest = typed.get() or [""]
        value = float(rest[0]) if rest else None
        if word == "hold":
          holding = True
          comma.hold()
          print(f"Held at {at:.1f} s", flush=True)
        elif word == "play":
          holding = False
        elif word == "seek" and value is not None:
          at = comma.seek(log, min(value, end), busy)
          if holding:
            comma.hold()
        elif word == "speed" and value is not None:
          rate = min(5, max(.25, value))
        elif word == "ready":
          show(comma.ready())
        elif word == "quit":
          break
        else:
          print("hold, play, seek SECONDS, speed RATE, ready or quit")
        continue
      stop = args.loop[1] if args.loop else end
      at = comma.play(log, at, stop, rate, busy)
      if at >= stop and not busy():
        if not args.loop:
          print("The log has ended")
          break
        at = comma.seek(log, args.loop[0], busy)
  except KeyboardInterrupt:
    pass
  comma.close()


if __name__ == "__main__":
  main()
