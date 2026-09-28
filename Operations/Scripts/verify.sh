#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

SIM_DURATION_SEC="${SIM_QUICK_DURATION_SEC:-120}"
SIM_CLIENTS="${SIM_CLIENTS:-36}"
SIM_LOSS_PCT="${SIM_LOSS_PCT:-2}"
SIM_JITTER_MS="${SIM_JITTER_MS:-30}"
SIM_DUPLICATION_PCT="${SIM_DUPLICATION_PCT:-3}"
SIM_REORDERING_PCT="${SIM_REORDERING_PCT:-3}"
SIM_MIN_ACK_RATIO="${SIM_MIN_ACK_RATIO:-0.97}"

python3 "$ROOT_DIR/Operations/Scripts/build_show_runtime.py" --check
python3 -m unittest discover -s "$ROOT_DIR/Operations/Scripts" -p 'test_v36_rehearsal_package.py'
python3 -m unittest discover -s "$ROOT_DIR/Operations/Scripts" -p 'test_validate_flutter_release_version.py'
python3 -m unittest discover -s "$ROOT_DIR/Operations/Scripts" -p 'test_record_rehearsal_release.py'
python3 -m unittest discover -s "$ROOT_DIR/Operations/Tools" -p 'test_analyze_physical_timing.py'

echo '== Flutter checks =='
pushd "$ROOT_DIR/Software/Singer-Client" >/dev/null
flutter pub get --enforce-lockfile
if command -v dart >/dev/null 2>&1; then
  dart format --output=none --set-exit-if-changed lib test
fi
flutter analyze
flutter test
popd >/dev/null

echo '== macOS conductor checks =='
xcodebuild \
  -project "$ROOT_DIR/Software/Conductor-MacOS/FlashlightsInTheDark.xcodeproj" \
  -scheme FlashlightsInTheDark \
  -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile \
  -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO \
  build

xcodebuild \
  -project "$ROOT_DIR/Software/Conductor-MacOS/FlashlightsInTheDark.xcodeproj" \
  -scheme FlashlightsInTheDark \
  -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile \
  -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO \
  -only-testing:FlashlightsInTheDarkTests \
  test

echo '== Quick concert sim =='
python3 "$ROOT_DIR/Operations/Tools/concert_sim.py" \
  --duration-sec "$SIM_DURATION_SEC" \
  --clients "$SIM_CLIENTS" \
  --loss-pct "$SIM_LOSS_PCT" \
  --jitter-ms "$SIM_JITTER_MS" \
  --duplication-pct "$SIM_DUPLICATION_PCT" \
  --reordering-pct "$SIM_REORDERING_PCT" \
  --min-ack-ratio "$SIM_MIN_ACK_RATIO"

echo 'VERIFY RESULT: PASS'
