import json, os, pathlib, subprocess, sys, time
src = pathlib.Path(__file__).with_name("drive.py").read_text().split('say("==", phone')[0]
exec(compile(src, "drive", "exec"))
sh("xcrun", "simctl", "install", udid, app, timeout=600)
env = dict(os.environ, SIMCTL_CHILD_TOUR_DIR=str(tour), SIMCTL_CHILD_TOUR_WEB=web, SIMCTL_CHILD_TOUR_API="http://127.0.0.1:8899", SIMCTL_CHILD_CAR_UI_FIXTURE=json.dumps(CAR))
bad = 0; total = 0
for lap in range(4):
    for wait in (0, 0.15, 0.4, 0.8):
        for first, second in (("routes", "settings"), ("settings", "routes")):
            sh("xcrun", "simctl", "terminate", udid, BUNDLE); time.sleep(0.5)
            one, two = f"r{total}.0|bar|{first}", f"r{total}.1|bar|{second}"
            (tour / "state.json").unlink(missing_ok=True); (tour / "command").write_text(one)
            subprocess.run(["xcrun", "simctl", "launch", udid, BUNDLE, "-galaxy.connection.mode", "bluetooth", "-navigation.mapboxSetupSeen", "YES", "-navigation.mapboxEnabled", "NO"], env=env, timeout=180)
            end = time.time() + 40
            while time.time() < end and state().get("done") != one: time.sleep(0.02)
            time.sleep(wait); loading = not state().get("items"); (tour / "command").write_text(two)
            while time.time() < end and not (state().get("done") == two and state().get("items")): time.sleep(0.05)
            time.sleep(4); at = state().get("current"); ok = at == second; bad += not ok; total += 1
            say("RACE", first, second, "wait", wait, "loading", loading, "ended", at, "OK" if ok else "BAD")
            if not ok: shot(f"bad{total}")
say("RACE TOTAL", total, "BAD", bad)
