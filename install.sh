#!/bin/sh
# Builds T3 Approvals, installs it in ~/Applications and starts it at login.
# Run again to update. "./install.sh uninstall" removes it.
set -eu
cd "$(dirname "$0")"
id=local.t3-approvals
app="$HOME/Applications/T3 Approvals.app"
plist="$HOME/Library/LaunchAgents/$id.plist"
domain="gui/$(id -u)"

stop() {
  launchctl bootout "$domain/$id" 2>/dev/null || true
  # One opened by hand is not launchd's to stop.
  pkill -x T3Approvals 2>/dev/null || true
  # bootout returns before the job is gone, and bootstrap fails until it is.
  n=0; while launchctl print "$domain/$id" >/dev/null 2>&1 && [ $n -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
}

if [ "${1:-}" = uninstall ]; then
  stop; rm -rf "$app" "$plist"; echo "Removed T3 Approvals."; exit
fi

swift build -c release
stage=dist/stage.app
rm -rf "$stage"; mkdir -p "$stage/Contents/MacOS" "$HOME/Applications" "$HOME/Library/LaunchAgents"
cp "$(swift build -c release --show-bin-path)/T3Approvals" "$stage/Contents/MacOS/"
cat > "$stage/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$id</string>
<key>CFBundleName</key><string>T3 Approvals</string>
<key>CFBundleExecutable</key><string>T3Approvals</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
EOF
codesign --force --sign - "$stage"

# KeepAlive restarts it after a crash but not after Quit.
cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$id</string>
<key>ProgramArguments</key><array><string>$app/Contents/MacOS/T3Approvals</string></array>
<key>RunAtLoad</key><true/>
<key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
<key>ProcessType</key><string>Interactive</string>
</dict></plist>
EOF
stop
rm -rf "$app"; mv "$stage" "$app"
launchctl bootstrap "$domain" "$plist" || {
  echo "Installed, but it could not be started. Open it from ~/Applications, or log out and in." >&2; exit 1
}
echo "T3 Approvals is running and will start at login."
