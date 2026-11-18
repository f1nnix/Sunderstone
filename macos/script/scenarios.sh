#!/bin/zsh
# Run the GUI scenarios (editor, sidebar) against a built Konijn.app, on
# copies of the fixture vaults (scenarios edit notes). Exits 1 if any fails.
#
#   script/scenarios.sh [path/to/Konijn.app]     (default build/Konijn.app)
set -euo pipefail
cd "$(dirname "$0")/.."
APP=${1:-build/Konijn.app}
BIN="$APP/Contents/MacOS/Konijn"
[[ -x "$BIN" ]] || { echo "no $BIN (run script/bundle.sh)"; exit 1; }
WORK=$(mktemp -d "${TMPDIR:-/tmp}/konijn-scenarios.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
cp -R Tests/EditorVault Tests/SidebarVault "$WORK/"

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
exit $failed
