# Drive the app from a log in the iOS Simulator

A script on the Mac plays a log and sends the app the packets that a comma would broadcast over Bluetooth. The log never goes onto the simulated phone. The app decrypts and reads the packets with the same code it uses for a real comma, and one command builds the app, runs it and takes the pictures.

**This branch, `adas-lane-detail`, has not been built in Xcode yet.** The branch it comes from, `adas-overlays`, builds and runs in the iOS 27 simulator. New here, and only checked on Linux against stand-ins for Apple's and Mapbox's frameworks: Mapbox Maps 11.37.1 with Navigation SDK 3.37.1, Mapbox's own lanes, the repainted road, the overlay during directions, and `guided`. Expect to fix some compile errors first.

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

python3 tools/simulator/capture.py drive tests/Fixtures/invented-road.spadlog --ios 27   # invented road at sea: does it work at all?
python3 tools/simulator/capture.py drive ~/starpilot-logs/drive.spadlog --ios 27         # the real drive
python3 tools/simulator/capture.py drive ~/starpilot-logs/drive.spadlog --ios 26

python3 tools/simulator/capture.py guided tests/Fixtures/invented-road.spadlog --ios 27  # the same two, with directions running
python3 tools/simulator/capture.py guided ~/starpilot-logs/drive.spadlog --ios 27
```

The first build after a change of branch downloads the newer Mapbox packages, which takes a while.

Each `drive` run builds, installs, starts the app and takes every moment in light and dark, as the full screen (`drive-map`) and in the shape of a car screen (`car-map`). Pictures go to `captures/DATE/`, which git ignores, with a `captures.json` that says GOOD or BAD for each.

| Option | |
| :--- | :--- |
| `--at 145 --at 165` | Your own moments, in seconds into the log |
| `--look dark`, `--screen car-map` | Only some of the pictures |
| `--road painted`, `--road detail` | Only our painted road, or only Mapbox's lanes, to compare them. Otherwise Mapbox's lanes where it has them |
| `--no-build` | Use the last build |
| `--udid UDID` | A certain simulator |

On the invented road there is no land, so a plain blue map around the road is right there.

### Watch it live

```sh
python3 tools/simulator/capture.py watch ~/starpilot-logs/drive.spadlog --at 40
```

While it plays, type `hold`, `play`, `seek 75`, `speed 0.5`, `ready` or `quit`. After `hold` and `ready` it prints `READY` when the picture has stopped changing. Then take one yourself:

```sh
xcrun simctl io UDID screenshot captures/mine.png
```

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
| `lane detail` | Mapbox's own lanes, with its heights |
| `painted` | Ours, where Mapbox has no lanes or they couldn't be read |
| `plain` | Neither. That is a fault on the street map |

`laneDetail` in `captures.json` says why there are no lanes, and `roadHeight` how high the road under the car is, in metres. If every picture of a real drive says `painted`, look at `MapboxLaneDetail.swift`: reading Mapbox's lanes on iOS is the least certain part of this branch.

### The drive with directions

`guided` plays the whole log once for each screen, with turn-by-turn directions running. The position comes from the log, and the directions from the app's own router, to a place 800 m past the log's end.

1. It checks that the route follows the road that was really driven. If the router prefers another one, it asks again through places on the drive. If that doesn't help, the picture is BAD and it stops. `--route log` then makes the directions from the log itself.
2. It holds before each maneuver, in the big turns, after them, and in a lane change. Long stops are played faster.
3. Each picture has to show a live overlay, running guidance, the route under the path, and the right next maneuver. If the app left the route and asked for a new one, the picture is BAD, because the log and the route are the same road.

The invented road isn't on any map, so its directions are made from the log. A five-minute log takes about five minutes for each screen, `navigation` (the phone's guidance page) and `car-map`.

The route is a wide band under the path. It starts in the car's own lane and joins the router's line about 120 m ahead.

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

The script checks every picture and tries a bad one twice. **Also look at each one yourself.**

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

To reach a moment, the sender first plays the 25 seconds before it, because the app works out the lane and position from the past. To hold it, the app's clock stops at that packet while the same packet keeps coming with new numbers and times, so the stream stays live.

The older way still works: **Map appearance → Replay and tuning** opens a log from the Files app.
