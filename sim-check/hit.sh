#!/bin/bash
set -x
phone=$1; here=$(cd "$(dirname "$0")" && pwd); repo=$(cd "$here/.." && pwd); res=$RUNNER_TEMP/results; mkdir -p "$res"; cd "$repo"
for x in 27.2 27.1; do [ -d /Applications/Xcode_$x.app ] && { export DEVELOPER_DIR=/Applications/Xcode_$x.app/Contents/Developer; break; }; done
build() {
  xcodebuild -project GalaxyBluetooth.xcodeproj -scheme GalaxyBluetooth -configuration Debug -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' -derivedDataPath "$RUNNER_TEMP/dd-$1" ARCHS=arm64 ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO build-for-testing 2>&1 | grep -E "error:|BUILD" | sort -u > "$res/build-$1.txt"
}
python3 "$here/hit.py" "$repo"
build fixed
git checkout -q "$BASELINE" -- GalaxyBluetooth && build before; git checkout -q HEAD -- GalaxyBluetooth
export SIM=$(python3 "$here/pick.py" "$phone" | tee -a "$res/setup.txt" | tail -1)
[ -n "$SIM" ] || exit 1
xcrun simctl boot "$SIM"; xcrun simctl bootstatus "$SIM" -b | tail -2
for i in $(seq 60); do
  l=$(sysctl -n vm.loadavg | awk '{print int($2)}'); uptime >> "$res/setup.txt"; [ "$l" -lt 15 ] && break; sleep 20
done
for v in fixed before; do
  for n in 1 2; do
    uptime >> "$res/setup.txt"; b=$RUNNER_TEMP/$v-$n.xcresult
    xcodebuild test-without-building -xctestrun "$(ls "$RUNNER_TEMP/dd-$v"/Build/Products/*.xctestrun | head -1)" -destination "platform=iOS Simulator,id=$SIM" -only-testing:GalaxyBluetoothUITests/IntegrationUITests/testFirstTap -parallel-testing-enabled NO -resultBundlePath "$b" 2>&1 | grep -E "HIT [0-9]|error:|Test Case|TEST" > "$res/$v-$n.txt"
    grep -q " DEAD" "$res/$v-$n.txt" && xcrun xcresulttool export attachments --path "$b" --output-path "$res/$v-$n" >/dev/null 2>&1
  done
done
uptime >> "$res/setup.txt"
