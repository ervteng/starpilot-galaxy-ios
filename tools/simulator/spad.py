"""Reads the packets the comma broadcasts: what is in one, a .spadlog file of them, and which moments of a drive are worth a picture."""
import math
import struct
import subprocess
import sys
import tempfile
from collections import namedtuple
from pathlib import Path

HEAD = struct.Struct("<4sBBHIhiiH")
Moment = namedtuple("Moment", "time name why")


class Packet:
  """The few fields these tools look at. Speeds in m/s, distances in metres, left is positive."""

  def __init__(self, data):
    if len(data) < 90:
      raise ValueError("not a SPAD v1 packet")
    magic, version, flags, self.sequence, stamp, speed, lat, lon, heading = HEAD.unpack_from(data)
    cars = data[66]
    if magic != b"SPAD" or version != 1 or cars > 6 or len(data) < 90 + 10 * cars:
      raise ValueError("not a SPAD v1 packet")
    self.data = data
    self.stamp, self.speed, self.heading = stamp / 1000, speed / 100, heading / 100
    self.latitude, self.longitude = lat / 1e7, lon / 1e7
    self.engaged, self.blinker, self.changing, self.steering, self.has_position = bool(flags & 1), bool(flags & 6), bool(flags & 8), bool(flags & 32), bool(flags & 128)
    self.cars = [(data[at + 1], *(v / 100 for v in struct.unpack_from("<hhh", data, at + 2))) for at in range(67, 67 + 10 * cars, 10)]
    way, yaw = data[87 + 10 * cars], struct.unpack_from("<h", data, 88 + 10 * cars)[0]
    self.brakes, self.yaw = bool(way & 128), None if yaw == -32768 else yaw / 100

  @property
  def lead(self):
    return next((car[1] for car in self.cars if car[0] == 0), None)


def again(data, later, count):
  """The same moment as a new packet: `later` seconds and `count` packets on."""
  sequence, stamp = struct.unpack_from("<HI", data, 6)
  return data[:6] + struct.pack("<HI", sequence + count & 0xffff, stamp + round(later * 1000) & 0xffffffff) + data[12:]


def read(path):
  """[(seconds from the start, packet bytes)]"""
  data, at, ms, out = Path(path).read_bytes(), 0, 0, []
  while at + 4 <= len(data):
    gap, size = struct.unpack_from("<HH", data, at)
    ms += gap
    packet = data[at + 4:at + 4 + size]
    if len(packet) < size:
      break
    Packet(packet)                                                  # stops here if this is some other file
    out.append((ms / 1000, packet))
    at += 4 + size
  if not out:
    raise ValueError("There are no packets in this file")
  return out


def load(paths, plugin=None, starpilot=None, lamp=None):
  """A .spadlog, or rlog segments by way of the plugin's own encoder. The converted file is kept outside the clone and removed at once."""
  if len(paths) == 1 and str(paths[0]).endswith(".spadlog"):
    return read(paths[0])
  if not (plugin and starpilot):
    raise SystemExit("Reading rlogs needs --plugin (a clone of starpilot-bt-vis) and --starpilot (a clone of StarPilot). A .spadlog needs neither.")
  with tempfile.TemporaryDirectory() as folder:
    out = Path(folder) / "drive.spadlog"
    subprocess.run([sys.executable, str(Path(plugin) / "tools" / "rlog_to_spad.py"), "--starpilot", str(starpilot), "--out", str(out),
                    *(["--lamp", lamp] if lamp else []), *map(str, paths)], check=True)
    return read(out)


FEW = "brake-lights", "bend", "corner", "lane-change", "most-cars", "fastest"


def few(log, limit=4):
  """The handful that shows the most."""
  found = {moment.name: moment for moment in moments(log)}
  return sorted([found[name] for name in FEW if name in found][:limit]) or moments(log)[:limit]


def moments(log, limit=9):
  """Moments that show something, from the packets alone. The first 12 s are left out, so that the lane and position have settled."""
  drive = [(at, Packet(data)) for at, data in log]
  later = [(at, p) for at, p in drive if at >= min(12, log[-1][0] / 2) and p.has_position] or drive
  moving = [(at, p) for at, p in later if p.speed > 5]
  found = []

  def best(name, why, among, score, needs=None):
    among = [(at, p) for at, p in among if needs is None or needs(p)]
    if among:
      found.append(Moment(max(among, key=lambda item: score(item[1]))[0], name, why))

  lit = [at for (_, before), (at, now) in zip(drive, drive[1:]) if now.brakes and not before.brakes and at >= later[0][0]]
  if lit:
    found.append(Moment(lit[0] + .7, "brake-lights", "Our car's rear lights are on"))
  best("fastest", "Highest speed: the path reaches far ahead", moving, lambda p: p.speed)
  best("close-lead", "Nearest car ahead while moving", moving, lambda p: -p.lead, lambda p: p.lead is not None)
  best("most-cars", "Most other cars at once", moving, lambda p: len(p.cars), lambda p: len(p.cars) > 1)
  best("bend", "Sharpest bend", moving, lambda p: abs(p.yaw), lambda p: p.yaw is not None and abs(p.yaw) > 3)
  best("corner", "Slow, sharp turn", later, lambda p: abs(p.yaw), lambda p: p.yaw is not None and abs(p.yaw) > 10 and 1 < p.speed <= 9)
  for name, why, test in (("lane-change", "Changing lanes", lambda p: p.changing), ("blinker", "The path turns amber with the indicator on", lambda p: p.blinker and p.speed > 3),
                          ("standstill", "Stopped, with the lights on if the car reports them", lambda p: p.speed < .1), ("steering", "openpilot steers", lambda p: p.steering and p.speed > 10)):
    run, longest = [], []
    for at, p in later:
      run = run + [at] if test(p) else []
      longest = run if len(run) > len(longest) else longest
    if len(longest) >= 10:
      found.append(Moment(longest[len(longest) // 2], name, why))
  kept = []
  for moment in found:
    if all(abs(moment.time - other.time) > 2 for other in kept):
      kept.append(moment._replace(time=round(min(moment.time, log[-1][0] - .1), 1)))
  return sorted(kept[:limit])


def metres(a, b):
  """Between two (latitude, longitude) pairs that are near each other."""
  return math.hypot((b[0] - a[0]) * 111132, (b[1] - a[1]) * 111320 * math.cos(math.radians(a[0])))
