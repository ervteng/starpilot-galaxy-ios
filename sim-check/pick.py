import json, subprocess, sys
want = {"duo": ["iPhone Duo"], "small": ["iPhone SE (3rd generation)", "iPhone 17e", "iPhone 17"], "large": ["iPhone 18 Pro Max", "iPhone 17 Pro Max"]}[sys.argv[1]]
runtimes = [r for r in json.loads(subprocess.check_output(["xcrun", "simctl", "list", "runtimes", "-j"]))["runtimes"] if r["isAvailable"] and ".iOS-" in r["identifier"]]
runtimes.sort(key=lambda r: [int(x) for x in r["version"].split(".")], reverse=True)
for name in want:
    for r in runtimes:
        for t in r.get("supportedDeviceTypes", []):
            if t["name"] == name:
                print(name, r["identifier"])
                print(subprocess.check_output(["xcrun", "simctl", "create", "check " + sys.argv[1], t["identifier"], r["identifier"]], text=True).strip()); sys.exit()
sys.exit("no simulator")
