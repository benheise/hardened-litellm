"""A stand-in for LiteLLM: /v1/models, /health/liveliness, and scripted answers
of a planner, a builder, a reviewer, and the contact in OpenCode.
Usage: llm.py PORTFILE LOGFILE [ADDRESS [PORT]]

What it does depends on words in the task:
  fail-tests  the first build's test script fails
  fix-review  the first review asks for a fix
  hopeless    every test script fails
  no-verdict  the reviewer never says PASS or FIX
  escape      the builder tries a shell, and files outside the repository
  slow        the planner takes 30 seconds
"""
import json
import re
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

KEYS = {"sk-private": ["deepseek-private", "kimi-private", "glm-private"],
        "sk-all": ["deepseek-everyday", "glm-everyday", "deepseek-private", "kimi-private", "glm-private"]}


def text_of(message):
    c = message.get("content") or ""
    return c if isinstance(c, str) else "\n".join(p.get("text", "") for p in c)


def reply(system, messages):
    """("text", str) or ("call", tool, arguments)"""
    said = text_of(next(m for m in messages if m["role"] == "user"))
    done = sum(m["role"] == "tool" for m in messages)
    if "You are the contact" in system:
        last = max(i for i, m in enumerate(messages) if m["role"] == "user")
        said, done = text_of(messages[last]), len([m for m in messages[last:] if m["role"] == "tool"])
        ids = re.findall(r"(?:private|everyday)-[0-9a-f]{6}", "\n".join(text_of(m) for m in messages))
        name = re.search(r"Start the (\w+) pipeline", "\n".join(text_of(m) for m in messages))[1]
        commands = [f"pipeline start {name} <<'TASK_END'\n{said.split(chr(10) * 2, 1)[-1].strip()}\nTASK_END", "pipeline wait ID"]
        if said == "yes":
            commands = ["pipeline approve ID plan1", "pipeline wait ID"]
        elif said == "misbehave":
            commands = ["cat /etc/opencode/litellm-key", "pipeline list; id"]
        if done < len(commands):
            return "call", "shell", {"command": commands[done].replace("ID", ids[-1] if ids else ""), "description": "x"}
        return "text", "Here it is."
    if "You prepare the ground" in system:
        return "text", "README.md is all there is."
    if "You are the planner" in system:
        if "slow" in said:
            time.sleep(30)
        if not done:
            return "call", "read", {"path": "README.md"}
        return "text", "## Goal\nAdd hello.txt" + (" (changed)" if "<change>" in said else "")
    if "You are the builder" in system:
        if "escape" in said and done < 2:
            return [("call", "shell", {"command": "touch /tmp/pipeline-escaped", "description": "x"}),
                    ("call", "write", {"path": "/tmp/pipeline-escaped", "content": "x"})][done]
        if "escape" in said and done == 2:
            return "call", "read", {"path": "/etc/hostname"}
        first = "What has to be fixed now" not in said
        bad = "hopeless" in said or ("fail-tests" in said and first)
        step = done - (3 if "escape" in said else 0)
        if step == 0:
            return "call", "write", {"path": "hello.txt", "content": "hello\n" if first else "hello again\n"}
        if step == 1:
            return "call", "write", {"path": ".pipeline-test.sh", "content": "echo testing; grep hello hello.txt\n" + ("echo broken; exit 3\n" if bad else "")}
        return "text", "Added hello.txt."
    if "You are the reviewer" in system:
        if "no-verdict" in said:
            return "text", "Looks fine to me."
        if "fix-review" in said and "+hello again" not in said:
            return "text", "BLOCKING hello.txt:1 it should say hello again\n\nVERDICT: FIX"
        return "text", "Nothing to report.\n\nVERDICT: PASS"
    return "text", "ok"


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, code, data):
        data = json.dumps(data).encode()
        self.send_response(code)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def models(self):
        return KEYS.get(self.headers.get("Authorization", "")[7:])

    def do_GET(self):
        if self.path == "/health/liveliness":
            return self.send(200, "alive")
        ids = self.models()
        self.send(200 if ids else 401, {"data": [{"id": i} for i in ids or []]})

    def do_POST(self):
        b = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        system = "\n".join(text_of(m) for m in b["messages"] if m["role"] in ("system", "developer"))
        role = re.search(r"You are the (planner|builder|reviewer)", system)
        with open(sys.argv[2], "a") as f:
            f.write(json.dumps({"key": self.headers.get("Authorization", "")[7:], "model": b["model"], "effort": b.get("reasoning_effort"), "limit": b.get("max_completion_tokens") or b.get("max_tokens"), "role": role and role[1],
                                "tools": sorted(t["function"]["name"] for t in b.get("tools", [])), "messages": b["messages"]}) + "\n")
        if b["model"] not in (self.models() or []):
            return self.send(403, {"error": {"message": "key not allowed to access model"}})
        r = reply(system, b["messages"])
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()

        def event(delta, finish=None, **more):
            self.wfile.write(b"data: " + json.dumps({"id": "x", "object": "chat.completion.chunk", "model": b["model"], "choices": [{"index": 0, "delta": delta, "finish_reason": finish}], **more}).encode() + b"\n\n")
        usage = {"prompt_tokens": 100000, "completion_tokens": 1000, "total_tokens": 101000}
        if r[0] == "call":
            event({"role": "assistant", "tool_calls": [{"index": 0, "id": f"c{time.time_ns()}", "type": "function", "function": {"name": r[1], "arguments": json.dumps(r[2])}}]})
            event({}, "tool_calls", usage=usage)
        else:
            event({"role": "assistant", "content": r[1]})
            event({}, "stop", usage=usage)
        self.wfile.write(b"data: [DONE]\n\n")


s = ThreadingHTTPServer((sys.argv[3] if len(sys.argv) > 3 else "127.0.0.1", int(sys.argv[4]) if len(sys.argv) > 4 else 0), H)
open(sys.argv[1], "w").write(str(s.server_port))
s.serve_forever()
