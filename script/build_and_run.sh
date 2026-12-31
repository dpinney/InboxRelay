#!/usr/bin/env bash
# Build and run only the local development target. Never quit an installed relay.
set -euo pipefail
cd "$(dirname "$0")/.."
mode="${1:-run}"
case "$mode" in
  run|--verify|--debug|--logs|--telemetry) ;;
  *) echo "usage: $0 [run|--verify|--debug|--logs|--telemetry]" >&2; exit 2 ;;
esac
derived="$PWD/DerivedData/LocalMac"
app="$derived/Build/Products/Debug/InboxRelayMac.app"
binary="$app/Contents/MacOS/InboxRelayMac"
local_processes() {
  ps -axww -o pid=,command= | awk -v exe="$binary" '{
    pid=$1; sub(/^[ ]*[0-9]+[ ]+/, "")
    if ($0 == exe || index($0,exe " ") == 1) print pid
  }'
}
for pid in $(local_processes); do kill -TERM "$pid"; done
for i in {1..30}; do
  [[ -n "$(local_processes)" ]] || break
  sleep 0.2
done
[[ -z "$(local_processes)" ]] || { echo "Local development app is still running." >&2; exit 1; }
xcodebuild -quiet -project InboxRelay.xcodeproj -scheme InboxRelayMac -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath "$derived" build
if [[ "$mode" == --debug ]]; then exec lldb -- "$binary"; fi
/usr/bin/open -n "$app"
case "$mode" in
  --verify) sleep 5; [[ -n "$(local_processes)" ]] ;;
  --logs) exec /usr/bin/log stream --style compact --info --predicate 'process == "InboxRelayMac"' ;;
  --telemetry)
    id=$(/usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" "$app/Contents/Info.plist")
    exec /usr/bin/log stream --style compact --info --predicate "subsystem == \"$id\"" ;;
esac
