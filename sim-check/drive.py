import json, os, pathlib, subprocess, sys, time
phone, label, app, web, out = sys.argv[1:6]
out = pathlib.Path(out); out.mkdir(parents=True, exist_ok=True)
BUNDLE = "link.galaxy.bluetooth.natehuby76"
tour = pathlib.Path("/tmp/tour"); tour.mkdir(exist_ok=True)
here = pathlib.Path(__file__).parent
udid = os.environ["SIM"]
log = open(out / "log.txt", "a")
now = time.time()
CAR = {"state": "parked", "latitude": 43.6426, "longitude": -79.3871, "locatedAt": now, "voltage": 12.6, "freeGiB": 40, "metric": True, "seen": now,
       "drive": {"end": now - 3600, "distanceKm": 20, "minutes": 24, "assistedPercent": 91, "takeovers": 1}}

def say(*a):
    print(*a, flush=True); print(*a, file=log, flush=True)

def sh(*a, timeout=120, check=False):
    try: r = subprocess.run(a, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired: say("timeout", *a[:4]); return ""
    if r.returncode: say("exit", r.returncode, *a[:5], (r.stderr or r.stdout)[-300:])
    return r.stdout

def displays():
    f = tour / "displays.json"
    sh("xcrun", "devicectl", "device", "info", "displays", "-d", udid, "-q", "-j", str(f))
    try: return [d for d in json.loads(f.read_text())["result"]["displays"] if "integrated" in d.get("type", {})]
    except Exception as e: say("displays unreadable", e); return []

def active():
    d = [x for x in displays() if x.get("active")]
    return d[0] if len(d) == 1 else None

def fold(a, b):
    sh("xcrun", "simctl", "spawn", udid, str(here / "fold"), str(a), str(b))
    for _ in range(20):
        d = active()
        if d and bool(d.get("primary")) == (b == 0): say("display now", d.get("name"), d.get("nativeSize")); time.sleep(3); return True
        time.sleep(1)
    say("FOLD NOT CONFIRMED", b, [(x.get("name"), x.get("active"), x.get("primary")) for x in displays()]); return False

def state():
    try: return json.loads((tour / "state.json").read_text())
    except Exception: return {}

def launch():
    sh("xcrun", "simctl", "terminate", udid, BUNDLE)
    for f in ("command", "state.json"): (tour / f).unlink(missing_ok=True)
    env = dict(os.environ, SIMCTL_CHILD_TOUR_DIR=str(tour), SIMCTL_CHILD_TOUR_WEB=web, SIMCTL_CHILD_TOUR_API="http://127.0.0.1:8899", SIMCTL_CHILD_CAR_UI_FIXTURE=json.dumps(CAR))
    subprocess.run(["xcrun", "simctl", "launch", udid, BUNDLE, "-galaxy.connection.mode", "bluetooth", "-navigation.mapboxSetupSeen", "YES", "-navigation.mapboxEnabled", "NO"], env=env, timeout=180)
    for _ in range(120):
        if state().get("items"): break
        time.sleep(1)
    else: say("Galaxy never became ready", state())
    go("look", "dark"); time.sleep(2)

count = 0
def go(kind, value):
    global count; count += 1
    want = f"{count}|{kind}|{value}"; (tour / "command").write_text(want)
    for _ in range(100):
        if state().get("done") == want: break
        time.sleep(0.2)
    else: say("COMMAND NOT TAKEN", want)
    time.sleep(2)

def shot(name):
    args = []
    if phone == "duo":
        d = active()
        if d: args = ["--display=" + d["name"]]
    png = out / (name + ".png")
    sh("xcrun", "simctl", "io", udid, "screenshot", *args, str(png))
    s = state()
    say(name, "tab", s.get("tab"), "bar", s.get("current"), "side", s.get("side"), "insets", s.get("insets"), "window", s.get("window"), "shows", s.get("shows"), "keyboard", s.get("keyboard"), "shot", png.exists())
    if png.exists(): sh("sips", "-s", "format", "jpeg", "-s", "formatOptions", "80", "-Z", "1100", str(png), "--out", str(png.with_suffix(".jpg"))); png.unlink()

def pages(tag, full=True):
    for item in ("home", "map", "settings", "routes", "more"):
        go("bar", item); shot(f"{tag}-{item}")
    if not full: return
    go("bar", "settings")
    s = state(); say("sections", s.get("sections"), "items", s.get("items"))
    for i, section in enumerate(s.get("sections") or []):
        id, name = section.split("=", 1)
        go("section", id); shot(f"{tag}-settings-{i:02d}-{''.join(c if c.isalnum() else '_' for c in name)}")
    for path in ("/", "/navigation", "/system", "/zerog", "/controls/page/pip", "/cameras/live", "/bluetooth/controllers"):
        go("path", path); shot(f"{tag}-galaxy-{path.strip('/').replace('/', '_') or 'dashboard'}")
    for tab in ("Live View", "Diagnostics", "Logs & support"):
        go("tab", tab); shot(f"{tag}-app-{tab.split()[0].lower()}")

def turned(t):
    sh("xcrun", "simctl", "spawn", udid, str(here / "fold"), "turn", t); time.sleep(4)

def typing(tag):
    go("type", "on"); time.sleep(2); shot(f"{tag}-typing"); go("type", "off"); time.sleep(2); shot(f"{tag}-typing-done")

say("==", phone, label, udid)
sh("xcrun", "simctl", "install", udid, app, timeout=600)
sh("xcrun", "simctl", "privacy", udid, "grant", "location", BUNDLE)
sh("xcrun", "simctl", "ui", udid, "appearance", "dark")
if phone == "duo":
    say("start displays", json.dumps(displays()))
    launch(); shot("0-as-booted")
    fold(180, 0); launch(); pages("1-folded")
    fold(0, 180); pages("2-unfolded-live")
    fold(180, 0); pages("3-refolded", full=False)
    fold(0, 180); launch(); pages("4-unfolded-fresh", full=False)
    fold(180, 0); pages("5-folded-after-unfolded-start", full=False)
    fold(0, 180); go("bar", "home")
    turned("landscape-left"); pages("6-unfolded-turned"); turned("portrait"); pages("6-unfolded-back", full=False)
    for i in range(3):
        for t in ("landscape-right", "portrait", "landscape-left", "portrait"): turned(t); shot(f"6-again-{i}-{t}")
    typing("6-unfolded")
    turned("landscape-left"); typing("6-unfolded-turned"); fold(180, 0); shot("6-folded-while-turned"); fold(0, 180); shot("6-unfolded-while-turned"); turned("portrait"); shot("6-end")
    fold(180, 0)
    for turn in ("landscape-left", "portrait"):
        sh("xcrun", "simctl", "spawn", udid, str(here / "fold"), "turn", turn); time.sleep(4)
        for item in ("home", "settings"): go("bar", item); shot(f"7-folded-{turn}-{item}")
else:
    launch(); pages("1"); typing("1")
    for turn in ("landscapeLeft", "portrait"):
        sh("xcrun", "devicectl", "device", "orientation", "set", turn, "-d", udid, "-q"); time.sleep(4)
        for item in ("home", "settings"): go("bar", item); shot(f"2-{turn}-{item}")
sh("xcrun", "simctl", "ui", udid, "appearance", "light"); go("look", "light")
for item in ("home", "settings"): go("bar", item); shot(f"8-light-{item}")
