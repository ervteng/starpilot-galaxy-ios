import json, os, pathlib, subprocess, sys, time
src = pathlib.Path(__file__).with_name("drive.py").read_text().split('say("==", phone')[0]
exec(compile(src, "drive", "exec"))
sh("xcrun", "simctl", "install", udid, app, timeout=600)
sh("xcrun", "simctl", "privacy", udid, "grant", "location", BUNDLE)
env = dict(os.environ, SIMCTL_CHILD_TOUR_DIR=str(tour), SIMCTL_CHILD_TOUR_WEB=web, SIMCTL_CHILD_TOUR_API="http://127.0.0.1:8899", SIMCTL_CHILD_CAR_UI_FIXTURE=json.dumps(CAR))
for n, item in enumerate(("settings", "routes", "settings", "routes")):
    sh("xcrun", "simctl", "terminate", udid, BUNDLE)
    (tour / "state.json").unlink(missing_ok=True); want = f"e{n}|bar|{item}"; (tour / "command").write_text(want)
    subprocess.run(["xcrun", "simctl", "launch", udid, BUNDLE, "-galaxy.connection.mode", "bluetooth", "-navigation.mapboxSetupSeen", "YES", "-navigation.mapboxEnabled", "NO"], env=env, timeout=180)
    taken = None
    for i in range(300):
        s = state()
        if taken is None and s.get("done") == want: taken = (i, bool(s.get("items"))); say(item, "tapped, page already loaded:", taken[1])
        if s.get("items"): break
        time.sleep(0.2)
    time.sleep(6); s = state(); shot(f"e{n}-{item}")
    say("EARLY", item, "loaded before tap", taken, "bar", s.get("current"), "OK" if s.get("current") == item and s.get("items") else "BAD")
