#!/bin/sh
# A fake agent for the panes and intents scenarios (never the real
# `claude`): writes Claude Code's stream-json. Arguments: the prompt, the
# folder it runs in. A prompt with "slow" in it waits (to be cancelled);
# with "echo", it answers what it was asked and where, and writes nothing;
# with "fail", it ends saying it failed. `--resume <session>` first (a
# reply): "echo" answers that it was a reply to that session.
resumed=""
if [ "$1" = "--resume" ]; then resumed="$2"; shift 2; fi
echo '{"type":"system","subtype":"init","session_id":"fake-scenario"}'
case "$1" in
  *slow*)
    echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Thinking it over."}]}}'
    sleep 30
    ;;
  *echo*)
    case "$1" in
      *summarize*) what="the summarize skill" ;;
      *) what="a prompt" ;;
    esac
    [ -n "$resumed" ] && what="a reply to $resumed"
    echo '{"type":"result","subtype":"success","is_error":false,"result":"Echo: '"$what"' in '"$(basename "$2")"'.","duration_ms":5,"total_cost_usd":0.001}'
    exit 0
    ;;
  *fail*)
    echo '{"type":"result","subtype":"error_during_execution","is_error":true,"result":"Something broke.","duration_ms":5}'
    exit 1
    ;;
esac
echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Edit","input":{"file_path":"'"$2"'/Agent.md"}}]}}'
printf 'Written by the agent.\n' > "$2/Agent.md"
echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1"}]}}'
echo '{"type":"result","subtype":"success","is_error":false,"result":"Wrote Agent.md.","duration_ms":10,"total_cost_usd":0.001}'
