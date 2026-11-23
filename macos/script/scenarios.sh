#!/bin/zsh
# Run the GUI scenarios (editor, sidebar, shell, panes, bridge) against a built Konijn.app,
# on copies of the fixture vaults (scenarios edit notes). Exits 1 if any fails.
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
exit $failed
