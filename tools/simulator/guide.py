"""A route and a log of the same drive: does the route follow the road that was driven, what should be announced where, and which moments show it."""
import bisect
import math
from collections import namedtuple

import spad

Turn = namedtuple("Turn", "start middle end angle")                  # seconds, and degrees to the right
Fix = namedtuple("Fix", "time place heading")
NEAR = 30                                                             # metres between the car's track and a route on the same road
SOON = 35                                                             # the app announces the next maneuver from here on


def offset(place, metres, heading):
  """The place this far away in a direction, in degrees from north."""
  way = math.radians(heading)
  return place[0] + metres * math.cos(way) / 111132, place[1] + metres * math.sin(way) / (111320 * math.cos(math.radians(place[0])))


def track(drive, gap=8):
  """Where the car went, one place every few metres."""
  out = []
  for at, packet in drive:
    here = packet.latitude, packet.longitude
    if packet.has_position and (not out or spad.metres(out[-1].place, here) >= gap):
      out.append(Fix(at, here, packet.heading))
  if len(out) < 5:
    raise SystemExit("This log has too few positions for a route")
  return out


def turns(drive, least=25):
  """The car's own turns, from its turn rate. A pause of under 1.5 s doesn't end one."""
  found, run, still, last = [], [], 0, None
  for at, packet in [*drive, (drive[-1][0] + 9, None)]:
    gap, last = 0 if last is None else at - last, at
    rate = packet.yaw if packet is not None and packet.yaw is not None else 0
    if abs(rate) > 3 and packet.speed > 1 and (not run or rate * run[-1][1] > 0):
      run.append((at, rate, min(gap, .2)))
      still = 0
      continue
    still += gap
    if run and still >= 1.5:
      total = sum(rate * step for _, rate, step in run)
      if abs(total) >= least:
        half = 0
        for when, rate, step in run:
          half += rate * step
          if abs(half) >= abs(total) / 2:
            break
        found.append(Turn(run[0][0], when, run[-1][0], total))
      run = []
  return found


class Route:
  """What the app says its route is. Each step ends at its maneuver."""

  def __init__(self, event):
    self.points = [tuple(point) for point in event.get("points", [])]
    self.at = [0]
    for a, b in zip(self.points, self.points[1:]):
      self.at.append(self.at[-1] + spad.metres(a, b))
    self.steps, end = [], 0
    for step in event.get("steps", []):
      end += step["distance"]
      if step["text"]:
        self.steps.append((end, step["type"], step["text"]))

  def place(self, place, heading=None, after=0.0):
    """(metres along the route, metres beside it), at the nearest part that runs the same way and isn't behind `after`."""
    best = (after, math.inf)
    for i, (a, b) in enumerate(zip(self.points, self.points[1:])):
      if self.at[i + 1] < after:
        continue
      east = 111320 * math.cos(math.radians(a[0]))
      dx, dy, x, y = (b[1] - a[1]) * east, (b[0] - a[0]) * 111132, (place[1] - a[1]) * east, (place[0] - a[0]) * 111132
      length = math.hypot(dx, dy)
      if length == 0 or (heading is not None and math.cos(math.atan2(dx, dy) - math.radians(heading)) < .5):
        continue
      share = max(0, min(1, (x * dx + y * dy) / length ** 2))
      off = math.hypot(x - share * dx, y - share * dy)
      if off < best[1] - .01:
        best = self.at[i] + share * length, off
    return best

  def follow(self, fixes):
    """[(fix, metres along, metres beside)]. Never goes back by more than GPS does."""
    out, along = [], 0.0
    for fix in fixes:
      at, off = self.place(fix.place, fix.heading, max(0, along - 20))
      along = max(along, at) if off < NEAR else along
      out.append((fix, along, off))
    return out

  def strays(self, fixes):
    """When the car was somewhere the route doesn't go. Empty when they are the same road."""
    return [fix.time for fix, _, off in self.follow(fixes) if off > NEAR]

  def says(self, along):
    """What may be announced here: one maneuver, or two close to where the app goes on to the next."""
    def first(room):
      return next((text for end, _, text in self.steps if end > along + room), self.steps[-1][2] if self.steps else "")
    return {first(SOON - 20), first(SOON), first(SOON + 20)}


