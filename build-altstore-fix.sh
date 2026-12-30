cat <<'EOF' > ~/build-altstore-fix.sh
#!/usr/bin/env bash
set -euo pipefail

WORK_DIR="${HOME}/altstore-build-work"
OUT_DIR="${HOME}/Desktop/AltStore-Fixed"
EXTRA_FLAGS="${EXTRA_XCODEBUILD_FLAGS:-}"

echo "=== Checking prerequisites (macOS & full Xcode) ==="
if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "ERROR: This script must be run on macOS."
  exit 1
fi

DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
if [[ -z "$DEV_DIR" || "$DEV_DIR" == "/Library/Developer/CommandLineTools" ]]; then
  echo "ERROR: Full Xcode is not selected as the active developer directory."
  echo "Run this first:"
  echo "  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
  exit 1
fi

for cmd in git python3 curl xcodebuild lipo ar libtool codesign ditto zip /usr/libexec/PlistBuddy; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: Required command '$cmd' not found."
    exit 1
  fi
done

echo "Using Xcode at: $DEV_DIR"
xcodebuild -version

echo ""
echo "=== [1/10] Cloning AltStore (classic branch) & submodules ==="
rm -rf "$WORK_DIR"
git clone https://github.com/altstoreio/AltStore.git "$WORK_DIR"
cd "$WORK_DIR"
git checkout classic
git submodule update --init --recursive

echo ""
echo "=== [2/10] Applying AltSign PR #68 (fixes -20970) ==="
(
  cd Dependencies/AltSign
  git fetch origin pull/68/head:pr-68
  git switch pr-68
  git submodule update --init --recursive
)

echo ""
echo "=== [3/10] Applying AltStore PR #1929 & X-Apple-I-SRL-NO header (fixes -29004) ==="
curl -fsSL https://github.com/altstoreio/AltStore/pull/1929.diff | git apply

python3 - <<'PY'
from pathlib import Path

auth_file = Path("Dependencies/AltSign/AltSign/Sources/ALTAppleAPI+Authentication.swift")
lines = auth_file.read_text(encoding="utf-8").splitlines(keepends=True)
new_lines = []
inserted = 0
for line in lines:
    new_lines.append(line)
    if '"X-Apple-Client-App-Name": "Xcode",' in line:
        indent = line[:len(line) - len(line.lstrip())]
        new_lines.append(f'{indent}"X-Apple-I-SRL-NO": "C02000000000",\n')
        inserted += 1
if inserted != 2:
    raise SystemExit(f"Unexpected X-Apple-I-SRL-NO insertion count: {inserted} (expected 2)")
auth_file.write_text("".join(new_lines), encoding="utf-8")
print(f"Added X-Apple-I-SRL-NO header in {inserted} places.")
PY

echo ""
echo "=== [4/10] Patching DatabaseManager.swift (fixes Code=512 / Code=22 on launch) ==="
python3 - <<'PY'
from pathlib import Path

db_file = Path("AltStoreCore/Model/DatabaseManager.swift")
content = db_file.read_text(encoding="utf-8")
old_guard = "guard UserDefaults.shared.requiresAppGroupMigration && Bundle.main.altstoreAppGroup != nil else { return completion(.success(())) }"
new_guard = "guard UserDefaults.shared.requiresAppGroupMigration && Bundle.main.altstoreAppGroup != nil && FileManager.default.altstoreSharedDirectory != nil else { return completion(.success(())) }"
if old_guard not in content:
    raise SystemExit("Expected guard line not found in DatabaseManager.swift")
db_file.write_text(content.replace(old_guard, new_guard, 1), encoding="utf-8")
print("Patched DatabaseManager.swift successfully.")
PY

echo ""
echo "=== [5/10] Removing duplicate AltSign-Dynamic from AltServer & AltJIT in project.pbxproj ==="
python3 - <<'PY'
from pathlib import Path

pbx = Path("AltStore.xcodeproj/project.pbxproj")
lines = pbx.read_text(encoding="utf-8").splitlines(keepends=True)
targets_to_remove = (
    "BF088D352501A821008082D9 /* AltSign-Dynamic */,",
    "D52DD35D2AAA89A600A7F2B6 /* AltSign-Dynamic */,",
)
new_lines = [l for l in lines if not any(t in l for t in targets_to_remove)]
removed = len(lines) - len(new_lines)
if removed != 2:
    raise SystemExit(f"Unexpected removal count: {removed} (expected 2)")
