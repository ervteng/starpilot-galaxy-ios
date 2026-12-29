import json, os, pathlib, subprocess, sys, time
src = pathlib.Path(__file__).with_name("drive.py").read_text().split('say("==", phone')[0]
exec(compile(src, "drive", "exec"))
seen = 0
def launch_trial(n):
    global seen
    os.environ["SIMCTL_CHILD_TRIAL"] = str(n); launch(); seen = 0
def turn(t):
    if phone == "duo": sh("xcrun", "simctl", "spawn", udid, str(here / "fold"), "turn", t)
    else: sh("xcrun", "devicectl", "device", "orientation", "set", {"portrait": "portrait", "landscape-left": "landscapeLeft", "landscape-right": "landscapeRight"}[t], "-d", udid, "-q")
    time.sleep(5)
def snap(name):
    global seen
    time.sleep(1); s = state(); notes = s.get("notes") or []
    for n in notes[seen:]: say("   note", n)
    seen = len(notes)
    say(name, {k: s.get(k) for k in ("shows", "keyboard", "bar", "side", "window")}); shot(name)
sh("xcrun", "simctl", "install", udid, app, timeout=600)
sh("xcrun", "simctl", "privacy", udid, "grant", "location", BUNDLE)
if phone == "duo": fold(0, 180)
for n in map(int, sys.argv[6].split(",")):
    turn("portrait"); launch_trial(n); go("bar", "home"); snap(f"{n}-a-upright")
    for i in range(4):
        turn("landscape-left" if i % 2 == 0 else "landscape-right"); snap(f"{n}-b{i}-turned")
        if i == 0: go("bar", "settings"); snap(f"{n}-b{i}-turned-settings"); go("bar", "home")
        turn("portrait"); snap(f"{n}-b{i}-upright")
    go("type", "on"); snap(f"{n}-c-upright-typing"); go("type", "off"); snap(f"{n}-c-upright-done")
    turn("landscape-left"); go("type", "on"); snap(f"{n}-d-turned-typing"); go("type", "off"); snap(f"{n}-d-turned-done")
    go("type", "on"); turn("portrait"); snap(f"{n}-e-typing-back-upright"); turn("landscape-left"); snap(f"{n}-e-typing-turned"); go("type", "off"); snap(f"{n}-e-done")
turn("portrait")
if phone == "duo": fold(180, 0); snap("z-folded")
