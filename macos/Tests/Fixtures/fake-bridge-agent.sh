#!/bin/sh
# A fake agent for the bridge scenarios (never the real `claude`): writes
# Claude Code's stream-json and talks to Konijn through its command line,
# as Claude Code does through `konijn mcp` (KONIJN_SOCKET, KONIJN_RUN come
# from the app). Arguments: the prompt, the folder it runs in, Konijn's MCP
# config (its server's command is the `konijn` program in the app's bundle).
# The prompt says what to do:
#   approve  asks to run `git push origin main` and says what it was told
#   twice    asks twice at once (a command, then a web page)
#   timeout  asks, and gives up waiting after 1.5 s
#   slow     asks, and waits for the answer (to be cancelled)
#   notify   posts a notification (`konijn app notify`)
#   state    asks what the user sees (`konijn app state`) and says what is selected
#   insert   types "brave " into the editor (`konijn editor insert`) and says where the caret went
#   addpane  adds Other.md to the panes (`konijn pane add`)
#   runcmd   runs a command of the window and one of the app (twice) and an unknown one (`konijn app run`)
#   read     waits a moment (the user types), then reads the active note (`konijn note read --plain`)
# Byte by byte (sed), whatever the user's locale.
export LC_ALL=C
konijn=$(plutil -extract mcpServers.konijn.command raw -o - "$3")
out=$(mktemp -d "${TMPDIR:-/tmp}/fake-bridge-agent.XXXXXX")
trap 'rm -rf "$out"' EXIT

esc() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr '\n' ' '; }
say() { printf '{"type":"assistant","message":{"content":[{"type":"text","text":"%s"}]}}\n' "$(esc "$1")"; }
tool() { printf '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"%s","name":"%s","input":%s}]}}\n' "$1" "$2" "$3"; }
result() { printf '{"type":"result","subtype":"success","is_error":false,"result":"%s","duration_ms":10}\n' "$(esc "$1")"; }
# ask TOOL INPUT: `allow`, or why it was denied (`konijn agent approve`).
ask() {
  answer=$("$konijn" agent approve "$1" "$2")
  if [ "$(printf '%s' "$answer" | plutil -extract behavior raw -o - - 2>/dev/null)" = allow ]; then
    echo allow
  else
    printf '%s' "$answer" | plutil -extract message raw -o - - 2>/dev/null || echo "no answer"
  fi
}
outcome() { [ "$2" = allow ] && echo "$1: allowed" || echo "$1: denied ($2)"; }

echo '{"type":"system","subtype":"init","session_id":"fake-bridge"}'
case "$1" in
  *approve*|*timeout*|*slow*)
    input='{"command":"git push origin main","description":"Push the branch to origin"}'
    tool t1 Bash "$input"
    case "$1" in *timeout*) export KONIJN_APPROVE_TIMEOUT_MS=1500 ;; esac
    answer=$(ask Bash "$input")
    say "$(outcome "git push" "$answer")"
    [ "$answer" = allow ] && result "Pushed." || result "Not pushed."
    ;;
  *twice*)
    ask Bash '{"command":"make test"}' > "$out/one" &
    sleep 0.5
    ask WebFetch '{"url":"https://example.com/notes","prompt":"Summarize"}' > "$out/two" &
    wait
    say "$(outcome "make test" "$(cat "$out/one")")"
    say "$(outcome "fetch" "$(cat "$out/two")")"
    result "Asked twice."
    ;;
  *notify*)
    "$konijn" app notify "The week is summarized." --title Weekly > /dev/null
    result "Notified."
    ;;
  *state*)
    "$konijn" app state > "$out/state.json"
    text=$(plutil -extract selection.text raw -o - "$out/state.json" 2>/dev/null || echo "-")
    start=$(plutil -extract selection.start raw -o - "$out/state.json" 2>/dev/null || echo "-")
    end=$(plutil -extract selection.end raw -o - "$out/state.json" 2>/dev/null || echo "-")
    note=$(plutil -extract note.path raw -o - "$out/state.json" 2>/dev/null || echo "-")
    result "In $note, selected [$text] ($start-$end)."
    ;;
  *insert*)
    if "$konijn" editor insert "brave " > "$out/insert.json"; then
      start=$(plutil -extract start raw -o - "$out/insert.json")
      end=$(plutil -extract end raw -o - "$out/insert.json")
      result "Inserted, the caret at $start-$end."
    else
      result "Not inserted: $(cat "$out/insert.json")"
    fi
    ;;
  *addpane*)
    "$konijn" pane add Other.md > "$out/pane.json"
    result "Added $(plutil -extract path raw -o - "$out/pane.json" 2>/dev/null || cat "$out/pane.json")."
    ;;
  *runcmd*)
    window=$("$konijn" app run window.bring-all-to-front | plutil -extract ran raw -o - - 2>/dev/null)
    one=$("$konijn" app run view.sidebar | plutil -extract ran raw -o - - 2>/dev/null)
    two=$("$konijn" app run view.sidebar | plutil -extract ran raw -o - - 2>/dev/null)
    "$konijn" app run file.dance > "$out/unknown.json"
    unknown=$(plutil -extract error.code raw -o - "$out/unknown.json" 2>/dev/null || echo "-")
    result "window: $window; sidebar: $one, $two; unknown: $unknown."
    ;;
  *read*)
    sleep 0.3
    text=$("$konijn" note read --plain | tr '\n' '/')
    result "Read: $text"
    ;;
  *)
    result "Nothing to do."
    ;;
esac
