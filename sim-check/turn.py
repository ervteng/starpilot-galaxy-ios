import json, os, pathlib, subprocess, sys, time
src = pathlib.Path(__file__).with_name("drive.py").read_text().split('say("==", phone')[0]
exec(compile(src, "drive", "exec"))
def launch_trial(n):
    os.environ["SIMCTL_CHILD_TRIAL"] = str(n); launch()
def turn(t):
    sh("xcrun", "simctl", "spawn", udid, str(here / "fold"), "turn", t); time.sleep(5)
def snap(name):
    s = state(); say(name, {k: s.get(k) for k in ("shows", "keyboard", "editor", "barHeight", "bodies", "bar", "side", "insets", "window")}); shot(name)
sh("xcrun", "simctl", "install", udid, app, timeout=600)
sh("xcrun", "simctl", "privacy", udid, "grant", "location", BUNDLE)
fold(0, 180)
for n in map(int, sys.argv[6].split(",")):
    turn("portrait"); launch_trial(n)
    go("bar", "home"); snap(f"{n}-a-upright-home")
    turn("landscape-left")
    go("bar", "home"); snap(f"{n}-b-turned-home")
    go("bar", "settings"); snap(f"{n}-b-turned-settings")
    if n < 2:
        launch_trial(n); go("bar", "home"); snap(f"{n}-c-opened-turned-home")
        go("bar", "routes"); snap(f"{n}-c-opened-turned-routes")
        turn("landscape-right"); go("bar", "home"); snap(f"{n}-d-other-way-home")
        turn("portrait"); go("bar", "home"); snap(f"{n}-e-back-upright-home")
        turn("landscape-left"); go("bar", "home"); snap(f"{n}-f-turned-again-home")
turn("portrait")
