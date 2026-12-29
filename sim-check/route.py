import json, os, pathlib, subprocess, sys, time
src = pathlib.Path(__file__).with_name("drive.py").read_text().split('say("==", phone')[0]
src = src.replace(', "-navigation.mapboxEnabled", "NO"', ', "--preview-route"')
exec(compile(src, "drive", "exec"))
short = label == "before"
def alive(at):
    if "link.galaxy" not in sh("xcrun", "simctl", "spawn", udid, "launchctl", "list"): say("APP GONE", at); launch()
def trip(tag, extra=True):
    for kind in ("apple", "mapbox"):
        go("drive", kind); time.sleep(4); shot(f"{tag}-{kind}"); say("route running", state().get("route")); alive(tag + kind)
    if not extra: return
    for item in ("home", "settings", "map"): go("bar", item); time.sleep(1); shot(f"{tag}-while-driving-{item}")
    go("drive", "plan"); shot(f"{tag}-choosing"); go("drive", "off"); shot(f"{tag}-ended"); go("drive", "mapbox")
sh("xcrun", "simctl", "install", udid, app, timeout=600)
sh("xcrun", "simctl", "privacy", udid, "grant", "location", BUNDLE)
sh("xcrun", "simctl", "ui", udid, "appearance", "dark")
if phone == "duo":
    fold(180, 0); launch(); trip("1-folded", not short); fold(0, 180); trip("2-unfolded", not short)
    fold(180, 0); trip("3-refolded", False)
    if not short:
        fold(0, 180); launch(); trip("4-unfolded-fresh", False); turned("landscape-left"); trip("5-turned"); turned("portrait"); trip("6-back", False)
        fold(180, 0); launch(); trip("7-folded-fresh", False)
else:
    launch(); trip("1")
    for turn in ("landscapeLeft", "portrait"):
        sh("xcrun", "devicectl", "device", "orientation", "set", turn, "-d", udid, "-q"); time.sleep(4); trip(f"2-{turn}", False)