def through(fixes, end, most=9):
  """Places the route has to pass, away from the turns, and the destination: [latitude, longitude, direction]."""
  length = [0]
  for a, b in zip(fixes, fixes[1:]):
    length.append(length[-1] + spad.metres(a.place, b.place))
  out = []
  for k in range(1, most):
    i = min(bisect.bisect_left(length, length[-1] * k / most), len(fixes) - 1)
    straight = [j for j in range(max(1, i - 12), min(len(fixes) - 1, i + 12)) if abs((fixes[j + 1].heading - fixes[j - 1].heading + 180) % 360 - 180) < 3]
    if straight:
      best = fixes[min(straight, key=lambda j: abs(j - i))]
      out.append([*best.place, best.heading % 360])
  return out + [[*end, fixes[-1].heading % 360]]


def beyond(fixes, metres=800):
  """The destination: past the end of the log, straight on, so that guidance is still running there."""
  return offset(fixes[-1].place, metres, fixes[-1].heading)


def document(drive, fixes, end, road="Invented Road"):
  """The drive itself as an answer from Mapbox Directions, for a road that no router knows."""
  points = [fix.place for fix in fixes] + [end]
  bends = [(min(range(len(fixes)), key=lambda i: abs(fixes[i].time - turn.start)), turn.angle) for turn in turns(drive)]
  bends = [bend for bend in bends if 0 < bend[0] < len(points) - 1]
  cuts, steps = [0, *(i for i, _ in bends), len(points) - 1], []
  says = [("depart", None, f"Drive along {road}")] + [("turn", "right" if angle > 0 else "left", f"Turn {'right' if angle > 0 else 'left'} onto {road}") for _, angle in bends]
  length = lambda line: sum(spad.metres(a, b) for a, b in zip(line, line[1:]))
  shape = lambda line: {"type": "LineString", "coordinates": [[round(lon, 6), round(lat, 6)] for lat, lon in line]}
  for a, b, (kind, way, text) in zip(cuts, cuts[1:], says):
    line = points[a:b + 1]
    steps.append({"geometry": shape(line), "distance": round(length(line), 1), "duration": round(length(line) / 14, 1), "intersections": [],
                  "maneuver": {"type": kind, "modifier": way, "instruction": text}})
  steps.append({"geometry": shape([end, end]), "distance": 0, "duration": 0, "intersections": [], "maneuver": {"type": "arrive", "modifier": None, "instruction": "You have arrived"}})
  whole = length(points)
  return {"code": "Ok", "routes": [{"geometry": shape(points), "distance": round(whole, 1), "duration": round(whole / 14, 1), "legs": [{"summary": road, "steps": steps}]}]}


def moments(drive, fixes, route, limit=12):
  """What a picture with directions should show: the way to each maneuver, the turns themselves, what comes after them, and a lane change."""
  found, last = [], drive[-1][0] - .1
  followed = route.follow(fixes)
  for number, (end, kind, _) in enumerate(route.steps, 1):
    speed = lambda at: drive[min(bisect.bisect_left(drive, at, key=lambda item: item[0]), len(drive) - 1)][1].speed
    before = [(abs(end - along - max(80, 5 * speed(fix.time))), fix.time) for fix, along, off in followed if off < NEAR and SOON + 25 < end - along < max(100, 7 * speed(fix.time))]
    if before and kind != "arrive":
      found.append(spad.Moment(min(before)[1], f"before-{number}-{kind.replace(' ', '-') or 'maneuver'}", "On the way to the next maneuver"))
  for number, turn in enumerate(turns(drive, 45), 1):
    found.append(spad.Moment(turn.middle, f"turn-{number}", f"In a turn of {abs(turn.angle):.0f} degrees"))
    found.append(spad.Moment(turn.end + 4, f"after-turn-{number}", "On the new road"))
  found += [moment for moment in spad.moments(drive_log(drive)) if moment.name in ("lane-change", "brake-lights")]
  kept = []
  for moment in found:
    if 3 < moment.time <= last and all(abs(moment.time - other.time) > 2 for other in kept):
      kept.append(moment._replace(time=round(moment.time, 1)))
  return sorted(kept[:limit])


def drive_log(drive):
  return [(at, packet.data) for at, packet in drive]


def runs(drive, start, end, quick=4):
  """The seconds from start to end, with long stops played faster: [(from, to, rate)]"""
  out, since = [], None
  for at, packet in [*((at, packet) for at, packet in drive if start <= at < end), (end, None)]:
    if packet is not None and packet.speed < .2:
      since = at if since is None else since
      continue
    if since is not None and at - since > 6:
      out.append((since + 1, at - 2))
    since = None
  pieces, now = [], start
  for a, b in out:
    pieces += [(now, a, 1), (a, b, quick)]
    now = b
  return [piece for piece in [*pieces, (now, end, 1)] if piece[1] > piece[0]]
