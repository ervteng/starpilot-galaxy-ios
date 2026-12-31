# openpilot on the CarPlay map

The Drive Map shows openpilot's planned path, its lane lines and the cars it sees, drawn on the Mapbox map in real metres. The data comes from the **ADAS BLE Stream** plugin on the comma, over Bluetooth, encrypted with the pairing key that this phone already has. The plugin and the full plan are in [starpilot-bt-vis](https://github.com/ervteng/starpilot-bt-vis).

**It is a picture of openpilot's plan, not a safety system.** Nothing here sends anything to the car.

## Not yet run

This code was written on Linux, without Xcode.

| | |
| :--- | :--- |
| Packets, decryption, position, lane choice, road and overlay shapes | Compiled on Linux. 49 unit tests pass, and results match the plan's browser demo |
| Mapbox lanes, stream, map drawing, replay player, simulator link | Compiled only against hand-written stand-ins for Apple's and Mapbox's frameworks |
| Bluetooth changes, CarPlay screens, settings, replay screen, project file | Checked for syntax at most. **Never compiled** |
| Car models | Checked in a small renderer of our own. **Never loaded by Mapbox on iOS**, so their direction and brightness are unconfirmed |
| **All of it in Xcode, on an iPhone, in CarPlay, with a comma or in a car** | **Never** |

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
| `ADASLaneDetail` | Lane outlines and road heights. Nothing feeds it yet, see below |
| `ADASTelemetry` | Puts these together. `ADASTuning` holds every adjustable value |
| `ADASRoadSurface`, `ADASOverlayGeometry` | The shapes to draw |
| `ADASMapDriver` | Draws them on the Mapbox map, each frame |
| `ADASReplayPlayer` | Replay and tuning, in debug builds only |
| `ADASLink`, `ADASLinkFrames` | Packets from a Mac in place of Bluetooth, in debug builds for the simulator only |

If the stream stops, the overlay fades within about a second and the usual map returns after three.

## Cars

`Models/own-car.glb` is this car, `Models/own-car-braking.glb` is the same car with its brake lights on, and `Models/other-car.glb` is every other one. All are original, made for this project from code. No third-party model or licence is involved. To change one:

```sh
pip install numpy pillow
python3 tools/pack_car_models.py new-car.glb GalaxyBluetooth/Models/own-car.glb --texture 1024
```

Your car's rear lights come on while the comma reports that its brake lights are on, also when openpilot brakes. They need plugin 0.2.0 and a StarPilot build that can read them for your car. When the data is over half a second old, they go dark. Other cars never show brake lights, because nothing says when they brake.

The script joins the parts and shrinks the picture, so that a car takes 4 or 5 draw calls instead of about 40. If a model can't be loaded, or **Cars** is set to **Plain blocks** in tuning, simple raised shapes take its place. If cars face the wrong way, correct `rotation` in `ADASMapDriver`.

## Mapbox

- **Lane detail:** Mapbox's own drawn lanes need Maps SDK 11.30 or later. The Navigation SDK this app uses pins 11.16, so the app paints a plain road with the right number of lanes instead. `ADASLaneDetail` is ready for the newer SDK.
- **Lane counts:** they come from the active route, else the Navigation SDK's road graph, else the Directions service. The road graph is a public beta, and Mapbox may change its terms or price.
- **Cost:** at most 300 Directions requests an hour and 20,000 a month, and 4 free-drive trips an hour and 500 a month, on this phone. Other apps on the same token count too. Check them against your plan at Mapbox.
- **Storage:** no answer from Mapbox is saved.
- **Small CarPlay dashboard map:** it follows the car, without the overlay.
