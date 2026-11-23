#!/bin/zsh
# Run the GUI scenarios (editor, sidebar, shell, panes, bridge, and the
# Shortcuts actions: intents) against a built Konijn.app, on copies of the
# fixture vaults (scenarios edit notes). Exits 1 if any fails.
#
#   script/scenarios.sh [path/to/Konijn.app]     (default build/Konijn.app)
set -euo pipefail
cd "$(dirname "$0")/.."
APP=${1:-build/Konijn.app}
BIN="$APP/Contents/MacOS/Konijn"
[[ -x "$BIN" ]] || { echo "no $BIN (run script/bundle.sh)"; exit 1; }
WORK=$(mktemp -d "${TMPDIR:-/tmp}/konijn-scenarios.XXXXXX")
# (chmod first: a shell scenario makes a folder read-only for a while)
trap 'chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT
cp -R Tests/EditorVault Tests/SidebarVault Tests/ShellVault Tests/PanesVault Tests/BridgeVault "$WORK/"
cp -R Tests/IntentsVault Tests/IntentsSingleVault "$WORK/"
mkdir "$WORK/headless" "$WORK/wake" "$WORK/reopen"
cp -R Tests/IntentsVault "$WORK/headless/"
cp -R Tests/IntentsVault "$WORK/wake/"
cp -R Tests/IntentsVault "$WORK/reopen/"

failed=0
run() {  # name, then the app's arguments
  local name=$1 log="$WORK/$1.log"
  shift
  "$BIN" "$@" >"$log" 2>&1 || true
  local summary=$(grep -E '^SUMMARY' "$log" | tail -1 || true)
  echo "$name: ${summary:-no summary (the run did not finish)}"
  grep -E -A2 '^FAIL' "$log" || true
  [[ "$summary" == *" 0 failed" ]] || failed=1
}

run editor "$WORK/EditorVault" --open Scratch.md --light --script @Tests/editor-scenarios.txt
run sidebar "$WORK/SidebarVault" --open n01.md --size 900x420 --script @Tests/sidebar-scenarios.txt
run shell "$WORK/ShellVault" --open Alpha.md --size 900x560 --script @Tests/shell-scenarios.txt
run panes "$WORK/PanesVault" --open Home.md --size 1100x640 --script @Tests/panes-scenarios.txt
run bridge "$WORK/BridgeVault" --open Home.md --size 1000x640 --script @Tests/bridge-scenarios.txt

# A background launch (as macOS launches Konijn for a Shortcuts action in
# the background): the scenarios pass, no window is ever shown, and Konijn
# quits by itself once idle (its scenario file has no `quit`).
headless() {  # name, then the app's arguments
  local name=$1 log="$WORK/$1.log" start=$SECONDS waited=0
  shift
  "$BIN" "$@" >"$log" 2>&1 &
  local pid=$!
  while kill -0 $pid 2>/dev/null && (( waited < 60 )); do
    sleep 1
    waited=$((waited + 1))
  done
  if kill -0 $pid 2>/dev/null; then
    kill $pid 2>/dev/null || true
    echo "$name: Konijn didn't quit by itself within 60 s"
    failed=1
    return
  fi
  local summary=$(grep -E '^SUMMARY' "$log" | tail -1 || true)
  local quit=$(grep -c '^HEADLESS quit' "$log" || true)
  local shown=$(grep -c '^HEADLESS windows shown' "$log" || true)
  echo "$name: ${summary:-no summary (the run did not finish)}; quit by itself: $quit, after $((SECONDS - start)) s; windows shown: $shown"
  grep -E -A2 '^FAIL' "$log" || true
  [[ "$summary" == *" 0 failed" && "$quit" == 1 && "$shown" == 0 ]] || failed=1
}

run intents "$WORK/IntentsVault" --open Home.md --size 1000x640 --script @Tests/intents-scenarios.txt
run intents-single "$WORK/IntentsSingleVault" --open Home.md --size 1000x640 --script @Tests/intents-single-scenarios.txt
run intents-novault --size 900x560 --script @Tests/intents-novault-scenarios.txt
run intents-wake "$WORK/wake/IntentsVault" --open Home.md --size 1000x640 --background-launch --script @Tests/intents-wake-scenarios.txt
run intents-reopen "$WORK/reopen/IntentsVault" --open Home.md --size 1000x640 --background-launch --script @Tests/intents-reopen-scenarios.txt
headless intents-headless "$WORK/headless/IntentsVault" --open Home.md --background-launch --script @Tests/intents-headless-scenarios.txt
exit $failed
