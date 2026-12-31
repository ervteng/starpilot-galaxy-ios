# Drive the app from a log in the iOS Simulator

A script on the Mac plays a log and sends the app the packets that a comma would broadcast over Bluetooth. The log never goes onto the simulated phone. The app decrypts and reads the packets with the same code it uses for a real comma, and one command builds the app, runs it and takes the pictures.

**This branch, `adas-lane-detail`, builds in Xcode 27.** Newer commits may not have been built. New here since `adas-overlays`, and first checked on Linux against stand-ins for Apple's and Mapbox's frameworks: Mapbox Maps 11.37.1 with Navigation SDK 3.37.1, Mapbox's own lanes, the repainted road, the overlay during directions, and `guided`. Expect to fix some compile errors first.

## Before you start

| Needed | Who |
| :--- | :--- |
| macOS Tahoe 26.6 or later with Xcode 27, and iPhone simulators for iOS 26 and iOS 27 (Xcode → Settings → Components) | Owner |
| The Mapbox **public** token, starting with `pk.`, in `~/.config/starpilot/mapbox-token` | Owner |
| A drive log **outside this clone**, for example `~/starpilot-logs/drive.spadlog` | Owner |

The owner copies the token and then runs this once:

```sh
mkdir -p ~/.config/starpilot && (umask 077; pbpaste > ~/.config/starpilot/mapbox-token)
```

Agents: don't open, print or copy that file. If it is missing, ask the owner to do this step. The script hands the token to the app through the environment and never prints it.

## Run it

```sh
git clone -b adas-lane-detail https://github.com/ervteng/starpilot-galaxy-ios.git
cd starpilot-galaxy-ios
git switch -c local/lane-detail-fixes                                  # your fixes go here
python3 tools/simulator/capture.py check                               # what is missing on this Mac

python3 tools/simulator/capture.py drive ~/starpilot-logs/drive.spadlog              # four pictures of the real drive
python3 tools/simulator/capture.py guided ~/starpilot-logs/drive.spadlog --no-build  # five, with directions running
```

**Keep it short.** These two are the whole test: one simulator, one screen, light mode. After the build they should take a few minutes together. Check only what changed. Don't add screens, looks, iOS 26, `--full` or the invented road unless the owner asks. If something looks wrong, take that one moment again with `--at`.

The first build after a change of branch downloads the newer Mapbox packages, which takes a while.

**It stops and rushes on purpose.** `drive` and `guided` play five times as fast to each moment and then hold it for the picture. They print when they do. To see the drive as it is, use `watch`.

The build is optimised, because Swift code without that runs many times slower, Mapbox's Swift packages included. `--unoptimised` builds as Xcode does by default, for a debugger. Running from Xcode gives that slower build too.

`drive` builds, installs and starts the app, and takes the log's four best moments in the shape of a car screen (`car-map`). Pictures go to `captures/DATE/`, which git ignores, with a `captures.json` that says GOOD or BAD for each.

| Option | |
| :--- | :--- |
| `--at 145 --at 165` | Your own moments, in seconds into the log |
| `--look dark`, `--screen drive-map` | Another look or screen, or several with a comma between them |
| `--full` | Every moment, both screens, light and dark. Slow, so only when the owner asks |
| `--ios 26` | Another iOS. Otherwise 27 |
| `--compare` | One more picture of the first moment, with the lanes drawn by the app |
| `--road painted`, `--road own` | Every picture with the painted road, or with the app's own drawing of the lanes |
| `--no-build` | Use the last build |
| `--udid UDID` | A certain simulator |

`tests/Fixtures/invented-road.spadlog` works with every command and shows nothing real. Use it when there is no real log. There is no land, so a plain blue map around the road is right there.

### Watch it live

```sh
python3 tools/simulator/capture.py watch ~/starpilot-logs/drive.spadlog --at 40
```

While it plays, type `hold`, `play`, `seek 75`, `speed 0.5`, `ready` or `quit`. After `hold` and `ready` it prints `READY` when the picture has stopped changing. Then take one yourself:

```sh
xcrun simctl io UDID screenshot captures/mine.png
```

In `watch`, the first 25 seconds on the way to `--at` also play five times as fast.

### Does it run smoothly?

```sh
python3 tools/simulator/capture.py timing ~/starpilot-logs/drive.spadlog --at 265 --whole
```

It plays 20 s in real time and prints where the time goes, with no places in it. `--whole` then plays the whole log five times as fast, to see that nothing crashes. That takes a minute for a drive of five.

Leave the Mac alone while it runs. A build or another busy app makes the figures worse, and the script says so when it notices.

| Line | What it tells |
| :--- | :--- |
| `Between frames` | A freeze shows as a long time at worst |
| `Our own part of a frame` | The overlay's work on the main thread, by part. 16.7 ms is all there is for one frame |
| `Mapbox's part of a frame` | What the map itself takes, with its slowest layers. The simulator draws on the Mac, so a phone differs |
| `Our car along the road` | More than a few centimetres is a jitter in our own numbers |
| `Path and other cars` | How long Mapbox takes to read the shapes. If that varies by a frame or more, they shake against the camera |
| `Packets` | Late in the app but not on the Mac: the app was busy. Late on both: the Mac was |
| `Late frames` | What happened while a frame came late, and how often the same thing happens in other frames. A cause shows up in many late frames and in few others |

