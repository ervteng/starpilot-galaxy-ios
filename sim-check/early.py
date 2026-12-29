import json, os, pathlib, subprocess, sys, time
src = pathlib.Path(__file__).with_name("drive.py").read_text().split('say("==", phone')[0]
exec(compile(src, "drive", "exec"))
sh("xcrun", "simctl", "install", udid, app, timeout=600)
sh("xcrun", "simctl", "privacy", udid, "grant", "location", BUNDLE)
env = dict(os.environ, SIMCTL_CHILD_TOUR_DIR=str(tour), SIMCTL_CHILD_TOUR_WEB=web, SIMCTL_CHILD_TOUR_API="http://127.0.0.1:8899", SIMCTL_CHILD_CAR_UI_FIXTURE=json.dumps(CAR))
for n, taps in enumerate((["settings"], ["routes"], ["settings", "routes"], ["routes", "settings"], ["home", "settings"])):
    sh("xcrun", "simctl", "terminate", udid, BUNDLE); time.sleep(1)
    def write(k): (tour / "command").write_text(f"e{n}.{k}|bar|{taps[k]}")
    (tour / "state.json").unlink(missing_ok=True); k = 0; write(0); seen = []; want = taps[-1]
    subprocess.run(["xcrun", "simctl", "launch", udid, BUNDLE, "-galaxy.connection.mode", "bluetooth", "-navigation.mapboxSetupSeen", "YES", "-navigation.mapboxEnabled", "NO"], env=env, timeout=180)
    for i in range(1200):
        s = state()
        if s.get("done") == f"e{n}.{k}|bar|{taps[k]}":
            seen.append((k, bool(s.get("items")), s.get("current")))
            if k < len(taps) - 1: k += 1; write(k)
            elif s.get("items"): break
        time.sleep(0.05)
    time.sleep(6); s = state(); shot(f"e{n}-{'-'.join(taps)}")
    early = sorted({x for x in seen if not x[1]}); wrong = [x for x in early if x[2] != taps[x[0]]]
    say("EARLY", taps, "while loading", early, "after", s.get("current"), "BAD" if wrong or not early or s.get("current") != want else "OK")
