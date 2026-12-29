import json, os, pathlib, subprocess, sys, time
app, web, out = sys.argv[1:4]; out = pathlib.Path(out); out.mkdir(parents=True, exist_ok=True)
udid = os.environ["SIM"]; B = "link.galaxy.bluetooth.natehuby76"; tour = pathlib.Path("/tmp/tour"); tour.mkdir(exist_ok=True)
subprocess.run(["xcrun", "simctl", "install", udid, app], timeout=600)
def state():
    try: return json.loads((tour / "state.json").read_text())
    except Exception: return {}
for n in [0, 99, 1, 2, 3, 4, 5, 6, 7, 8, 9]:
    subprocess.run(["xcrun", "simctl", "terminate", udid, B], capture_output=True)
    for f in ("command", "state.json"): (tour / f).unlink(missing_ok=True)
    env = dict(os.environ, SIMCTL_CHILD_WHY=str(n), SIMCTL_CHILD_TOUR_DIR=str(tour), SIMCTL_CHILD_TOUR_WEB=web, SIMCTL_CHILD_TOUR_API="http://127.0.0.1:8899", SIMCTL_CHILD_AG_PRINT_CYCLES="1")
    con = open(out / f"{n:02d}-console.txt", "w")
    proc = subprocess.Popen(["xcrun", "simctl", "launch", "--console-pty", udid, B, "-galaxy.connection.mode", "bluetooth", "-navigation.mapboxSetupSeen", "YES", "-navigation.mapboxEnabled", "NO"], env=env, stdout=con, stderr=con, stdin=subprocess.DEVNULL)
    for _ in range(90):
        if state().get("items"): break
        time.sleep(1)
    time.sleep(2)
    for i, item in enumerate(("home", "settings", "routes")):
        want = f"{i+1}|bar|{item}"; (tour / "command").write_text(want)
        for _ in range(75):
            if state().get("done") == want: break
            time.sleep(0.2)
        time.sleep(2); png = out / f"{n:02d}-{item}.png"
        subprocess.run(["xcrun", "simctl", "io", udid, "screenshot", str(png)], capture_output=True, timeout=120)
        subprocess.run(["sips", "-s", "format", "jpeg", "-Z", "700", str(png), "--out", str(png.with_suffix(".jpg"))], capture_output=True); png.unlink(missing_ok=True)
    subprocess.run(["xcrun", "simctl", "terminate", udid, B], capture_output=True); proc.kill(); con.close()
