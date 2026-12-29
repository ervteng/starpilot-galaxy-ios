#!/bin/bash
set -x
phone=$1; here=$(cd "$(dirname "$0")" && pwd); repo=$(cd "$here/.." && pwd); res=$RUNNER_TEMP/results; mkdir -p "$res"; cd "$repo"
for x in 27.2 27.1; do [ -d /Applications/Xcode_$x.app ] && { export DEVELOPER_DIR=/Applications/Xcode_$x.app/Contents/Developer; break; }; done
{ sw_vers; xcodebuild -version; xcrun simctl list runtimes; xcrun simctl list devicetypes | grep -i iphone; } > "$res/setup.txt" 2>&1
web=$RUNNER_TEMP/galaxy/openpilot/starpilot/galaxy/web; ls "$web" >> "$res/setup.txt"
xcrun -sdk iphonesimulator clang -arch arm64 -mios-simulator-version-min=17.0 -fobjc-arc -framework Foundation -o "$here/fold" "$here/fold.m" >> "$res/setup.txt" 2>&1 && codesign -f -s - "$here/fold"
build() {
  python3 "$here/inject.py" "$repo" && xcodebuild -project GalaxyBluetooth.xcodeproj -scheme GalaxyBluetooth -configuration Debug -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' -derivedDataPath "$RUNNER_TEMP/dd" ARCHS=arm64 ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO $1 > "$res/build-$2.log" 2>&1
  local ok=$?; grep -E "error:|BUILD|TEST BUILD" "$res/build-$2.log" | sort -u | tail -30 > "$res/build-$2.txt"; rm "$res/build-$2.log"
  git checkout -q -- GalaxyBluetooth; return $ok
}
build build-for-testing fixed || exit 1
rm -rf "$RUNNER_TEMP/fixed"; cp -R "$RUNNER_TEMP/dd/Build/Products" "$RUNNER_TEMP/fixed"
if [ "$OLD" = yes ]; then
git checkout -q "$BASELINE" -- GalaxyBluetooth/GalaxyRootView.swift && git reset -q && python3 "$here/inject.py" "$repo" && xcodebuild -project GalaxyBluetooth.xcodeproj -scheme GalaxyBluetooth -configuration Debug -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' -derivedDataPath "$RUNNER_TEMP/dd" ARCHS=arm64 ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO build 2>&1 | grep -E "error:|BUILD" | sort -u > "$res/build-now.txt"
fi
git checkout -q -- GalaxyBluetooth; git status --short
export SIM=$(python3 "$here/pick.py" "$phone" | tee -a "$res/setup.txt" | tail -1)
[ -n "$SIM" ] || exit 1
xcrun simctl boot "$SIM"; xcrun simctl bootstatus "$SIM" -b | tail -2; uptime >> "$res/setup.txt"
python3 "$here/api.py" 8899 & api=$!
python3 "$here/drive.py" "$phone" fixed "$RUNNER_TEMP/fixed/Debug-iphonesimulator/GalaxyBluetooth.app" "$web" "$res/fixed"
[ "$OLD" = yes ] && python3 "$here/drive.py" "$phone" now "$RUNNER_TEMP/dd/Build/Products/Debug-iphonesimulator/GalaxyBluetooth.app" "$web" "$res/now"
python3 "$here/early.py" "$phone" early "$RUNNER_TEMP/fixed/Debug-iphonesimulator/GalaxyBluetooth.app" "$web" "$res/early"
python3 "$here/race.py" "$phone" race "$RUNNER_TEMP/fixed/Debug-iphonesimulator/GalaxyBluetooth.app" "$web" "$res/race"
if [ "$phone" = small ]; then
  cp "$here/before/GalaxyWebView.swift" GalaxyBluetooth/GalaxyWebView.swift && python3 "$here/inject.py" "$repo" && xcodebuild -project GalaxyBluetooth.xcodeproj -scheme GalaxyBluetooth -configuration Debug -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' -derivedDataPath "$RUNNER_TEMP/dd" ARCHS=arm64 ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO build 2>&1 | grep -E "error:|BUILD" | sort -u > "$res/build-before.txt"
  git checkout -q -- GalaxyBluetooth
  python3 "$here/race.py" "$phone" race-before "$RUNNER_TEMP/dd/Build/Products/Debug-iphonesimulator/GalaxyBluetooth.app" "$web" "$res/race-before"
fi
kill $api; uptime >> "$res/setup.txt"
for t in testOneBarOnEveryTab testLandingAndGalaxyPillLayouts testFiveTabGalaxyMenu; do
  TEST_RUNNER_X=1 xcodebuild test-without-building -xctestrun "$(ls "$RUNNER_TEMP"/fixed/*.xctestrun | head -1)" -destination "platform=iOS Simulator,id=$SIM" -only-testing:GalaxyBluetoothUITests/IntegrationUITests/$t -parallel-testing-enabled NO -resultBundlePath "$RUNNER_TEMP/$t.xcresult" 2>&1 | grep -E "error:|Test Case|passed|failed|TEST" | tail -30 > "$res/ui-$t.txt"
  xcrun xcresulttool export attachments --path "$RUNNER_TEMP/$t.xcresult" --output-path "$res/ui-$t" >/dev/null 2>&1
  for f in "$res/ui-$t"/*.png; do [ -f "$f" ] && sips -s format jpeg -Z 1100 "$f" --out "${f%.png}.jpg" >/dev/null && rm "$f"; done
done
uptime >> "$res/setup.txt"
