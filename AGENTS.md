# For coding agents

- **Run the app in a simulator, drive it from a log and take pictures:** [docs/simulator.md](docs/simulator.md). Read it first. It has the commands, what a good picture looks like, how to play a drive with directions running, and what to do about compile errors.
- **What the overlay is and where its code is:** [docs/adas-overlays.md](docs/adas-overlays.md).

## Rules

- **Keep test runs short:** the two commands in docs/simulator.md, a few minutes after the build. Test only what changed, and ask before running more.
- This repository is public. Never commit a drive log, a picture of a real drive, a coordinate, a street or place name from a log, a token, an email address or a device ID.
- Drive logs stay outside the clone. Read them from the path the owner gives you.
- Never print, paste or commit the Mapbox token. The tools read it from the owner's file themselves. Don't open that file.
- Commit fixes on a local branch. Pushing is for the owner to do.
- Don't change the team, bundle identifiers, entitlements or other signing settings.
- The overlay only shows data. Nothing in the app may send controls to the car.
- Python tools use the standard library and work with Python 3.9, which comes with Xcode.

## Checks

```sh
python3 -m unittest discover -s tests/simulator     # the simulator tools. No Xcode needed
xcodebuild test -project GalaxyBluetooth.xcodeproj -scheme GalaxyBluetooth -only-testing:GalaxyBluetoothTests \
  -destination 'platform=iOS Simulator,id=UDID' -derivedDataPath build/simulator SWIFT_OPTIMIZATION_LEVEL=-O SWIFT_COMPILATION_MODE=wholemodule
```

The last two settings are the ones `capture.py` builds with. Without them everything is built again each time you change between the two.