### Which moments

The script looks through the log's packets and picks the best ones. List them with:

```sh
python3 tools/simulator/comma.py ~/starpilot-logs/drive.spadlog --moments
```

| Name | Shows |
| :--- | :--- |
| `brake-lights` | The rear light bar just after it comes on |
| `fastest` | The path reaching far ahead |
| `close-lead`, `most-cars` | Other cars |
| `bend`, `corner` | The path bending with the road |
| `lane-change`, `blinker` | The path in amber |
| `steering` | openpilot steering |
| `standstill` | Stopped at a light or in traffic |

### Which road is it?

Each line and each entry in `captures.json` says which road is under the car:

| `road` | |
| :--- | :--- |
| `lane detail` | Mapbox's lanes, drawn by its Standard style |
| `lane detail, drawn by the app` | The same lanes from the same data, drawn by the app: with `--road own` or `--compare`, or because the map didn't take the setting |
| `painted` | A road painted by the app, where Mapbox has no lanes or they couldn't be read |
| `plain` | None of these, and always BAD |

**Raised roads:** the line also gives the road's height above the ground. If the path doesn't show there, the script takes that moment once more by itself, with another way to lift the path. That picture's name ends in `-blocks`. Send both.

**Direction:** `turned … degrees onto the lane` is the correction to the car's bearing. With a lead, it says how far the lead is from the middle of its lane with and without it.

