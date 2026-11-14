#!/bin/zsh
# Build a release binary and wrap it into Safire.app (target/Safire.app).
set -euo pipefail
cd "$(dirname "$0")/.."
cargo build --release
APP=target/Safire.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp target/release/safire "$APP/Contents/MacOS/Safire"
cp README.md "$APP/Contents/Resources/README.md"
VERSION=$(grep -m1 '^version' Cargo.toml | cut -d'"' -f2)
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Safire</string>
  <key>CFBundleDisplayName</key><string>Safire</string>
  <key>CFBundleIdentifier</key><string>app.safire.Safire</string>
  <key>CFBundleExecutable</key><string>Safire</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
  <key>NSHumanReadableCopyright</key><string>Markdown notes, quietly.</string>
  <key>NSRemindersUsageDescription</key><string>Safire keeps the tasks in your notes that have a day in sync with Reminders.</string>
  <key>NSRemindersFullAccessUsageDescription</key><string>Safire keeps the tasks in your notes that have a day in sync with Reminders.</string>
  <key>NSCalendarsUsageDescription</key><string>Safire shows each day's events in the planner.</string>
  <key>NSCalendarsFullAccessUsageDescription</key><string>Safire shows each day's events in the planner.</string>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key><string>app.safire.Safire.task</string>
      <key>CFBundleURLSchemes</key><array><string>safire</string></array>
    </dict>
  </array>
</dict>
</plist>
PLIST
# Sign with an Apple Development certificate when there is one: macOS then
# remembers Reminders/Calendar access across rebuilds (an ad-hoc signature
# changes with every build, so access would be asked for again each time).
# SAFIRE_SIGN picks another identity; "-" forces ad-hoc.
IDENTITY=${SAFIRE_SIGN:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/ {print $2; exit}')}
if [[ -n "$IDENTITY" && "$IDENTITY" != "-" ]] && codesign --force --sign "$IDENTITY" "$APP" >/dev/null 2>&1; then
  echo "Signed with $IDENTITY"
else
  codesign --force --sign - "$APP" >/dev/null 2>&1 || true
fi
echo "Built $APP"
