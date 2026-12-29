"""Idle compactions must reach hydra with the fields it ends the turn on.  Run: python3 tests/acp_async_tasks.py"""
import json
import pathlib
import subprocess
import sys

WRAPPER = pathlib.Path(__file__).parent.parent / "bin/acp-async-tasks"


def update(kind, facts, **fields):
    meta = {"jetbrains": {"air": {"version": 1, "contextCompaction": {"version": 1, **facts}}}}
    body = {"sessionUpdate": kind, "toolCallId": "c1", **fields, "_meta": meta}
    return json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s", "update": body}})


mention = '{"params": {"update": {"sessionUpdate": "agent_message_chunk", "content": "a \\"contextCompaction\\" é"}}}'
sent = [
    update("tool_call", {}, status="in_progress"),
    update("tool_call_update", {"trigger": "idle", "preTokens": 5}),
    mention,
    "not json \"contextCompaction\"",
]
agent = "import sys; sys.stdin.read(); sys.stdout.write(sys.argv[1]); sys.exit(3)"
run = subprocess.run([WRAPPER, sys.executable, "-c", agent, "\n".join(sent) + "\n"], input=b"", capture_output=True)
got = run.stdout.decode().splitlines()
opened, closed = (json.loads(line)["params"]["update"] for line in got[:2])
assert opened["_meta"]["claudeCode"]["toolName"] == "compact" and "rawOutput" not in opened, opened
assert closed["rawOutput"] == {"trigger": "idle", "preTokens": 5}, closed
assert got[2:] == sent[2:], got[2:]
assert run.returncode == 3, run
print("ok")