pbx.write_text("".join(new_lines), encoding="utf-8")
print(f"Removed {removed} duplicate AltSign-Dynamic lines.")
PY

echo ""
echo "=== [6/10] Building AltServer (macOS) ==="
# shellcheck disable=SC2086
xcodebuild \
  -workspace AltStore.xcworkspace \
  -scheme AltServer \
  -configuration Release \
  -derivedDataPath build \
  MACOSX_DEPLOYMENT_TARGET=13.0 \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY=- \
  DEVELOPMENT_TEAM= \
  ENABLE_HARDENED_RUNTIME=NO \
  $EXTRA_FLAGS \
  build

echo ""
echo "=== [7/10] Repacking Dependencies/libcurl/libcurl.a (arm64) ==="
rm -rf o thin.a
mkdir o
lipo Dependencies/libcurl/libcurl.a -thin arm64 -output thin.a
(cd o && ar -x ../thin.a && chmod 644 *.o)
libtool -static -o Dependencies/libcurl/libcurl.a o/*.o
rm -rf o thin.a

echo ""
echo "=== [8/10] Building AltStore (iOS) ==="
# shellcheck disable=SC2086
xcodebuild \
  -workspace AltStore.xcworkspace \
  -scheme AltStore \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build-ios \
  IPHONEOS_DEPLOYMENT_TARGET=17.4 \
  CODE_SIGNING_ALLOWED=NO \
  $EXTRA_FLAGS \
  build

ALTSERVER_PATH="$WORK_DIR/build/Build/Products/Release/AltServer.app"
APP_PATH="$WORK_DIR/build-ios/Build/Products/Release-iphoneos/AltStore.app"

echo ""
echo "=== [9/10] Verifying all patches are compiled into both binaries ==="
for token in "X-Apple-Client-App-Name" "X-Apple-I-SRL-NO" "MacBookPro17,1" "CFNetwork/3896"; do
  if ! grep -aq "$token" "$ALTSERVER_PATH/Contents/MacOS/AltServer"; then
    echo "ERROR: '$token' missing in AltServer.app!"
    exit 1
  fi
  if ! grep -aq "$token" "$APP_PATH/AltStore" "$APP_PATH/Frameworks/AltStoreCore.framework/AltStoreCore"; then
    echo "ERROR: '$token' missing in AltStore.app!"
    exit 1
  fi
done
echo "Verified: All patches are present in both AltServer.app and AltStore.app."

echo ""
echo "=== [10/10] Setting version 2.3.4 (76), ad-hoc signing, & packaging AltStore.ipa ==="
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString 2.3.4" "$APP_PATH/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion 76" "$APP_PATH/Info.plist"

shopt -s nullglob
for appex in "$APP_PATH"/PlugIns/*.appex; do
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString 2.3.4" "$appex/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion 76" "$appex/Info.plist"
done

for fw in "$APP_PATH"/Frameworks/*; do
  codesign -f -s - "$fw"
done

if [[ -d "$APP_PATH/PlugIns/AltWidgetExtension.appex" ]]; then
  codesign -f -s - \
    --entitlements "$WORK_DIR/AltWidget/AltWidgetExtension.entitlements" \
    "$APP_PATH/PlugIns/AltWidgetExtension.appex"
fi

codesign -f -s - \
  --entitlements "$WORK_DIR/AltStore/AltStore.entitlements" \
  "$APP_PATH"

killall AltServer 2>/dev/null || true

mkdir -p "$OUT_DIR"
rm -rf "$OUT_DIR/AltServer.app" "$OUT_DIR/AltStore.ipa" "$WORK_DIR/Payload"
ditto "$ALTSERVER_PATH" "$OUT_DIR/AltServer.app"

mkdir -p "$WORK_DIR/Payload"
ditto "$APP_PATH" "$WORK_DIR/Payload/AltStore.app"
(cd "$WORK_DIR" && zip -qry "$OUT_DIR/AltStore.ipa" Payload)

echo ""
echo "=========================================================="
echo "DONE! Your patched builds are ready in:"
echo "  $OUT_DIR/AltServer.app"
echo "  $OUT_DIR/AltStore.ipa"
echo "=========================================================="
EOF
chmod +x ~/build-altstore-fix.sh
~/build-altstore-fix.sh
