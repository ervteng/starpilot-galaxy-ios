# openpilot on the CarPlay map

The Drive Map shows openpilot's planned path, its lane lines and the cars it sees, drawn on the Mapbox map in real metres. The data comes from the **ADAS BLE Stream** plugin on the comma, over Bluetooth, encrypted with the pairing key that this phone already has. The plugin and the full plan are in [starpilot-bt-vis](https://github.com/ervteng/starpilot-bt-vis).

**It is a picture of openpilot's plan, not a safety system.** Nothing here sends anything to the car.

## What has run

`adas-overlays` builds in Xcode 27 and runs in the iOS 27 simulator, with Mapbox Maps 11.16. This branch, `adas-lane-detail`, has the newer Mapbox packages and more. It builds in Xcode 27. There the app reads Mapbox's lanes. Its own drawing of them has not been seen on a Mac yet.

| | |
| :--- | :--- |
| Packets, decryption, position, lane choice, road and overlay shapes | Compiled on Linux. 60 unit tests pass, and position and lanes match the plan's browser demo |
| Sorting Mapbox's lane tiles | Tested on Mapbox's public sample tiles |
| Map, Mapbox's lanes, cars, path, simulator link, reading the lane tiles | An earlier version ran in the iOS Simulator |
| The newest changes to the map code, raised roads above all | Compiled only against hand-written stand-ins for Apple's and Mapbox's frameworks. Not seen on a Mac yet |
| The calls that changed between the Mapbox versions | Compared in the SDKs' source. Parts that ship as binaries couldn't be compared |
| Overlay during directions, `NavigationModel`, `MapboxDriveView`, `NavigationHome` | Checked for syntax |
| **An iPhone, CarPlay, a comma's Bluetooth or a car** | **Never** |

Unconfirmed until it runs with Mapbox's real binaries:

- shapes lifted onto raised roads as fills with a height (`fillZOffset`). An earlier try with lifted lines drew nothing
- the bearing corrected from the map's lane lines, on real lane data

Expect to fix a few compile errors first.

## Try it

### On an iPhone or in the Simulator, without CarPlay

**Fastest: [simulator.md](simulator.md).** One command builds the app, plays a log from the Mac as Bluetooth packets and takes pictures. The steps below are the manual way.

The whole overlay shows on the phone's own screen. It needs no CarPlay entitlement, comma or Bluetooth.

1. Open `GalaxyBluetooth.xcodeproj`, choose an iOS Simulator and run it. For a real iPhone, keep the project's signing settings if you're on its Apple developer team. Otherwise change the team, bundle identifiers and app group in your local copy, and take both CarPlay entitlements out of `CarPlay.entitlements` if yours has none.
2. Run the unit tests (**Product → Test**).
3. In **Navigation settings → Map appearance**, choose the Mapbox display map and save your public token. Leave **Show path, lanes and cars** on.
4. Put a `.spadlog` file in the Files app. In the Simulator, drag it onto the window. `tools/rlog_to_spad.py` in the plugin's repository makes one from your own logs. Keep those files out of this repository: they contain where you drove.
5. In a debug build, open **Map appearance → Replay and tuning** and open the file. The map on top is the same view that CarPlay shows. **Full map** hides the controls.

### In CarPlay