The same line holds what is needed when lanes don't show: `Mapbox's drawing` is its setting as the map gives it back, `zoom` has to be 16 or more, `tiles` says whether the lane data was read, and `first problem` what went wrong first.

### The drive with directions

`guided` goes through the whole log once, with turn-by-turn directions running, on the phone's guidance page. The position comes from the log, and the directions from the app's own router, to a place 800 m past the log's end.

1. It checks that the route follows the road that was really driven. If the router prefers another one, it asks again through places on the drive. If that doesn't help, the picture is BAD and it stops. `--route log` then makes the directions from the log itself.
2. It holds on the way to the big turns, in them, and in a lane change. In between it plays five times as fast. Around each maneuver it plays in real time, so that the app doesn't miss one.
3. Each picture has to show a live overlay, running guidance, the route under the path, and the right next maneuver. If the app left the route and asked for a new one, the picture is BAD, because the log and the route are the same road.

The invented road isn't on any map, so its directions are made from the log. `--screen car-map` shows the same in a car screen's shape.

The route is a wide band under the path. It starts in the car's own lane and joins the router's line about 120 m ahead.

With the phone on its side, the turn card and the arrival card stand in one column at the left, and the car in the middle of the rest. That is only while the overlay shows. Upright, and when you move the map yourself, they are where they always were.

### Navigation pages

```sh
python3 tools/simulator/capture.py navigation --from=LAT,LON --to=LAT,LON --ios 27
```

It takes the saved places (with invented names), the route preview, and guidance at three places while the simulated phone drives the route. Use the `=`, because a latitude can start with a minus. These work anywhere, so pick two public places in a city that the owner doesn't live in. With a log in place of `--from` and `--to`, it uses the log's first and last places, which are real.

The overlay isn't on these, because no comma is sending. `guided` shows both together.

Turn the simulator upright first if you want the phone's usual look (**Device → Rotate**). `simctl` can't do it.

### rlogs

A `.spadlog` holds packets that the plugin's encoder made. To play rlogs directly, add clones of the plugin and of StarPilot. The converted file is temporary and outside this clone.

```sh
python3 -m pip install pycapnp zstandard     # ask the owner first
python3 tools/simulator/capture.py drive SEGMENT.zst NEXT.zst --plugin ../starpilot-bt-vis --starpilot ../StarPilot
```

`--lamp 916:11` adds the brake lights to logs from older StarPilot builds. The plugin's `tools/rlog_to_spad.py --help` explains it.

## Good or bad?

The script checks every picture and tries a bad one twice. If some of Mapbox's lanes came late, it plays the last seconds again. A path that a bridge hides is fine, and the script says how much of it is left. It also names the cars that stand, which way they face and what the lanes there say. **Also look at each one yourself.**

| Bad | Likely cause |
| :--- | :--- |
| No Mapbox token | The owner's step above |
| One flat colour, or the style did not load | No internet, or Mapbox refused the token |
| The map was still loading | A slow connection. Run it again with `--no-build` |
| The packets did not open, or the stream was not live | A bug in `ADASLink.swift` or `ADASStream.swift` |
| Our own car is cut off, or isn't on a road, or the road has a hole under the path | A bug in the drawing. Say which moment |
| The route isn't drawn, or the banner doesn't show the next maneuver | A bug in guidance or in `ADASRouteLine.swift` |
| The app did not answer | It crashed. `xcrun simctl spawn UDID log show --last 2m --predicate 'process == "GalaxyBluetooth"'` |

A good Drive Map picture has a street map with buildings, a road in one colour under the car, the white car near the bottom **seen from behind**, a green and blue path ahead, white lane lines, and other cars in their lanes. These are worth reporting:

- A car faces the wrong way, floats, sinks or is far too bright or dark. The direction is `rotation` in `ADASMapDriver.swift`, and the brightness `modelEmissiveStrength`.
- Cars are plain blocks. The models didn't load, and the app's log says why.
- The path or cars slide against the map while it plays.
- The road is missing, or doesn't sit on Mapbox's road.
- With `lane detail`: two sets of lane lines, a car under a raised road or floating over it, or the path hidden inside the road.
- With `painted`: see-through steps, a square end, or cars of our own direction beside the road. A building's shadow across the road at dusk is Mapbox's and is right.

## When it doesn't compile

`capture.py build --ios 27` prints the errors, and the whole log is in `build/simulator/xcodebuild.log`.

1. Fix the first error in each file, then build again, because later ones often follow from it.
2. Keep each fix small and keep what the code does. The likely places are the newest files: `MapboxLaneDetail`, `ADASLink`, `ADASMapDriver` and `MapboxDriveView` in `GalaxyBluetooth/Navigation`.
3. "Unable to type-check this expression in reasonable time" in `MapboxDriveView.swift`: move part of the view into a property or function of its own.
4. A Mapbox name that doesn't exist: look at the version in the build folder (`build/simulator/SourcePackages/checkouts`). Don't update one Mapbox package alone: Navigation SDK 3.37.1 takes exactly Maps SDK 11.37.1.
5. Don't change signing settings. Simulators don't need them.
6. Run the checks in [AGENTS.md](../AGENTS.md), and commit to `local/lane-detail-fixes`. **Don't push** unless the owner says so. Give them `git log --stat origin/adas-lane-detail..` and one line on each fix.

If the branch has moved on, `git fetch && git rebase origin/adas-lane-detail` on your local branch.

## CarPlay

`car-map` is the Drive Map in a car screen's shape. It has none of Apple's buttons or cards, so **don't call it a CarPlay screenshot**.

Confirmed in Apple's documentation, December 2026:

- With Xcode 27, CarPlay runs in **CarPlay Simulator**, which opens from Device Hub and needs a **real iPhone on a USB cable**. [Testing your app in CarPlay Simulator](https://developer.apple.com/documentation/carplay/testing-your-app-in-carplay-simulator)
- The Xcode 27.3 release notes say that Device Hub does not support CarPlay with the iOS Simulator. [Release notes](https://developer.apple.com/documentation/xcode-release-notes/xcode-27_3-release-notes) So an iOS 26 simulator under Xcode 27 doesn't show a car screen either.
- The app has to be signed with a profile that includes the CarPlay entitlement, or it doesn't appear there.

To try, and not confirmed: if the owner also has **Xcode 26**, its Simulator app has **I/O → External Displays → CarPlay**.

1. Start with `DEVELOPER_DIR=/Applications/Xcode-26.app/Contents/Developer python3 tools/simulator/capture.py watch LOG --screen navigation --ios 26`, with the path to that Xcode.
2. Open the car screen from that menu, then the app in it, then **Navigation → Drive Map**.
3. Type `hold` and `ready`, then take the car screen:

```sh
xcrun simctl io UDID enumerate                                       # is there a second screen?
xcrun simctl io UDID screenshot --display=external captures/carplay.png
```

On a real iPhone this link doesn't work, because it listens to the Mac itself only. There the overlay needs a paired comma. Guidance works without one.

There are unofficial tools that switch CarPlay on in newer simulators through private parts of Xcode. Don't install one unless the owner says so.

## Before a picture leaves the Mac

`captures.json` says what each picture shows.

- **Everything from a real log shows a real place:** street names, buildings and the route. So do `guided` and navigation pictures made from a log.
- **Navigation pictures with `--from` and `--to`** show the places you gave.
- **The invented road** shows nothing real.

The owner decides which ones to share. Don't upload, attach or commit any.

Maps and routes come from Mapbox and Apple, so those two receive the positions while it runs, as in normal use. Directions requests stay under the app's own limits.

## How it works

`tools/simulator/comma.py` stands in for the comma. It reads the log, encrypts each packet as the plugin does, and sends it to the app over `127.0.0.1` at the log's own times. It also moves the simulated phone with `simctl location`.

`ADASLink.swift` takes the place of Bluetooth. It hands each packet to the same closure that the Bluetooth connection calls. It exists only in debug builds for the simulator, and does nothing unless the app is started with `-adas-port`. The encryption key is a fixed one that anyone may know, and it opens nothing else.

To reach a moment, the sender first plays the 25 seconds before it, five times as fast up to the last two, because the app works out the lane and position from the past. On a five-minute drive this put the car within 0.4 m of where the whole drive in real time puts it, always in the same lane. When the next moment is that close, it plays on without starting again. To hold it, the app's clock stops at that packet while the same packet keeps coming with new numbers and times, so the stream stays live.

The older way still works: **Map appearance → Replay and tuning** opens a log from the Files app.
