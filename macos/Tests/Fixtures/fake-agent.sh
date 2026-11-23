#!/bin/sh
# A fake agent for the panes scenarios (never the real `claude`): writes
# Claude Code's stream-json. Arguments: the prompt, the folder it runs in.
# A prompt with "slow" in it waits (to be cancelled).
echo '{"type":"system","subtype":"init","session_id":"fake-scenario"}'
case "$1" in
  *slow*)
    echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Thinking it over."}]}}'
    sleep 30
    ;;
esac
echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Edit","input":{"file_path":"'"$2"'/Agent.md"}}]}}'
printf 'Written by the agent.\n' > "$2/Agent.md"
echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1"}]}}'
echo '{"type":"result","subtype":"success","is_error":false,"result":"Wrote Agent.md.","duration_ms":10,"total_cost_usd":0.001}'