Apple's `carplay-maps` entitlement has to be in your provisioning profile. Without it the app doesn't appear, in a car or in CarPlay Simulator. With Xcode 27, CarPlay Simulator needs a real iPhone on a USB cable. [What Apple says, and what to try](simulator.md#carplay)

Open **Drive Map** in CarPlay. The car button on the map shows or hides the overlay.

### With the comma

Pair the phone with the comma and install the plugin. While parked, use its **Parked Test Pattern** to check that Bluetooth works. The pattern has no position, so the phone's own position places it on the map.

## Where things are

All in `GalaxyBluetooth/Navigation`.

| File | What it does |
| :--- | :--- |
| `ADASPacket`, `ADASStreamOpener` | Reads and decrypts the stream |
| `ADASStream` | Joins Bluetooth, the phone's GPS and the map. Decides when the stream is live |
| `ADASPose` | Where the car is, smoothed, up to now |
| `LaneChooser` | Which lane, from past evidence only |
| `ADASRoadLine`, `MapboxLanes` | The road ahead and its lane counts from Mapbox |
| `MapboxLaneDetail`, `ADASLaneTiles`, `ADASLaneDetail` | Mapbox's own lanes and road heights: reading the tiles, putting their pieces together, and finding the lane beside the car |
| `ADASTelemetry` | Puts these together. `ADASTuning` holds every adjustable value |
| `ADASRoadSurface`, `ADASOverlayGeometry`, `ADASRouteLine` | The shapes to draw |
| `ADASMapDriver` | Draws them on the Mapbox map, each frame |
| `ADASReplayPlayer` | Replay and tuning, in debug builds only |
| `ADASTiming` | Where the time goes, for `capture.py timing`, in debug builds only |
| `ADASLink`, `ADASLinkFrames` | Packets from a Mac in place of Bluetooth, in debug builds for the simulator only |

If the stream stops, the overlay fades within about a second and the usual map returns after three.

## The road

Where Mapbox has lane detail, the Standard style draws it: lanes, arrows, crosswalks and raised roads. The car, path, route and other cars sit on the height of the car's own road. If the map doesn't take that setting, the app draws the same lanes itself, flat. Where Mapbox has none, or before its lanes have arrived, the app paints a road:

- along the mapped line, as wide as the lanes that are known
- along the car's own track and path, with the lanes beside it that other cars have used in the last few seconds. This covers corners, ramps and turn lanes that the map doesn't have.

The painted lane lines follow the ones that openpilot sees, and give way to them ahead of the car. Paint is never see-through on a mapped road. It narrows and ends on top of Mapbox's own road.

**Under a bridge.** The map paints flat shapes over everything, a bridge above them too. So wherever Mapbox draws raised roads, the path, the shadows and the route are lifted a hand's width, and then a bridge hides them as it hides the cars. The map draws labels over everything, so the lead's distance goes while a bridge hides the lead.

**Which lane.** On a road wider than the comma can see across, its evidence fits no lane. Then the car goes to its place in the lane nearest to GPS, by the camera's distance to the lines, and stays with that lane. If GPS is off by more than half a lane, that is the lane beside the right one. A lane change takes the car one lane over. The camera can lose the lines halfway, and then the comma counts no crossing. The app sees it by the blinker and by where in its lane the car is afterwards.

**Which way cars face.** A car that drives towards us faces us. One that stands is turned around if an arrow painted on its lanes points towards us, or if the only yellow line beside them is on their outer side. If the two disagree, or neither is there, it points our way.

**Known limits.** On a road below street level the overlay stays at street level. The satellite map has no lane detail and no painted road.

**Direction.** GPS gives the car's bearing to about a degree, which moves a car 40 m ahead by most of a metre. Where the camera and the map show the same lane lines, the angle between them corrects it, averaged over the last 1.5 s. One line is enough. Other cars turn with ours and are never moved into a lane: they stay where the car's sensors put them.

**Reading the lanes.** Mapbox hands over its lanes on the main thread, and all at once they take about 50 ms, a late frame. So the app asks for them in parts of about 300 shapes, one in each frame, and puts them together in the background. If the parts ever hold less than the whole, it goes back to asking for all at once. The map also has a SwiftUI view of its own, so a new GPS fix doesn't make SwiftUI go through the map again.

## Directions

While the phone or CarPlay gives directions, the overlay stays on, and the route is a wide band under the path. It starts in the car's own lane and joins the router's line about 120 m ahead. Without the overlay, the app's usual route line is back.

## Cars

`Models/own-car.glb` is this car, `Models/own-car-braking.glb` is the same car with its brake lights on, and `Models/other-car.glb` is every other one. All are original, made for this project from code. No third-party model or licence is involved. To change one:

```sh
pip install numpy pillow
python3 tools/pack_car_models.py new-car.glb GalaxyBluetooth/Models/own-car.glb --texture 1024
```

Your car's rear lights come on while the comma reports that its brake lights are on, also when openpilot brakes. They need plugin 0.2.0 and a StarPilot build that can read them for your car. When the data is over half a second old, they go dark. Other cars never show brake lights, because nothing says when they brake.

The script joins the parts and shrinks the picture, so that a car takes 4 or 5 draw calls instead of about 40. If a model can't be loaded, or **Cars** is set to **Plain blocks** in tuning, simple raised shapes take its place. If cars face the wrong way, correct `rotation` in `ADASMapDriver`.

## Mapbox

- **Versions:** Maps SDK 11.37.1 and Navigation SDK 3.37.1, both exact. Each Navigation SDK takes exactly one Maps SDK, so update them together. Lane detail needs Maps 11.30 or later.
- **Lane detail:** `showHdRoads` in the Standard style, from zoom 16. It has to be there when the style loads: set later, iOS accepted it and drew nothing. To know the lanes and road heights, the app reads the same tiles through a layer that can't be seen. **Road** in the tuning screen switches to the app's own drawing or the painted road.
- **Lane counts:** they come from the active route, else the Navigation SDK's road graph, else the Directions service. The road graph is a public beta, and Mapbox may change its terms or price.
- **Cost:** at most 300 Directions requests an hour and 20,000 a month, and 4 free-drive trips an hour and 500 a month, on this phone. Other apps on the same token count too. Check them against your plan at Mapbox.
- **Storage:** no answer from Mapbox is saved.
- **Small CarPlay dashboard map:** it follows the car, without the overlay.
